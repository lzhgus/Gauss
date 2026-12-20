import Foundation

/// Metadata representing a saved Gauss calculation note.
struct NoteItem: Identifiable, Equatable {
    let id: String
    let title: String
    let preview: String
    let updatedAt: Date
    let url: URL
}

/// Lightweight `NSFilePresenter` watching the active notes directory for external edits
/// (e.g. iCloud Drive, Dropbox, or Obsidian Vault sync).
private final class NotesDirectoryFilePresenter: NSObject, NSFilePresenter {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private let onDirectoryChange: (URL?) -> Void

    init(directoryURL: URL, onDirectoryChange: @escaping (URL?) -> Void) {
        self.presentedItemURL = directoryURL
        let queue = OperationQueue()
        queue.name = "com.gauss.notesFilePresenter"
        queue.maxConcurrentOperationCount = 1
        self.presentedItemOperationQueue = queue
        self.onDirectoryChange = onDirectoryChange
        super.init()
    }

    func presentedSubitemDidChange(at url: URL) {
        guard url.pathExtension.lowercased() == "gauss" else { return }
        onDirectoryChange(url)
    }

    func presentedItemDidChange() {
        onDirectoryChange(nil)
    }
}

/// Manages multi-note persistence under `~/Library/Application Support/Gauss/notes/<uuid>.gauss`
/// (or a user-configured sync folder), with automatic one-time migration from legacy `current.gauss`
/// and `history/*.gauss`, plus `NSFilePresenter` monitoring for external edits.
final class DocumentController {
    private let appSupportDir: URL
    private let defaultNotesDir: URL
    private(set) var notesDir: URL
    private(set) var customNotesFolderURL: URL?
    private let legacyCurrentFile: URL
    private let legacyHistoryDir: URL
    private let migrationMarkerFile: URL

    private var activeNoteFile: URL {
        notesDir.appendingPathComponent(".active_note")
    }

    private var saveTimer: Timer?
    private var pendingSave: (id: String, content: String)?
    private var filePresenter: NotesDirectoryFilePresenter?
    private var externalChangeDebounceWorkItem: DispatchWorkItem?
    private var lastInternalWriteDate: Date = .distantPast
    private var lastWrittenContentByID: [String: String] = [:]

    /// Called on the main thread when an external process modifies a `.gauss` note in `notesDir`.
    var onExternalChange: (() -> Void)?

    /// Whether an `NSFilePresenter` is currently registered with `NSFileCoordinator`.
    var isFilePresenterActive: Bool {
        filePresenter != nil
    }

    /// Identifier of the currently open note.
    private(set) var activeNoteID: String = ""

    init(baseDirectory: URL? = nil, customNotesFolder: URL? = nil) {
        if let baseDirectory {
            appSupportDir = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            appSupportDir = appSupport.appendingPathComponent("Gauss")
        }

        defaultNotesDir = appSupportDir.appendingPathComponent("notes")
        legacyCurrentFile = appSupportDir.appendingPathComponent("current.gauss")
        legacyHistoryDir = appSupportDir.appendingPathComponent("history")
        migrationMarkerFile = defaultNotesDir.appendingPathComponent(".migrated_v1")

        // Determine initial notes folder: explicit parameter, or Settings (for default production instance)
        let resolvedCustom: URL?
        if let customNotesFolder {
            resolvedCustom = customNotesFolder
        } else if baseDirectory == nil, let configuredPath = Settings.shared.customNotesFolder {
            resolvedCustom = URL(fileURLWithPath: configuredPath, isDirectory: true)
        } else {
            resolvedCustom = nil
        }

        self.customNotesFolderURL = resolvedCustom
        self.notesDir = resolvedCustom ?? defaultNotesDir

        try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: defaultNotesDir, withIntermediateDirectories: true)
        if let resolvedCustom {
            try? FileManager.default.createDirectory(at: resolvedCustom, withIntermediateDirectories: true)
        }

        if resolvedCustom == nil {
            migrateLegacyNotesIfNeeded()
        }
        restoreOrInitializeActiveNote()
        startFilePresenter()
    }

    deinit {
        saveTimer?.invalidate()
        externalChangeDebounceWorkItem?.cancel()
        stopFilePresenter()
    }

    // MARK: - Custom Sync Folder & NSFilePresenter

    /// Switches the active notes storage directory to `url` (or resets to the default
    /// Application Support directory when `url` is `nil`), re-registering `NSFilePresenter`.
    func setCustomNotesFolder(_ url: URL?) {
        flushPendingSave()
        stopFilePresenter()

        if let url {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            customNotesFolderURL = url
            notesDir = url
        } else {
            try? FileManager.default.createDirectory(at: defaultNotesDir, withIntermediateDirectories: true)
            customNotesFolderURL = nil
            notesDir = defaultNotesDir
        }

        lastWrittenContentByID.removeAll()
        activeNoteID = ""
        restoreOrInitializeActiveNote()
        startFilePresenter()
    }

    /// Registers an `NSFilePresenter` for the current `notesDir`.
    func startFilePresenter() {
        stopFilePresenter()
        let presenter = NotesDirectoryFilePresenter(directoryURL: notesDir) { [weak self] changedURL in
            self?.handleFilePresenterNotification(at: changedURL)
        }
        NSFileCoordinator.addFilePresenter(presenter)
        filePresenter = presenter
    }

    /// Unregisters the active `NSFilePresenter` to avoid retain cycles or coordinator leaks.
    func stopFilePresenter() {
        externalChangeDebounceWorkItem?.cancel()
        externalChangeDebounceWorkItem = nil
        if let presenter = filePresenter {
            NSFileCoordinator.removeFilePresenter(presenter)
            filePresenter = nil
        }
    }

    /// Validates that `id` is a safe single-component note identifier contained strictly inside `notesDir`.
    func isValidNoteID(_ id: String) -> Bool {
        guard !id.isEmpty,
              !id.hasPrefix("."),
              !id.contains("/"),
              !id.contains("\\"),
              !id.contains(".."),
              !id.contains("\0") else {
            return false
        }
        let candidate = notesDir.appendingPathComponent("\(id).gauss").standardizedFileURL
        return candidate.deletingLastPathComponent() == notesDir.standardizedFileURL
    }

    func handleFilePresenterNotification(at changedURL: URL?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.externalChangeDebounceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard self.isValidNoteID(self.activeNoteID) else { return }
                // Never overwrite unsaved in-flight user edits waiting in the debounce buffer
                if self.pendingSave?.id == self.activeNoteID {
                    return
                }
                let activeURL = self.url(for: self.activeNoteID)
                let diskContent = (try? String(contentsOf: activeURL, encoding: .utf8)) ?? ""
                // Suppress echoes whenever disk matches the last known content for the active note
                if diskContent == self.lastWrittenContentByID[self.activeNoteID] {
                    return
                }
                self.lastWrittenContentByID[self.activeNoteID] = diskContent
                self.onExternalChange?()
            }
            self.externalChangeDebounceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
    }

    /// Returns the note ID if `fileURL` points directly to a `.gauss` note inside `notesDir`.
    func noteIDIfManaged(fileURL: URL) -> String? {
        let dirPath = notesDir.standardizedFileURL.path
        let parentPath = fileURL.deletingLastPathComponent().standardizedFileURL.path
        guard parentPath == dirPath, fileURL.pathExtension.lowercased() == "gauss" else {
            return nil
        }
        let id = fileURL.deletingPathExtension().lastPathComponent
        return isValidNoteID(id) ? id : nil
    }

    // MARK: - Migration

    private func migrateLegacyNotesIfNeeded() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: migrationMarkerFile.path) else { return }

        let existingNotes = noteFileURLs()
        if existingNotes.isEmpty {
            var migratedCurrentID: String?

            // 1. Migrate legacy history/*.gauss files (oldest first)
            if let historyFiles = try? fm.contentsOfDirectory(
                at: legacyHistoryDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                let gaussHistory = historyFiles
                    .filter { $0.pathExtension == "gauss" }
                    .sorted {
                        let d1 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        let d2 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        return d1 < d2
                    }

                for fileURL in gaussHistory {
                    guard let content = try? String(contentsOf: fileURL, encoding: .utf8),
                          !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        continue
                    }
                    let id = UUID().uuidString
                    let dest = url(for: id)
                    try? content.write(to: dest, atomically: true, encoding: .utf8)
                    if let modDate = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                        try? fm.setAttributes([.modificationDate: modDate], ofItemAtPath: dest.path)
                    }
                }
            }

            // 2. Migrate legacy current.gauss
            if fm.fileExists(atPath: legacyCurrentFile.path),
               let content = try? String(contentsOf: legacyCurrentFile, encoding: .utf8) {
                let id = UUID().uuidString
                let dest = url(for: id)
                try? content.write(to: dest, atomically: true, encoding: .utf8)
                if let modDate = try? legacyCurrentFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                    try? fm.setAttributes([.modificationDate: modDate], ofItemAtPath: dest.path)
                }
                migratedCurrentID = id
            }

            if let id = migratedCurrentID {
                persistActiveNoteID(id)
            }
        }

        try? "v1".write(to: migrationMarkerFile, atomically: true, encoding: .utf8)
    }

    private func restoreOrInitializeActiveNote() {
        if let savedID = try? String(contentsOf: activeNoteFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           isValidNoteID(savedID),
           FileManager.default.fileExists(atPath: url(for: savedID).path) {
            activeNoteID = savedID
            let loaded = (try? String(contentsOf: url(for: savedID), encoding: .utf8)) ?? ""
            lastWrittenContentByID[savedID] = loaded
            return
        }

        if let newest = listNotes().first {
            activeNoteID = newest.id
            persistActiveNoteID(newest.id)
            let loaded = (try? String(contentsOf: url(for: newest.id), encoding: .utf8)) ?? ""
            lastWrittenContentByID[newest.id] = loaded
        } else {
            let item = createNote()
            activeNoteID = item.id
        }
    }

    // MARK: - Multi-Note API

    /// Returns all saved notes ordered by most recently updated first.
    func listNotes() -> [NoteItem] {
        noteFileURLs()
            .compactMap { makeNoteItem(from: $0) }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.id < rhs.id
            }
    }

    /// Filters notes by case-insensitive substring match on title or full content.
    func searchNotes(query: String) -> [NoteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return listNotes() }
        let needle = trimmed.lowercased()

        return listNotes().filter { item in
            if item.title.lowercased().contains(needle) {
                return true
            }
            if let content = try? String(contentsOf: item.url, encoding: .utf8) {
                return content.lowercased().contains(needle)
            }
            return false
        }
    }

    /// Loads the content for `id` and marks it as the active note.
    func loadNote(id: String) -> String {
        guard isValidNoteID(id) else {
            if !isValidNoteID(activeNoteID) {
                restoreOrInitializeActiveNote()
            }
            return ""
        }
        flushPendingSave()
        let fileURL = url(for: id)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            activeNoteID = id
            persistActiveNoteID(id)
            let loaded = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
            lastWrittenContentByID[id] = loaded
            return loaded
        }
        return ""
    }

    /// Creates a new note file, sets it as the active note, and returns its metadata.
    @discardableResult
    func createNote(initialContent: String = "") -> NoteItem {
        flushPendingSave()
        let id = UUID().uuidString
        let fileURL = url(for: id)
        lastInternalWriteDate = Date()
        lastWrittenContentByID[id] = initialContent
        try? initialContent.write(to: fileURL, atomically: true, encoding: .utf8)
        activeNoteID = id
        persistActiveNoteID(id)
        return makeNoteItem(from: fileURL) ?? NoteItem(
            id: id,
            title: Self.extractTitle(from: initialContent),
            preview: Self.extractPreview(from: initialContent),
            updatedAt: Date(),
            url: fileURL
        )
    }

    /// Immediately saves `content` to the note identified by `id`.
    func save(content: String, for id: String) {
        guard isValidNoteID(id) else { return }
        let fileURL = url(for: id)
        lastInternalWriteDate = Date()
        lastWrittenContentByID[id] = content
        try? content.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// Deletes the note with `id`. If it was the active note, switches to the newest
    /// remaining note or creates a fresh empty note.
    func deleteNote(id: String) {
        guard isValidNoteID(id) else { return }
        if pendingSave?.id == id {
            saveTimer?.invalidate()
            saveTimer = nil
            pendingSave = nil
        }

        lastInternalWriteDate = Date()
        lastWrittenContentByID.removeValue(forKey: id)
        let fileURL = url(for: id)
        try? FileManager.default.removeItem(at: fileURL)

        if activeNoteID == id {
            if let next = listNotes().first {
                activeNoteID = next.id
                persistActiveNoteID(next.id)
                let loaded = (try? String(contentsOf: url(for: next.id), encoding: .utf8)) ?? ""
                lastWrittenContentByID[next.id] = loaded
            } else {
                _ = createNote()
            }
        }
    }

    // MARK: - Backwards-Compatible Single-Note API

    /// Loads the currently active note's content.
    func loadCurrent() -> String {
        if !isValidNoteID(activeNoteID) {
            restoreOrInitializeActiveNote()
        }
        let fileURL = url(for: activeNoteID)
        let loaded = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        lastWrittenContentByID[activeNoteID] = loaded
        return loaded
    }

    /// Schedules a debounced save for the currently active note.
    func scheduleSave(content: String) {
        if !isValidNoteID(activeNoteID) {
            restoreOrInitializeActiveNote()
        }
        let targetID = activeNoteID
        pendingSave = (id: targetID, content: content)
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.save(content: content, for: targetID)
            if self.pendingSave?.id == targetID {
                self.pendingSave = nil
            }
        }
    }

    /// Cancels any pending debounced save without writing stale content to disk.
    func cancelPendingSave() {
        saveTimer?.invalidate()
        saveTimer = nil
        pendingSave = nil
    }

    /// Flushes any pending debounced save immediately.
    func flushPendingSave() {
        saveTimer?.invalidate()
        saveTimer = nil
        if let pending = pendingSave {
            save(content: pending.content, for: pending.id)
            pendingSave = nil
        }
    }

    /// Saves `content` immediately to the currently active note.
    func save(content: String) {
        cancelPendingSave()
        if !isValidNoteID(activeNoteID) {
            restoreOrInitializeActiveNote()
        }
        save(content: content, for: activeNoteID)
    }

    /// Preserves the current note if non-empty and switches to a brand-new empty note.
    func archiveAndClear() -> String {
        flushPendingSave()
        let current = loadCurrent()
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = createNote(initialContent: "")
        }
        return ""
    }

    // MARK: - Helpers

    private func url(for id: String) -> URL {
        notesDir.appendingPathComponent("\(id).gauss")
    }

    private func persistActiveNoteID(_ id: String) {
        try? id.write(to: activeNoteFile, atomically: true, encoding: .utf8)
    }

    private func noteFileURLs() -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: notesDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.filter { $0.pathExtension == "gauss" }
    }

    private func makeNoteItem(from fileURL: URL) -> NoteItem? {
        let id = fileURL.deletingPathExtension().lastPathComponent
        guard isValidNoteID(id) else { return nil }
        let content = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        return NoteItem(
            id: id,
            title: Self.extractTitle(from: content),
            preview: Self.extractPreview(from: content),
            updatedAt: modDate,
            url: fileURL
        )
    }

    static func extractTitle(from content: String) -> String {
        let lines = content.components(separatedBy: "\n")
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("#") {
                let stripped = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                return stripped.isEmpty ? "Untitled" : stripped
            }
            return trimmed
        }
        return "Untitled"
    }

    static func extractPreview(from content: String) -> String {
        let nonEmpty = content
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard nonEmpty.count >= 2 else { return "" }
        let second = nonEmpty[1]
        if second.count > 80 {
            return String(second.prefix(80)) + "…"
        }
        return second
    }
}
