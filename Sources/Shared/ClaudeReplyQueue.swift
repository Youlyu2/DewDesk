import Foundation
import Darwin

/// The few fields of one Claude desktop session file that say whether the
/// conversation is waiting for its person. The file is the desktop app's own
/// bookkeeping and has no published format, so every field is optional and a
/// file that does not look right is simply not listed.
struct ClaudeDesktopSessionRecord: Equatable {
    var id: String
    var title: String
    var archived = false
    /// The last assistant message the app recorded for the conversation.
    var lastAssistant: String? = nil
    /// When the last turn started or stopped.
    var edge: Date? = nil
    /// When the person last brought the conversation to the front.
    var focused: Date? = nil
    /// The app's own summary of the last turn; nil when it describes an earlier one.
    var summaryCategory: String? = nil
    var summaryDetail: String? = nil
    var summaryNeed: String? = nil
    var wrapNeed: String? = nil
    /// The closing question shown under the last answer; nil for an earlier one.
    var answerAsk: String? = nil
    var answerBlocked = false
    /// The folder the conversation works in, and when it last did anything.
    var folder: String? = nil
    var active: Date? = nil
    var created: Date? = nil
    /// The conversation this one was forked or spawned from, if any.
    var parent: String? = nil
    /// Runs of a scheduled task belong to the task, not to a project.
    var scheduled = false

    static func parse(_ data: Data) -> ClaudeDesktopSessionRecord? {
        guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = row["sessionId"] as? String, ReplyItem.isSessionID(id) else { return nil }
        func text(_ value: Any?, _ limit: Int) -> String? {
            ClaudeTranscriptAccumulator.publicText(value, limit: limit)
        }
        func date(_ key: String) -> Date? {
            guard let value = (row[key] as? NSNumber)?.doubleValue, value.isFinite, value > 0 else { return nil }
            return Date(timeIntervalSince1970: value / 1000)
        }
        var record = ClaudeDesktopSessionRecord(id: id, title: text(row["title"], ReplyItem.maximumTitle) ?? "Claude 会话")
        record.archived = row["isArchived"] as? Bool ?? false
        if let last = row["lastAssistantUuid"] as? String, !last.isEmpty, last.utf8.count <= ReplyItem.maximumTurn {
            record.lastAssistant = last
        }
        record.edge = date("lastTurnEdgeAt") ?? date("lastActivityAt")
        record.active = date("lastActivityAt") ?? record.edge
        record.created = date("createdAt")
        let spawned = (row["spawnedFrom"] as? [String: Any])?["sessionId"] as? String
        record.parent = [spawned, row["forkedFromSessionId"] as? String].compactMap { $0 }
            .first { ReplyItem.isSessionID($0) && $0 != id }
        record.scheduled = row["scheduledTaskId"] is String
        if let folder = row["cwd"] as? String, folder.hasPrefix("/"), folder.utf8.count <= 1024 { record.folder = folder }
        record.focused = date("lastFocusedAt")
        // A summary or a question left over from an earlier turn says nothing
        // about where the conversation stands now.
        if let summary = row["postTurnSummary"] as? [String: Any], let last = record.lastAssistant,
           summary["summarizes_uuid"] as? String == last {
            record.summaryCategory = summary["status_category"] as? String
            record.summaryDetail = text(summary["status_detail"], ReplyItem.maximumAsk)
            record.summaryNeed = text(summary["needs_action"], ReplyItem.maximumAsk)
            record.wrapNeed = text((row["turnWrapUp"] as? [String: Any])?["needsUser"], ReplyItem.maximumAsk)
        }
        if let answer = row["answerBox"] as? [String: Any], let last = record.lastAssistant,
           answer["afterUuid"] as? String == last {
            record.answerAsk = text(answer["ask"], ReplyItem.maximumAsk)
            record.answerBlocked = answer["blocked"] as? Bool ?? false
        }
        return record
    }
}

/// Reads the Claude desktop app's session files and the Claude Code process
/// registry, and lists the conversations that have stopped for their person.
/// Strictly read-only: nothing is written to either folder, no conversation is
/// opened, answered or marked as seen, and no transcript is read.
final class ClaudeReplyScanner {
    typealias LiveStates = () -> [String: ClaudeDesktopLiveState]
    /// A closing question about an optional next step stops mattering.
    static let questionLifetime: TimeInterval = 7 * 86_400
    /// A finished turn nobody looked at is old news after a few days.
    static let finishedLifetime: TimeInterval = 3 * 86_400
    /// Someone who opened the conversation shortly before it finished was
    /// most likely watching it finish.
    static let watchedMargin: TimeInterval = 300
    private static let maximumFolders = 16
    private static let maximumFiles = 512
    private static let maximumBytes = 1024 * 1024

    private struct Cached {
        var modified: Date
        var size: Int
        var record: ClaudeDesktopSessionRecord?
    }
    private let root: URL
    private let liveStates: LiveStates
    private var cache: [String: Cached] = [:]

    static var defaultRoot: URL {
        // For checks against a fixture folder, like CLAUDE_CONFIG_DIR for the registry.
        if let path = ProcessInfo.processInfo.environment["DEWDESK_CLAUDE_DESKTOP_SESSIONS"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir }.map { String(cString: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions", isDirectory: true)
    }

    init(root: URL? = nil, liveStates: @escaping LiveStates) {
        self.root = root ?? Self.defaultRoot
        self.liveStates = liveStates
    }

    /// Nil when the desktop app has never kept sessions on this Mac.
    func scan(at now: Date = Date()) -> [ReplyItem]? {
        autoreleasepool { scanOnce(at: now) }
    }

    private func scanOnce(at now: Date) -> [ReplyItem]? {
        let manager = FileManager.default
        guard let accounts = try? manager.contentsOfDirectory(atPath: root.path) else { cache.removeAll(); return nil }
        var paths: [String] = []
        // <account>/<organisation>/local_<id>.json
        for account in accounts.sorted().prefix(Self.maximumFolders) {
            let accountURL = root.appendingPathComponent(account, isDirectory: true)
            guard let organisations = try? manager.contentsOfDirectory(atPath: accountURL.path) else { continue }
            for organisation in organisations.sorted().prefix(Self.maximumFolders) {
                let folder = accountURL.appendingPathComponent(organisation, isDirectory: true)
                guard let names = try? manager.contentsOfDirectory(atPath: folder.path) else { continue }
                for name in names where name.hasPrefix("local_") && name.hasSuffix(".json") {
                    paths.append(folder.appendingPathComponent(name).path)
                }
            }
        }
        paths = Array(paths.sorted().prefix(Self.maximumFiles))
        var next: [String: Cached] = [:]
        var records: [String: ClaudeDesktopSessionRecord] = [:]
        for path in paths {
            // A link is never followed out of the folder.
            guard let attributes = try? manager.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue, size > 0, size <= Self.maximumBytes,
                  let modified = attributes[.modificationDate] as? Date else { continue }
            var entry = cache[path]
            if entry?.modified != modified || entry?.size != size {
                let record = (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap(ClaudeDesktopSessionRecord.parse)
                entry = Cached(modified: modified, size: size, record: record)
            }
            next[path] = entry
            guard let record = entry?.record else { continue }
            if let other = records[record.id], (other.edge ?? .distantPast) >= (record.edge ?? .distantPast) { continue }
            records[record.id] = record
        }
        cache = next
        let live = liveStates()
        return ReplyItem.ranked(records.values.compactMap { Self.item(for: $0, live: live[$0.id], now: now) })
    }

    /// Every readable session file as of the last scan (scans when asked first).
    func records(at now: Date = Date()) -> [ClaudeDesktopSessionRecord] {
        _ = scan(at: now)
        var latest: [String: ClaudeDesktopSessionRecord] = [:]
        for record in cache.values.compactMap(\.record) {
            if let other = latest[record.id], (other.active ?? .distantPast) >= (record.active ?? .distantPast) { continue }
            latest[record.id] = record
        }
        return Array(latest.values)
    }

    /// The folders recent, unarchived conversations work in, busiest first.
    /// This is how Dewdesk learns where the person's projects are.
    func workingFolders(at now: Date = Date(), within: TimeInterval = 30 * 86_400) -> [String] {
        _ = scan(at: now)
        var counts: [String: Int] = [:]
        for record in cache.values.compactMap(\.record) where !record.archived {
            guard let folder = record.folder, let active = record.active, now.timeIntervalSince(active) <= within else { continue }
            counts[folder, default: 0] += 1
        }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
    }

    /// Where one conversation stands. The process registry knows what is
    /// happening this second; the session file knows how the last turn ended.
    static func item(for record: ClaudeDesktopSessionRecord, live: ClaudeDesktopLiveState?,
                     now: Date) -> ReplyItem? {
        guard !record.archived else { return nil }
        if let live {
            if live.run == .busy { return nil }
            if live.run == .waiting {
                let since = min(live.updatedAt, now)
                return ReplyItem(id: record.id, title: record.title, kind: .approval, ask: nil, since: since,
                                 turn: "dialog-\(Int(since.timeIntervalSince1970))")
            }
        }
        guard let turn = record.lastAssistant, let edge = record.edge else { return nil }
        let since = min(edge, now), age = now.timeIntervalSince(since)
        func item(_ kind: ReplyItem.Kind, _ ask: String?) -> ReplyItem {
            ReplyItem(id: record.id, title: record.title, kind: kind, ask: ask, since: since, turn: turn)
        }
        if record.answerBlocked && record.answerAsk != nil || record.summaryCategory == "blocked" {
            return item(.blocked, record.answerAsk ?? record.summaryNeed ?? record.wrapNeed ?? record.summaryDetail)
        }
        if let ask = record.answerAsk {
            return age <= questionLifetime ? item(.question, ask) : nil
        }
        guard record.summaryCategory == "completed" || record.summaryCategory == "review_ready",
              age <= finishedLifetime else { return nil }
        let watched = record.focused.map { since.timeIntervalSince($0) <= watchedMargin } ?? false
        return watched ? nil : item(.finished, record.summaryDetail)
    }
}

/// Decides when the character should wave: a conversation has newly started
/// waiting for an answer. What was already waiting when watching began, and
/// turns that merely finished, are not news.
struct ReplyGreeter {
    static let minimumGap: TimeInterval = 60
    private var seen: Set<String>?
    private var last = Date.distantPast

    mutating func reset() { seen = nil }

    /// `busy` is true while the character is already doing something.
    mutating func shouldGreet(_ items: [ReplyItem], busy: Bool, at now: Date) -> Bool {
        let waiting = Set(items.filter(\.needsReply).map { "\($0.id)|\($0.turn)" })
        defer { seen = waiting }
        guard let seen, !waiting.isSubset(of: seen), !busy, now.timeIntervalSince(last) >= Self.minimumGap else { return false }
        last = now
        return true
    }
}

/// Which items the person asked Dewdesk to stop listing. Kept in Dewdesk's own
/// folder: nothing about the conversation itself changes, and its next turn
/// brings it back.
struct ReplyDismissals {
    private static let maximumEntries = 512
    let url: URL
    private(set) var turns: [String: String] = [:]

    init(url: URL) {
        self.url = url
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 256 * 1024,
              let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        turns = saved.filter { ReplyItem.isSessionID($0.key) && !$0.value.isEmpty && $0.value.utf8.count <= ReplyItem.maximumTurn }
    }

    var count: Int { turns.count }
    func hides(_ item: ReplyItem) -> Bool { turns[item.id] == item.turn }

    mutating func dismiss(_ item: ReplyItem) throws {
        guard ReplyItem.isSessionID(item.id), !item.turn.isEmpty, item.turn.utf8.count <= ReplyItem.maximumTurn else { return }
        if turns[item.id] == nil, turns.count >= Self.maximumEntries, let oldest = turns.keys.sorted().first {
            turns.removeValue(forKey: oldest)
        }
        turns[item.id] = item.turn
        try save()
    }

    mutating func restoreAll() throws {
        turns.removeAll()
        try save()
    }

    /// An entry whose conversation has moved on to another turn hides nothing.
    /// A conversation that is merely out of the list for a moment keeps its entry.
    mutating func prune(to items: [ReplyItem]) {
        let current = Dictionary(items.map { ($0.id, $0.turn) }, uniquingKeysWith: { first, _ in first })
        let kept = turns.filter { current[$0.key] == nil || current[$0.key] == $0.value }
        guard kept.count != turns.count else { return }
        turns = kept
        try? save()
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(turns).write(to: url, options: .atomic)
    }
}

/// Rescans every few seconds on a utility queue and publishes only changes.
final class ClaudeReplyObserver {
    var onUpdate: (([ReplyItem]?) -> Void)?
    private let queue = DispatchQueue(label: "virtual-workplace.claude-replies", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var generation = 0
    private let root: URL?
    private let claudeHome: URL?

    init(root: URL? = nil, claudeHome: URL? = nil) {
        self.root = root
        self.claudeHome = claudeHome
    }
    deinit { stop() }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return timer != nil
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard timer == nil else { return }
        generation += 1
        let current = generation
        let registry = ClaudeSessionScanner(home: claudeHome)
        let scanner = ClaudeReplyScanner(root: root) { registry.desktopStates() }
        var last: [ReplyItem]??
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: 3.0, leeway: .milliseconds(500))
        source.setEventHandler { [weak self] in
            let result = scanner.scan(at: Date())
            if let last, last == result { return }
            last = .some(result)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.matches(current) else { return }
                self.onUpdate?(result)
            }
        }
        timer = source
        source.resume()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        timer?.cancel(); timer = nil
        generation += 1
    }

    private func matches(_ value: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return timer != nil && value == generation
    }
}
