import Foundation

@main
struct ClaudeReplyTests {
    private static var checks = 0
    private static func expect(_ value: @autoclosure () -> Bool, _ description: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(description)") }
    }

    private static let now = Date(timeIntervalSince1970: 1_796_000_000)
    private static func ms(_ secondsAgo: TimeInterval) -> Double { (now.timeIntervalSince1970 - secondsAgo) * 1000 }

    /// A session file the way the desktop app writes it, with unrelated fields left in.
    private static func session(_ id: String, title: String = "会话", last: String? = "a-1", endedAgo: TimeInterval = 600,
                                focusedAgo: TimeInterval? = 900, archived: Bool = false,
                                summary: [String: Any]? = nil, answer: [String: Any]? = nil,
                                wrap: [String: Any]? = nil) -> [String: Any] {
        var row: [String: Any] = ["sessionId": id, "cliSessionId": "cli-\(id)", "title": title, "isArchived": archived,
                                  "lastTurnEdgeAt": ms(endedAgo), "lastActivityAt": ms(endedAgo),
                                  "promptAppendSnapshot": ["append": "SECRET PROMPT"], "model": "m"]
        if let last { row["lastAssistantUuid"] = last }
        if let focusedAgo { row["lastFocusedAt"] = ms(focusedAgo) }
        if let summary { row["postTurnSummary"] = summary }
        if let answer { row["answerBox"] = answer }
        if let wrap { row["turnWrapUp"] = wrap }
        return row
    }
    private static func record(_ row: [String: Any]) -> ClaudeDesktopSessionRecord? {
        ClaudeDesktopSessionRecord.parse(try! JSONSerialization.data(withJSONObject: row))
    }
    private static func item(_ row: [String: Any], live: ClaudeDesktopLiveState? = nil) -> ReplyItem? {
        record(row).flatMap { ClaudeReplyScanner.item(for: $0, live: live, now: now) }
    }
    private static func completed(_ uuid: String = "a-1", detail: String = "改好了") -> [String: Any] {
        ["status_category": "completed", "status_detail": detail, "needs_action": "", "summarizes_uuid": uuid]
    }
    private static func blocked(_ uuid: String = "a-1", need: String = "要提交吗？") -> [String: Any] {
        ["status_category": "blocked", "status_detail": "卡在审批", "needs_action": need, "summarizes_uuid": uuid]
    }

    static func main() throws {
        let a = "local_aaaaaaaa-0000-4000-8000-000000000001"

        // How the last turn ended.
        var found = item(session(a, title: "发布单检查", summary: blocked(),
                                 answer: ["afterUuid": "a-1", "ask": "可以提交审批吗？", "blocked": true],
                                 wrap: ["description": "x", "needsUser": "可以按这个提交吗？"]))
        expect(found?.kind == .blocked && found?.ask == "可以提交审批吗？" && found?.title == "发布单检查",
               "a turn that ended blocked is listed with the question shown under the answer")
        expect(found?.since == now.addingTimeInterval(-600) && found?.turn == "a-1" && found?.needsReply == true,
               "it has been waiting since the turn stopped, and is tied to that turn")
        found = item(session(a, summary: blocked(need: "先做哪个？"), wrap: ["needsUser": "跑一下这两条命令？"]))
        expect(found?.kind == .blocked && found?.ask == "先做哪个？", "without a closing question the summary's needed action is shown")
        found = item(session(a, summary: blocked(need: ""), wrap: ["needsUser": "跑一下这两条命令？"]))
        expect(found?.ask == "跑一下这两条命令？", "then the wrap-up's request")
        found = item(session(a, summary: blocked(need: "")))
        expect(found?.kind == .blocked && found?.ask == "卡在审批", "then what it is stuck on")
        found = item(session(a, answer: ["afterUuid": "a-1", "ask": "建这个测试吗？", "blocked": true]))
        expect(found?.kind == .blocked, "a blocking question counts before the summary has been written")

        found = item(session(a, summary: completed(), answer: ["afterUuid": "a-1", "ask": "要我起草吗？", "actions": [["label": "好"]]]))
        expect(found?.kind == .question && found?.ask == "要我起草吗？" && found?.needsReply == true,
               "a finished turn that closes with a question is a question, not a blocker")
        expect(item(session(a, endedAgo: 8 * 86_400, summary: completed(), answer: ["afterUuid": "a-1", "ask": "要吗？"])) == nil,
               "an optional question lapses after a week")
        expect(item(session(a, endedAgo: 30 * 86_400, summary: blocked()))?.kind == .blocked, "stalled work never lapses")

        expect(item(session(a, endedAgo: 600, focusedAgo: 900, summary: completed())) == nil,
               "a turn that finished minutes after the conversation was opened was watched")
        found = item(session(a, endedAgo: 600, focusedAgo: 7200, summary: completed(detail: "写好了日志")))
        expect(found?.kind == .finished && found?.ask == "写好了日志" && found?.needsReply == false,
               "a turn that finished long after the last look is waiting to be read")
        expect(item(session(a, endedAgo: 600, focusedAgo: 60, summary: completed())) == nil, "opened since it finished: read")
        expect(item(session(a, endedAgo: 600, focusedAgo: nil, summary: completed()))?.kind == .finished,
               "a scheduled run nobody ever opened is unread")
        expect(item(session(a, endedAgo: 4 * 86_400, focusedAgo: nil, summary: completed())) == nil, "unread results lapse after three days")
        expect(item(session(a, endedAgo: 600, focusedAgo: nil,
                            summary: ["status_category": "review_ready", "summarizes_uuid": "a-1"]))?.kind == .finished,
               "work ready for review is a finished turn")

        // Stale or missing bookkeeping never produces an item.
        expect(item(session(a, last: "a-2", summary: blocked("a-1"), answer: ["afterUuid": "a-1", "ask": "旧问题？", "blocked": true])) == nil,
               "a summary and a question about an earlier turn are ignored")
        expect(item(session(a, last: nil, summary: blocked())) == nil, "no recorded answer, nothing to wait for")
        expect(item(session(a, summary: nil)) == nil, "a turn with no summary is not guessed at")
        expect(item(session(a, archived: true, summary: blocked())) == nil, "archived conversations are done")
        expect(item(session(a, summary: ["status_category": "something_new", "summarizes_uuid": "a-1"])) == nil,
               "an unknown category is not listed")
        expect(record(["sessionId": "../../etc/passwd", "title": "x"]) == nil && record(["title": "x"]) == nil
               && ClaudeDesktopSessionRecord.parse(Data("{broken".utf8)) == nil, "only the app's own session ids are accepted")
        let long = record(session(a, title: String(repeating: "长", count: 500), summary: blocked(need: String(repeating: "问", count: 900) )))!
        expect(long.title.count == ReplyItem.maximumTitle && long.summaryNeed?.count == ReplyItem.maximumAsk, "text is bounded")
        expect(record(session(a, title: "两行\n  标题"))?.title == "两行 标题", "titles are flattened to one line")
        expect(item(session(a, endedAgo: -3600, summary: blocked()))?.since == now, "a clock ahead of ours does not wait in the future")

        // What is happening this second wins over how the last turn ended.
        let busy = ClaudeDesktopLiveState(run: .busy, updatedAt: now.addingTimeInterval(-5))
        let dialog = ClaudeDesktopLiveState(run: .waiting, updatedAt: now.addingTimeInterval(-40))
        let idle = ClaudeDesktopLiveState(run: .idle, updatedAt: now.addingTimeInterval(-600))
        expect(item(session(a, summary: blocked()), live: busy) == nil, "a conversation that is working again is not waiting")
        found = item(session(a, title: "要授权", summary: completed()), live: dialog)
        expect(found?.kind == .approval && found?.since == now.addingTimeInterval(-40) && found?.ask == nil,
               "an open dialog is waiting since it opened")
        expect(item(session(a, last: nil), live: dialog)?.kind == .approval, "even in a conversation's very first turn")
        expect(item(session(a, summary: blocked()), live: idle)?.kind == .blocked, "an idle process leaves the file's verdict alone")
        expect(item(session(a, archived: true), live: dialog) == nil, "but never for an archived conversation")

        // Order: open dialogs, stalled work, optional questions, unread results; newest first in each.
        func make(_ suffix: String, _ kind: ReplyItem.Kind, _ ago: TimeInterval) -> ReplyItem {
            ReplyItem(id: "local_\(suffix)", title: suffix, kind: kind, since: now.addingTimeInterval(-ago), turn: "t")
        }
        let ranked = ReplyItem.ranked([make("f", .finished, 10), make("q", .question, 20), make("b-old", .blocked, 9000),
                                       make("b-new", .blocked, 30), make("d", .approval, 99_999), make("b-tie", .blocked, 30)])
        expect(ranked.map(\.id) == ["local_d", "local_b-new", "local_b-tie", "local_b-old", "local_q", "local_f"],
               "ranked by kind, then most recent, then id")
        expect(make("x", .blocked, 30).waited(at: now) == "刚刚" && make("x", .blocked, 150).waited(at: now) == "2 分钟前"
               && make("x", .blocked, 7300).waited(at: now) == "2 小时前" && make("x", .blocked, 200_000).waited(at: now) == "2 天前",
               "waiting time reads in the largest whole unit")
        expect(make("abc-1", .blocked, 1).link?.absoluteString == "claude://code/continue?session=local_abc-1",
               "an item opens its conversation in the desktop app")
        expect(ReplyItem(id: "local_a b", title: "t", kind: .blocked, since: now, turn: "t").link == nil
               && ReplyItem(id: "evil", title: "t", kind: .blocked, since: now, turn: "t").link == nil,
               "nothing else is ever turned into a link")
        expect(ReplyItem.isValid(ranked) && !ReplyItem.isValid([make("a", .blocked, 1), make("a", .blocked, 2)])
               && !ReplyItem.isValid([ReplyItem(id: "local_a", title: "", kind: .blocked, since: now, turn: "t")])
               && !ReplyItem.isValid((0..<65).map { make("n\($0)", .blocked, 1) }), "snapshot validation bounds the list")

        let groups = ReplyItem.grouped([make("a", .approval, 9 * 86_400), make("b", .blocked, 3 * 86_400 - 5), make("c", .blocked, 3 * 86_400 + 5),
                                        make("d", .question, 60), make("e", .finished, 5 * 86_400)], at: now)
        expect(groups.current.map(\.id) == ["local_a", "local_b", "local_d"] && groups.finished.map(\.id) == ["local_e"]
               && groups.earlier.map(\.id) == ["local_c"], "current means an open dialog or a stop within three days")

        // The wave.
        var greeter = ReplyGreeter()
        let old = make("old", .blocked, 9000), fresh = make("fresh", .blocked, 5), done = make("done", .finished, 5)
        expect(!greeter.shouldGreet([old], busy: false, at: now), "whatever was already waiting at launch is not news")
        expect(!greeter.shouldGreet([old], busy: false, at: now.addingTimeInterval(100)), "nothing new, no wave")
        expect(!greeter.shouldGreet([old, done], busy: false, at: now.addingTimeInterval(200)), "a turn that merely finished is not a reason to wave")
        expect(greeter.shouldGreet([old, done, fresh], busy: false, at: now.addingTimeInterval(300)), "a conversation that newly needs an answer is")
        expect(!greeter.shouldGreet([old, done, fresh], busy: false, at: now.addingTimeInterval(400)), "once per conversation")
        var nextQuestion = fresh; nextQuestion.turn = "t2"
        expect(!greeter.shouldGreet([old, nextQuestion], busy: false, at: now.addingTimeInterval(310)), "not twice within a minute")
        var third = fresh; third.turn = "t3"
        expect(!greeter.shouldGreet([old, third], busy: true, at: now.addingTimeInterval(500)), "never on top of another action")
        var fourth = fresh; fourth.turn = "t4"
        expect(greeter.shouldGreet([old, fourth], busy: false, at: now.addingTimeInterval(600)), "the same conversation asking again later waves again")
        expect(!greeter.shouldGreet([fourth], busy: false, at: now.addingTimeInterval(700)), "an item leaving the list is not news")
        greeter.reset()
        expect(!greeter.shouldGreet([old, make("x", .approval, 1)], busy: false, at: now.addingTimeInterval(800)), "after a reset the list is taken as known again")

        // Where recent conversations work.
        let foldersRoot = FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: foldersRoot) }
        let foldersOrg = foldersRoot.appendingPathComponent("a/o")
        try FileManager.default.createDirectory(at: foldersOrg, withIntermediateDirectories: true)
        for (index, entry) in [("/w/main", 60.0, false), ("/w/main", 3600, false), ("/w/side", 86_400, false), ("/w/old", 40 * 86_400.0, false),
                               ("/w/archived", 60, true), ("relative", 60, false)].enumerated() {
            var row = session("local_f\(index)", endedAgo: entry.1, archived: entry.2)
            row["cwd"] = entry.0
            try JSONSerialization.data(withJSONObject: row).write(to: foldersOrg.appendingPathComponent("local_f\(index).json"))
        }
        expect(ClaudeReplyScanner(root: foldersRoot) { [:] }.workingFolders(at: now) == ["/w/main", "/w/side"],
               "project folders come from recent, unarchived conversations, busiest first")

        // The folder scan.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("claude-code-sessions")
        var live: [String: ClaudeDesktopLiveState] = [:]
        let scanner = ClaudeReplyScanner(root: root) { live }
        expect(scanner.scan(at: now) == nil, "no desktop app folder: the list is unavailable, not empty")
        let org = root.appendingPathComponent("account/org")
        try FileManager.default.createDirectory(at: org, withIntermediateDirectories: true)
        expect(scanner.scan(at: now) == [], "an empty folder is an empty list")
        func put(_ row: [String: Any], _ name: String? = nil, in directory: URL? = nil) throws {
            let file = (directory ?? org).appendingPathComponent(name ?? "\(row["sessionId"] as! String).json")
            try JSONSerialization.data(withJSONObject: row).write(to: file, options: .atomic)
        }
        let b = "local_bbbbbbbb-0000-4000-8000-000000000002", c = "local_cccccccc-0000-4000-8000-000000000003"
        let d = "local_dddddddd-0000-4000-8000-000000000004"
        try put(session(a, title: "卡住的", endedAgo: 3600, summary: blocked()))
        try put(session(b, title: "问下一步", endedAgo: 60, summary: completed(), answer: ["afterUuid": "a-1", "ask": "继续吗？"]))
        try put(session(c, title: "做完没看", endedAgo: 30, focusedAgo: nil, summary: completed()))
        try put(session(d, title: "归档的", archived: true, summary: blocked()))
        try put(session("local_eeee", summary: blocked()), "notes.json")
        try Data("{broken".utf8).write(to: org.appendingPathComponent("local_broken.json"))
        try Data(count: 2 * 1024 * 1024).write(to: org.appendingPathComponent("local_huge.json"))
        let outside = folder.appendingPathComponent("outside.json")
        try JSONSerialization.data(withJSONObject: session("local_ffff", title: "外面的", summary: blocked())).write(to: outside)
        try FileManager.default.createSymbolicLink(at: org.appendingPathComponent("local_link.json"), withDestinationURL: outside)
        var listed = scanner.scan(at: now)!
        expect(listed.map(\.title) == ["卡住的", "问下一步", "做完没看"],
               "only the app's own readable session files are listed, in rank order; links, strays and archives are not")

        live[a] = busy
        expect(scanner.scan(at: now)!.map(\.id) == [b, c], "a conversation that went back to work leaves the list")
        live[a] = dialog
        expect(scanner.scan(at: now)!.first?.kind == .approval, "and returns on top when a dialog opens")
        live.removeAll()

        // Files are only read again when they change.
        try put(session(a, title: "改了标题", last: "a-9", endedAgo: 5, summary: blocked("a-9")))
        listed = scanner.scan(at: now)!
        expect(listed.first?.title == "改了标题" && listed.first?.turn == "a-9", "a rewritten file is picked up")
        try FileManager.default.removeItem(at: org.appendingPathComponent("\(b).json"))
        expect(scanner.scan(at: now)!.map(\.id) == [a, c], "a deleted conversation disappears")
        let other = root.appendingPathComponent("account/other-org")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try put(session(a, title: "旧副本", endedAgo: 9000, summary: blocked()), in: other)
        expect(scanner.scan(at: now)!.filter { $0.id == a }.map(\.title) == ["改了标题"],
               "the same conversation in two folders is listed once, by its latest state")

        // Ignoring lasts for one turn and lives in DewDesk's own folder.
        let store = folder.appendingPathComponent("state/reply-dismissed.json")
        var dismissals = ReplyDismissals(url: store)
        let first = scanner.scan(at: now)!.first!
        expect(!dismissals.hides(first) && dismissals.count == 0, "nothing is hidden to begin with")
        try dismissals.dismiss(first)
        expect(dismissals.hides(first) && ReplyDismissals(url: store).hides(first), "an ignored item stays hidden across restarts")
        var nextTurn = first; nextTurn.turn = "a-10"
        expect(!dismissals.hides(nextTurn), "the conversation's next turn is listed again")
        dismissals.prune(to: [])
        expect(dismissals.hides(first), "a conversation that is briefly out of the list stays ignored")
        dismissals.prune(to: [nextTurn])
        expect(dismissals.count == 0 && ReplyDismissals(url: store).count == 0, "entries for turns that moved on are dropped")
        try dismissals.dismiss(first)
        try dismissals.dismiss(ReplyItem(id: "bad id", title: "t", kind: .blocked, since: now, turn: "t"))
        expect(dismissals.count == 1, "only real session ids are stored")
        try dismissals.restoreAll()
        expect(!dismissals.hides(first) && ReplyDismissals(url: store).count == 0, "everything can be brought back")
        try Data("[1,2".utf8).write(to: store)
        expect(ReplyDismissals(url: store).count == 0, "a damaged file hides nothing")

        // Registry: run state by the desktop app's session id.
        let home = folder.appendingPathComponent("claude-home")
        let sessions = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        func register(pid: Int, host: String?, status: String, at stamp: Double, entrypoint: String = "claude-desktop") throws {
            var row: [String: Any] = ["pid": pid, "sessionId": "cli-\(pid)", "cwd": "/tmp", "status": status,
                                      "statusUpdatedAt": stamp, "entrypoint": entrypoint, "name": "n"]
            if let host { row["hostSessionId"] = host }
            try JSONSerialization.data(withJSONObject: row).write(to: sessions.appendingPathComponent("\(pid).json"))
        }
        try register(pid: 101, host: a, status: "idle", at: 5000)
        try register(pid: 102, host: a, status: "busy", at: 1000)
        try register(pid: 103, host: b, status: "waiting", at: 2000)
        try register(pid: 104, host: b, status: "idle", at: 9000)
        try register(pid: 105, host: nil, status: "busy", at: 1000)
        try register(pid: 106, host: c, status: "busy", at: 1000, entrypoint: "sdk-ts")
        try register(pid: 107, host: d, status: "busy", at: 1000)
        let registry = ClaudeSessionScanner(home: home) { pid, _ in pid != 107 }
        let states = registry.desktopStates()
        expect(states[a]?.run == .busy && states[b]?.run == .waiting && states[b]?.updatedAt == Date(timeIntervalSince1970: 2),
               "a conversation with several processes takes the most active one")
        expect(states.count == 2, "terminal sessions, SDK sessions and dead processes have no desktop state")
        expect(ClaudeSessionScanner(home: folder.appendingPathComponent("nowhere")).desktopStates().isEmpty,
               "no registry means nothing is known to be running")

        print("PASS: \(checks) Claude reply queue checks")
    }
}
