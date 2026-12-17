import Combine
import CryptoKit
import Foundation
import OSLog
import SwiftData

/// Live bidirectional JSON sync for VocabularyWord and WordReplacement.
/// Designed for SynologyDrive / iCloud Drive / Dropbox shared folders without
/// ever touching SQLite/WAL files across machines.
@MainActor
final class DictionaryFileSyncService: ObservableObject {
    static let shared = DictionaryFileSyncService()

    static let isEnabledKey = "DictionaryFileSyncEnabled"
    static let filePathKey = "DictionaryFileSyncPath"

    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "DictionaryFileSync")

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.isEnabledKey)
            reconfigureWatcher()
            if isEnabled {
                syncNow(reason: "enabled")
            }
        }
    }

    @Published var syncFilePath: String {
        didSet {
            UserDefaults.standard.set(syncFilePath, forKey: Self.filePathKey)
            reconfigureWatcher()
            if isEnabled {
                syncNow(reason: "pathChanged")
            }
        }
    }

    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var lastStatusMessage: String = "未同步"
    @Published private(set) var lastError: String?

    private weak var modelContext: ModelContext?
    private var contextObserver: NSObjectProtocol?
    private var dirWatcher: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var pollTimer: Timer?
    private var pendingLocalPushTask: Task<Void, Never>?
    private var pendingRemotePullTask: Task<Void, Never>?

    private var isApplyingRemote = false
    private var lastKnownLocalSnapshot: LocalSnapshot?
    private var lastFileHash: String?

    // MARK: - Codable Sync Document

    struct SyncDocument: Codable {
        static let formatIdentifier = "saymore.dictionary.sync"
        static let currentSchemaVersion = 1

        let format: String
        let schemaVersion: Int
        var updatedAt: Date
        var updatedBy: String
        var vocabulary: [VocabItem]
        var deletedVocabulary: [String: Date]
        var replacements: [ReplacementItem]
        var deletedReplacements: [String: Date]
    }

    struct VocabItem: Codable, Equatable {
        var word: String
        var dateAdded: Date
    }

    struct ReplacementItem: Codable, Equatable {
        var id: UUID
        var originalText: String
        var replacementText: String
        var dateAdded: Date
        var updatedAt: Date
    }

    private struct LocalSnapshot: Equatable {
        var vocabByLower: [String: VocabItem]
        var replByTarget: [String: ReplacementItem]
    }

    // MARK: - Init

    private init() {
        let defaults = UserDefaults.standard
        let storedPath = defaults.string(forKey: Self.filePathKey) ?? ""
        let initialPath: String
        if storedPath.isEmpty {
            if let defaultSynology = Self.defaultSynologySyncPath() {
                initialPath = defaultSynology
                defaults.set(defaultSynology, forKey: Self.filePathKey)
            } else {
                initialPath = ""
            }
        } else {
            initialPath = storedPath
        }
        self.syncFilePath = initialPath

        if defaults.object(forKey: Self.isEnabledKey) != nil {
            self.isEnabled = defaults.bool(forKey: Self.isEnabledKey)
        } else {
            // Auto-enable if SynologyDrive default workspace exists
            let autoEnable = !initialPath.isEmpty
            self.isEnabled = autoEnable
            defaults.set(autoEnable, forKey: Self.isEnabledKey)
        }
    }

    static func defaultSynologySyncPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/Documents/SynologyDrive/99_AI_Workspace/4Gemini/config",
            "\(home)/Documents/SynologyDrive"
        ]
        for dir in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
                return "\(dir)/saymore-dictionary-sync.json"
            }
        }
        return nil
    }

    // MARK: - Lifecycle

    func configure(modelContext: ModelContext) {
        self.modelContext = modelContext
        self.lastKnownLocalSnapshot = captureLocalSnapshot(from: modelContext)

        if let observer = contextObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        contextObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleModelContextDidSave()
            }
        }

        reconfigureWatcher()
        if isEnabled {
            syncNow(reason: "launch")
        }
    }

    // MARK: - Public Actions

    func syncNow(reason: String = "manual") {
        guard isEnabled else { return }
        guard let context = modelContext else { return }
        let path = resolvedFilePath()
        guard !path.isEmpty else {
            lastError = "请先选择同步文件路径"
            return
        }

        let fileURL = URL(fileURLWithPath: path)
        let now = Date()
        let currentLocal = captureLocalSnapshot(from: context)
        let baseline = lastKnownLocalSnapshot ?? currentLocal

        // Detect explicit local deletions since last snapshot
        var localDeletedVocab: [String: Date] = [:]
        for key in baseline.vocabByLower.keys where currentLocal.vocabByLower[key] == nil {
            localDeletedVocab[key] = now
        }
        var localDeletedRepl: [String: Date] = [:]
        for key in baseline.replByTarget.keys where currentLocal.replByTarget[key] == nil {
            localDeletedRepl[key] = now
        }

        // Load remote JSON if present
        let remoteDoc: SyncDocument?
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoder = Self.makeDecoder()
                remoteDoc = try decoder.decode(SyncDocument.self, from: data)
            } catch {
                logger.error("Failed to decode remote dictionary sync file: \(error.localizedDescription, privacy: .public)")
                lastError = "读取同步文件失败：\(error.localizedDescription)"
                return
            }
        } else {
            remoteDoc = nil
        }

        // Merge vocabulary (LWW + tombstones)
        var mergedDeletedVocab = remoteDoc?.deletedVocabulary ?? [:]
        for (k, d) in localDeletedVocab {
            if let existing = mergedDeletedVocab[k] {
                mergedDeletedVocab[k] = max(existing, d)
            } else {
                mergedDeletedVocab[k] = d
            }
        }

        var mergedVocab: [String: VocabItem] = [:]
        if let remote = remoteDoc {
            for item in remote.vocabulary {
                let key = Self.vocabKey(item.word)
                guard !key.isEmpty else { continue }
                if let delDate = mergedDeletedVocab[key], delDate >= item.dateAdded {
                    continue
                }
                mergedVocab[key] = item
            }
        }
        for (key, localItem) in currentLocal.vocabByLower {
            if let delDate = mergedDeletedVocab[key], delDate >= localItem.dateAdded {
                // Deleted more recently on another machine -> do not resurrect
                continue
            }
            if let remoteItem = mergedVocab[key] {
                // Keep whichever has newer timestamp or preserve casing of newer edit
                if localItem.dateAdded > remoteItem.dateAdded {
                    mergedVocab[key] = localItem
                }
            } else {
                mergedVocab[key] = localItem
            }
            // Clear stale tombstone if re-added later
            if let delDate = mergedDeletedVocab[key], localItem.dateAdded > delDate {
                mergedDeletedVocab.removeValue(forKey: key)
            }
        }

        // Merge replacements (keyed by canonical replacementText target, matching DictionaryService)
        var mergedDeletedRepl = remoteDoc?.deletedReplacements ?? [:]
        for (k, d) in localDeletedRepl {
            if let existing = mergedDeletedRepl[k] {
                mergedDeletedRepl[k] = max(existing, d)
            } else {
                mergedDeletedRepl[k] = d
            }
        }

        var mergedRepl: [String: ReplacementItem] = [:]
        if let remote = remoteDoc {
            for item in remote.replacements {
                let key = Self.replKey(item.replacementText)
                guard !key.isEmpty else { continue }
                if let delDate = mergedDeletedRepl[key], delDate >= item.updatedAt {
                    continue
                }
                mergedRepl[key] = item
            }
        }
        for (key, localItem) in currentLocal.replByTarget {
            if let delDate = mergedDeletedRepl[key], delDate >= localItem.updatedAt {
                continue
            }
            if let remoteItem = mergedRepl[key] {
                if localItem.originalText != remoteItem.originalText {
                    // Check if local changed since baseline; if so, local edit wins; otherwise remote wins
                    let localChanged = baseline.replByTarget[key]?.originalText != localItem.originalText
                    if localChanged {
                        var updated = localItem
                        updated.updatedAt = now
                        mergedRepl[key] = updated
                    } else if localItem.updatedAt > remoteItem.updatedAt {
                        mergedRepl[key] = localItem
                    }
                }
            } else {
                mergedRepl[key] = localItem
            }
            if let delDate = mergedDeletedRepl[key], localItem.updatedAt > delDate {
                mergedDeletedRepl.removeValue(forKey: key)
            }
        }

        // Prune tombstones older than 90 days to keep JSON tidy
        let tombstoneCutoff = now.addingTimeInterval(-90 * 86400)
        mergedDeletedVocab = mergedDeletedVocab.filter { $0.value > tombstoneCutoff }
        mergedDeletedRepl = mergedDeletedRepl.filter { $0.value > tombstoneCutoff }

        // Apply merged state back to local SwiftData if needed
        let mergedLocalSnapshot = LocalSnapshot(vocabByLower: mergedVocab, replByTarget: mergedRepl)
        if mergedLocalSnapshot != currentLocal {
            applyMergedState(mergedLocalSnapshot, to: context)
        }

        // Update local baseline after applying
        lastKnownLocalSnapshot = captureLocalSnapshot(from: context)

        // Write merged document back to shared file if content differs or file doesn't exist yet
        let newDoc = SyncDocument(
            format: SyncDocument.formatIdentifier,
            schemaVersion: SyncDocument.currentSchemaVersion,
            updatedAt: now,
            updatedBy: Host.current().localizedName ?? "Mac",
            vocabulary: mergedVocab.values.sorted { $0.word.localizedCaseInsensitiveCompare($1.word) == .orderedAscending },
            deletedVocabulary: mergedDeletedVocab,
            replacements: mergedRepl.values.sorted { $0.replacementText.localizedCaseInsensitiveCompare($1.replacementText) == .orderedAscending },
            deletedReplacements: mergedDeletedRepl
        )

        let needsWrite: Bool
        if let remote = remoteDoc {
            let remoteVocab = remote.vocabulary.sorted { $0.word.localizedCaseInsensitiveCompare($1.word) == .orderedAscending }
            let remoteRepl = remote.replacements.sorted { $0.replacementText.localizedCaseInsensitiveCompare($1.replacementText) == .orderedAscending }
            needsWrite = (remoteVocab != newDoc.vocabulary)
                || (remoteRepl != newDoc.replacements)
                || (remote.deletedVocabulary != newDoc.deletedVocabulary)
                || (remote.deletedReplacements != newDoc.deletedReplacements)
        } else {
            needsWrite = true
        }

        if needsWrite {
            do {
                let parentDir = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let encoder = Self.makeEncoder()
                let data = try encoder.encode(newDoc)
                try data.write(to: fileURL, options: .atomic)
                lastFileHash = Self.sha256Hex(data)
                logger.info("Dictionary synced (\(reason, privacy: .public)): \(newDoc.vocabulary.count) vocab, \(newDoc.replacements.count) replacements")
            } catch {
                logger.error("Failed to write dictionary sync file: \(error.localizedDescription, privacy: .public)")
                lastError = "写入同步文件失败：\(error.localizedDescription)"
                return
            }
        } else if let data = try? Data(contentsOf: fileURL) {
            lastFileHash = Self.sha256Hex(data)
        }

        lastSyncedAt = now
        lastError = nil
        lastStatusMessage = "\(newDoc.vocabulary.count) 词汇 · \(newDoc.replacements.count) 替换规则"
    }

    // MARK: - Local & Remote Change Handling

    private func handleModelContextDidSave() {
        guard isEnabled, !isApplyingRemote, let context = modelContext else { return }
        let current = captureLocalSnapshot(from: context)
        guard current != lastKnownLocalSnapshot else { return }

        pendingLocalPushTask?.cancel()
        pendingLocalPushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.syncNow(reason: "localSave")
        }
    }

    private func scheduleRemotePull() {
        guard isEnabled else { return }
        pendingRemotePullTask?.cancel()
        pendingRemotePullTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.pullIfFileChanged()
        }
    }

    private func pullIfFileChanged() {
        let path = resolvedFilePath()
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        let hash = Self.sha256Hex(data)
        guard hash != lastFileHash else { return }
        syncNow(reason: "remoteChange")
    }

    // MARK: - Directory Watcher + Fallback Poll

    private func reconfigureWatcher() {
        stopWatcher()
        guard isEnabled else { return }
        let path = resolvedFilePath()
        guard !path.isEmpty else { return }

        let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentPath, isDirectory: &isDir), isDir.boolValue else {
            return
        }

        let fd = open(parentPath, O_EVTONLY)
        if fd >= 0 {
            dirFD = fd
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .attrib],
                queue: DispatchQueue.main
            )
            source.setEventHandler { [weak self] in
                self?.scheduleRemotePull()
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            dirWatcher = source
        }

        // Lightweight 30s fallback check for cloud sync clients that update metadata quietly
        pollTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pullIfFileChanged()
            }
        }
    }

    private func stopWatcher() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let watcher = dirWatcher {
            watcher.cancel()
            dirWatcher = nil
            dirFD = -1
        }
    }

    // MARK: - SwiftData Snapshot & Apply

    private func captureLocalSnapshot(from context: ModelContext) -> LocalSnapshot {
        var vocabByLower: [String: VocabItem] = [:]
        if let words = try? context.fetch(FetchDescriptor<VocabularyWord>()) {
            for w in words {
                let key = Self.vocabKey(w.word)
                guard !key.isEmpty else { continue }
                let item = VocabItem(word: w.word, dateAdded: w.dateAdded)
                if let existing = vocabByLower[key] {
                    if item.dateAdded > existing.dateAdded {
                        vocabByLower[key] = item
                    }
                } else {
                    vocabByLower[key] = item
                }
            }
        }

        var replByTarget: [String: ReplacementItem] = [:]
        if let repls = try? context.fetch(FetchDescriptor<WordReplacement>()) {
            for r in repls {
                let key = Self.replKey(r.replacementText)
                guard !key.isEmpty else { continue }
                let normalizedOrig = WordReplacementVariants.serialize(
                    WordReplacementVariants.parse(r.originalText)
                )
                let item = ReplacementItem(
                    id: r.id,
                    originalText: normalizedOrig,
                    replacementText: key,
                    dateAdded: r.dateAdded,
                    updatedAt: r.dateAdded
                )
                replByTarget[key] = item
            }
        }

        return LocalSnapshot(vocabByLower: vocabByLower, replByTarget: replByTarget)
    }

    private func applyMergedState(_ target: LocalSnapshot, to context: ModelContext) {
        isApplyingRemote = true
        defer { isApplyingRemote = false }

        // Reconcile VocabularyWord
        let existingWords = (try? context.fetch(FetchDescriptor<VocabularyWord>())) ?? []
        var existingVocabByKey: [String: VocabularyWord] = [:]
        for w in existingWords {
            let key = Self.vocabKey(w.word)
            if target.vocabByLower[key] == nil || existingVocabByKey[key] != nil {
                context.delete(w)
            } else {
                existingVocabByKey[key] = w
            }
        }
        for (key, item) in target.vocabByLower {
            if let existing = existingVocabByKey[key] {
                if existing.word != item.word {
                    existing.word = item.word
                }
            } else {
                context.insert(VocabularyWord(word: item.word, dateAdded: item.dateAdded))
            }
        }

        // Reconcile WordReplacement
        let existingRepls = (try? context.fetch(FetchDescriptor<WordReplacement>())) ?? []
        var existingReplByKey: [String: WordReplacement] = [:]
        for r in existingRepls {
            let key = Self.replKey(r.replacementText)
            if target.replByTarget[key] == nil || existingReplByKey[key] != nil {
                context.delete(r)
            } else {
                existingReplByKey[key] = r
            }
        }
        for (key, item) in target.replByTarget {
            if let existing = existingReplByKey[key] {
                if existing.originalText != item.originalText {
                    existing.originalText = item.originalText
                }
                if existing.replacementText != item.replacementText {
                    existing.replacementText = item.replacementText
                }
            } else {
                let inserted = WordReplacement(
                    originalText: item.originalText,
                    replacementText: item.replacementText,
                    dateAdded: item.dateAdded
                )
                inserted.id = item.id
                context.insert(inserted)
            }
        }

        do {
            try context.save()
        } catch {
            logger.error("Failed to save merged dictionary state: \(error.localizedDescription, privacy: .public)")
            lastError = "应用远端词库失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Helpers

    func resolvedFilePath() -> String {
        let trimmed = syncFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).expandingTildeInPath
    }

    private static func vocabKey(_ word: String) -> String {
        word.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    private static func replKey(_ replacement: String) -> String {
        replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
