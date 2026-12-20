import Foundation

/// Metadata representing a saved Gauss calculation note.
struct NoteItem: Identifiable, Equatable {
    let id: String
    let title: String
    let preview: String
    let updatedAt: Date
    let url: URL
}

/// Manages multi-note persistence under `~/Library/Application Support/Gauss/notes/<uuid>.gauss`,
/// with automatic one-time migration from legacy `current.gauss` and `history/*.gauss`.
final class DocumentController {
    private let appSupportDir: URL
    private let notesDir: URL
    private let legacyCurrentFile: URL
    private let legacyHistoryDir: URL
    private let activeNoteFile: URL
    private let migrationMarkerFile: URL

    private var saveTimer: Timer?
    private var pendingSave: (id: String, content: String)?

    /// Identifier of the currently open note.
    private(set) var activeNoteID: String = ""

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            appSupportDir = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            appSupportDir = appSupport.appendingPathComponent("Gauss")
        }

        notesDir = appSupportDir.appendingPathComponent("notes")
        legacyCurrentFile = appSupportDir.appendingPathComponent("current.gauss")
        legacyHistoryDir = appSupportDir.appendingPathComponent("history")
        activeNoteFile = notesDir.appendingPathComponent(".active_note")
        migrationMarkerFile = notesDir.appendingPathComponent(".migrated_v1")

        try? FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)

        migrateLegacyNotesIfNeeded()
        restoreOrInitializeActiveNote()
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
           !savedID.isEmpty,
           FileManager.default.fileExists(atPath: url(for: savedID).path) {
            activeNoteID = savedID
            return
        }

        if let newest = listNotes().first {
            activeNoteID = newest.id
            persistActiveNoteID(newest.id)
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
        flushPendingSave()
        let fileURL = url(for: id)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            activeNoteID = id
            persistActiveNoteID(id)
            return (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        }
        return ""
    }

    /// Creates a new note file, sets it as the active note, and returns its metadata.
    @discardableResult
    func createNote(initialContent: String = "") -> NoteItem {
        flushPendingSave()
        let id = UUID().uuidString
        let fileURL = url(for: id)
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
        guard !id.isEmpty else { return }
        let fileURL = url(for: id)
        try? content.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// Deletes the note with `id`. If it was the active note, switches to the newest
    /// remaining note or creates a fresh empty note.
    func deleteNote(id: String) {
        if pendingSave?.id == id {
            saveTimer?.invalidate()
            saveTimer = nil
            pendingSave = nil
        }

        let fileURL = url(for: id)
        try? FileManager.default.removeItem(at: fileURL)

        if activeNoteID == id {
            if let next = listNotes().first {
                activeNoteID = next.id
                persistActiveNoteID(next.id)
            } else {
                _ = createNote()
            }
        }
    }

    // MARK: - Backwards-Compatible Single-Note API

    /// Loads the currently active note's content.
    func loadCurrent() -> String {
        if activeNoteID.isEmpty {
            restoreOrInitializeActiveNote()
        }
        let fileURL = url(for: activeNoteID)
        return (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
    }

    /// Schedules a debounced save for the currently active note.
    func scheduleSave(content: String) {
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
        saveTimer?.invalidate()
        saveTimer = nil
        pendingSave = nil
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
        guard !id.isEmpty else { return nil }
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
