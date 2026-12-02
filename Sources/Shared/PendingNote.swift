import Foundation

enum PendingNoteError: Error, LocalizedError {
    case emptyText, textTooLong, tooManyNotes
    case invalidIdentifier, duplicateIdentifier, invalidDate
    case invalidSlot, duplicateSlot, fileTooLarge

    var errorDescription: String? {
        switch self {
        case .emptyText: return "请输入待办内容"
        case .textTooLong: return "每条待办最多 \(PendingNote.maximumTextLength) 个字"
        case .tooManyNotes: return "待办数量过多"
        case .invalidIdentifier: return "待办标识不合法"
        case .duplicateIdentifier: return "待办标识重复"
        case .invalidDate: return "待办创建时间不合法"
        case .invalidSlot: return "待办位置不合法"
        case .duplicateSlot: return "待办位置重复"
        case .fileTooLarge: return "待办文件过大"
        }
    }
}

/// A personal reminder is independent of Codex sessions and task state.
struct PendingNote: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var text: String
    var createdAt: Date
    var slot: Int? = nil
    /// 2 = high, 1 = normal (also when absent), 0 = low. Set by the user in the
    /// panel, or by the Lark watcher's judge for notes it files.
    var priority: Int? = nil
    /// Messages in the note's Lark conversation over the last day, kept current
    /// by the watcher service. Hand-written notes have none.
    var heat: Int? = nil
    /// The project (a Claude desktop sidebar group id, `cg-…`) this task
    /// belongs to. Absent until it is filed, by hand or by the Lark judge.
    var project: String? = nil
    /// Where the work on this task happens once started: a Claude desktop
    /// conversation (`local_…`), or `autopilot` when handed to 自主工作. The
    /// task itself stays until the person marks it done.
    var session: String? = nil

    static func isLinkedSession(_ value: String) -> Bool {
        value == "autopilot" || ReplyItem.isSessionID(value)
    }

    static func isProjectID(_ value: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return value.hasPrefix("cg-") && (4...80).contains(value.utf8.count)
            && value.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
    }

    /// Number of hand-drawn visitor looks. Notes themselves are unlimited:
    /// seats beyond the first eight join a crowd and reuse these looks.
    static let visitorVariants = 8
    static let maximumTextLength = 2000

    static func normalizedText(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw PendingNoteError.emptyText }
        guard value.count <= maximumTextLength else { throw PendingNoteError.textTooLong }
        return value
    }

    static func validate(_ notes: [PendingNote]) throws {
        var identifiers = Set<String>()
        var slots = Set<Int>()
        for note in notes {
            guard !note.id.isEmpty, note.id.utf8.count <= 128,
                  note.id == note.id.trimmingCharacters(in: .whitespacesAndNewlines),
                  !note.id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw PendingNoteError.invalidIdentifier
            }
            guard identifiers.insert(note.id).inserted else { throw PendingNoteError.duplicateIdentifier }
            guard note.text.count <= maximumTextLength else { throw PendingNoteError.textTooLong }
            _ = try normalizedText(note.text)
            guard note.createdAt.timeIntervalSince1970.isFinite,
                  note.createdAt.timeIntervalSince1970 >= 0 else { throw PendingNoteError.invalidDate }
            if let project = note.project, !isProjectID(project) { throw PendingNoteError.invalidIdentifier }
            if let session = note.session, !isLinkedSession(session) { throw PendingNoteError.invalidIdentifier }
            if let slot = note.slot {
                guard slot >= 0, slot <= 1_000_000 else { throw PendingNoteError.invalidSlot }
                guard slots.insert(slot).inserted else { throw PendingNoteError.duplicateSlot }
            }
        }
    }

    static let highPriority = 2, normalPriority = 1, lowPriority = 0
    /// Out-of-range values from another writer are read as the nearest level
    /// instead of rejecting the whole file.
    var priorityLevel: Int { min(Self.highPriority, max(Self.lowPriority, priority ?? Self.normalPriority)) }
    var heatLevel: Int { min(9_999, max(0, heat ?? 0)) }
    /// A single message is the request itself, not a discussion: it is neither
    /// shown nor allowed to move a note ahead of hand-written ones.
    static let minimumDiscussionHeat = 2
    var discussionHeat: Int { heatLevel >= Self.minimumDiscussionHeat ? heatLevel : 0 }
    var priorityLabel: String {
        switch priorityLevel {
        case Self.highPriority: return "P0"
        case Self.lowPriority: return "P2"
        default: return "P1"
        }
    }

    /// Queue order: priority first, then how lively the discussion is, then
    /// who has waited longest. The id makes the order total and stable.
    static func outranks(_ a: PendingNote, _ b: PendingNote) -> Bool {
        if a.priorityLevel != b.priorityLevel { return a.priorityLevel > b.priorityLevel }
        if a.discussionHeat != b.discussionHeat { return a.discussionHeat > b.discussionHeat }
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        return a.id < b.id
    }

    static func ranked(_ notes: [PendingNote]) -> [PendingNote] { notes.sorted(by: outranks) }

    /// Notes filed by the Lark watcher carry this id prefix; everything else is hand-written.
    var isFromLark: Bool { id.hasPrefix("lark-") }

    /// The last https link in the note, if any (for Lark notes, the source message).
    var sourceLink: URL? {
        text.split(whereSeparator: \.isWhitespace).reversed().lazy
            .compactMap { token -> URL? in
                guard token.hasPrefix("https://"), token.utf8.count <= 2048,
                      let url = URL(string: String(token)), url.scheme == "https",
                      let host = url.host, !host.isEmpty else { return nil }
                return url
            }.first
    }

    func waitingLabel(at now: Date) -> String {
        let elapsed = now.timeIntervalSince(createdAt)
        guard elapsed.isFinite, elapsed > 0 else { return "等待 0 分钟" }
        // Keep an invalid/extreme in-memory date from overflowing conversion.
        let minutes = Int(min(elapsed / 60, Double(Int.max / 2)))
        if minutes >= 24 * 60 {
            return "等待 \(minutes / (24 * 60)) 天 \((minutes / 60) % 24) 小时"
        }
        if minutes >= 60 { return "等待 \(minutes / 60) 小时 \(minutes % 60) 分" }
        return "等待 \(minutes) 分钟"
    }
}
