import Foundation

/// Notes are durable user input, independent of transient Codex snapshots.
/// Publish mutations only after the separate inbox file has been saved.
final class PendingNoteInbox {
    private let store: PendingNoteStore
    private(set) var notes: [PendingNote] = []
    private(set) var loadError: String?
    private var lastRemoved: PendingNote?
    var canUndo: Bool { lastRemoved != nil && loadError == nil }

    private var lastSeenStamp: FileStamp?

    /// External writers (e.g. a Lark watcher agent) replace the file atomically;
    /// mtime + size + inode is enough to notice that without re-decoding every tick.
    private struct FileStamp: Equatable { let modified: Date?; let size: Int?; let inode: UInt64? }

    private func currentStamp() -> FileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: store.url.path) else { return nil }
        return FileStamp(modified: attributes[.modificationDate] as? Date,
                         size: (attributes[.size] as? NSNumber)?.intValue,
                         inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    /// Pick up notes written by other local processes. Returns true when the
    /// visible list changed. A damaged external write keeps the last good list
    /// and surfaces an error instead of discarding notes.
    @discardableResult
    func reloadIfChanged() -> Bool {
        let stamp = currentStamp()
        guard stamp != lastSeenStamp else { return false }
        lastSeenStamp = stamp
        do {
            let next = try store.read()
            loadError = nil
            guard next != notes else { return false }
            notes = next
            return true
        } catch {
            loadError = "无法读取门外待办，原文件已保留：\(store.url.path)\n\(error.localizedDescription)"
            return false
        }
    }

    init(store: PendingNoteStore, fallback: [PendingNote] = []) {
        self.store = store
        lastSeenStamp = currentStamp()
        do {
            notes = try store.read()
        } catch {
            // A valid shared snapshot may still show the last known notes, but
            // never silently overwrite a damaged inbox with that fallback.
            if (try? PendingNote.validate(fallback)) != nil { notes = fallback }
            loadError = "无法读取门外待办，原文件已保留：\(store.url.path)\n\(error.localizedDescription)"
        }
    }

    func add(_ raw: String, project: String? = nil, at date: Date = Date()) throws {
        try ensureWritable()
        let text = try PendingNote.normalizedText(raw)
        var next = notes
        var note = PendingNote(text: text, createdAt: date, slot: availableSlot(in: next))
        note.project = project.flatMap { PendingNote.isProjectID($0) ? $0 : nil }
        next.append(note)
        try store.write(next)
        lastSeenStamp = currentStamp()
        notes = next
    }

    func remove(id: String) throws {
        try ensureWritable()
        guard let note = notes.first(where: { $0.id == id }) else { return }
        let next = notes.filter { $0.id != id }
        try store.write(next)
        lastSeenStamp = currentStamp()
        notes = next
        lastRemoved = note
    }

    /// Only the level changes; seat, text and waiting time stay as they are.
    func setPriority(id: String, to level: Int) throws {
        try ensureWritable()
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        var next = notes
        let clamped = min(PendingNote.highPriority, max(PendingNote.lowPriority, level))
        next[index].priority = clamped == PendingNote.normalPriority ? nil : clamped
        guard next != notes else { return }
        try store.write(next)
        lastSeenStamp = currentStamp()
        notes = next
    }

    /// Ties a task to the conversation (or 自主工作) now working on it. The
    /// task stays on the list; only the person removes it.
    func setSession(id: String, to session: String?) throws {
        try ensureWritable()
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        if let session, !PendingNote.isLinkedSession(session) { throw PendingNoteError.invalidIdentifier }
        var next = notes
        next[index].session = session
        guard next != notes else { return }
        try store.write(next)
        lastSeenStamp = currentStamp()
        notes = next
    }

    /// Files a task under a project, or takes it out of every project (nil).
    func setProject(id: String, to project: String?) throws {
        try ensureWritable()
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        if let project, !PendingNote.isProjectID(project) { throw PendingNoteError.invalidIdentifier }
        var next = notes
        next[index].project = project
        guard next != notes else { return }
        try store.write(next)
        lastSeenStamp = currentStamp()
        notes = next
    }

    func undoRemoval() throws {
        try ensureWritable()
        guard var note = lastRemoved else { return }
        if note.slot == nil || notes.contains(where: { $0.slot == note.slot }) {
            note.slot = availableSlot(in: notes)
        }
        let next = (notes + [note]).sorted { $0.createdAt < $1.createdAt }
        try store.write(next)
        lastSeenStamp = currentStamp()
        notes = next
        lastRemoved = nil
    }

    /// Lowest free seat; there is no upper bound, later seats join the crowd.
    private func availableSlot(in notes: [PendingNote]) -> Int? {
        let occupied = Set(notes.compactMap(\.slot))
        var slot = 0
        while occupied.contains(slot) { slot += 1 }
        return slot
    }

    private func ensureWritable() throws {
        // Merge on top of whatever another local writer saved since our last look.
        reloadIfChanged()
        if let loadError {
            throw NSError(domain: "VirtualWorkplace.PendingNotes", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: loadError])
        }
    }
}
