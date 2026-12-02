import AppKit

@main
enum AutopilotTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }
    static func find<T: NSView>(_ identifier: String, in view: NSView, as type: T.Type = T.self) -> T? {
        if view.identifier?.rawValue == identifier, let match = view as? T { return match }
        for child in view.subviews { if let match: T = find(identifier, in: child) { return match } }
        return nil
    }
    static func settle(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } while !condition() && Date() < deadline
        if !condition() { fatalError("FAIL: timed out waiting") }
    }
    static func write(_ object: Any, _ name: String, in directory: URL) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        try! data.write(to: directory.appendingPathComponent(name))
    }
    static func titles(_ menu: NSMenu) -> [String] { menu.items.map(\.title) }

    static func main() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dewdesk-autopilot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let store = AutopilotStore(directory: directory)

        // Nothing on disk: off, default threshold, no usage claimed.
        var board = store.read(now: now)
        expect(!board.enabled && board.threshold == 50 && board.remaining == nil && board.tasks.isEmpty, "defaults")
        expect(board.menuTitle == "自主工作" && board.statusLine.contains("已关闭"), "off title")
        expect(board.usageLine.contains("还没有读数"), "no invented usage")

        // The two settings the app owns round-trip and keep the runner's other keys.
        write(["max_rounds": 4], "config.json", in: directory)
        try store.setEnabled(true)
        try store.setThreshold(70)
        try store.setThreshold(55)   // not a choice: ignored
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("config.json"))) as! [String: Any]
        expect(config["enabled"] as? Bool == true && config["min_remaining_percent"] as? Int == 70 && config["max_rounds"] as? Int == 4,
               "config keeps other keys")

        let t = now.timeIntervalSince1970
        write(["observed_at": t - 60, "status": "allowed",
               "five_hour": ["utilization": 0.34, "resets_at": t + 3600],
               "seven_day": ["utilization": 0.18, "resets_at": t + 86400]], "usage.json", in: directory)
        write(["heartbeat": t - 5, "state": "running", "message": "正在推进：加导出"], "status.json", in: directory)
        write(["tasks": [
            ["id": "a", "title": "加导出", "repo": "/code/app", "status": "running", "rounds": 2, "cost_usd": 1.5,
             "last_summary": "写了导出器", "report": "/tmp/a.md", "worktree": "/tmp/wt/a", "branch": "dewdesk-auto/a"],
            ["id": "b", "title": "发版脚本", "repo": "/code/app", "status": "needs_confirmation", "confirmations": [
                ["id": "c1", "command": "git push origin HEAD", "reason": "推送", "state": "pending"],
                ["id": "c0", "command": "ssh x", "reason": "", "state": "denied"]]],
            ["id": "c", "title": "修文档", "repo": "/code/docs", "status": "review", "project": "group-7", "parent_session": "local_abc"],
            ["id": "d", "title": "旧任务", "repo": "/code/docs", "status": "accepted"],
            ["title": "no id"],
        ]], "tasks.json", in: directory)
        board = store.read(now: now)
        expect(board.enabled && board.threshold == 70, "settings read back")
        expect(board.fiveHourUsed == 34 && board.sevenDayUsed == 18 && board.remaining == 66, "remaining follows the tighter window")
        expect(board.tasks.count == 4 && board.openTasks.count == 3, "malformed task dropped, accepted not open")
        expect(board.pendingConfirmations == 1 && board.awaitingReview == 1, "counts")
        expect(board.tasks[2].project == "group-7" && board.tasks[2].parentSession == "local_abc", "project links are read")
        expect(board.tasks[0].project == nil && board.tasks[0].parentSession == nil, "and are optional")
        expect(board.menuTitle == "自主工作（1 个待确认）", "title points at what needs the person")
        expect(board.runnerAlive && board.statusLine == "正在推进：加导出", "runner message shown")
        expect(board.usageLine == "剩余用量 66%（5 小时已用 34% · 7 天已用 18%）", "usage line: \(board.usageLine)")
        // Stale readings and a reset window.
        expect(store.read(now: now.addingTimeInterval(3600)).remaining == nil, "an old reading is not trusted")
        write(["observed_at": t - 60, "five_hour": ["utilization": 0.9, "resets_at": t - 1],
               "seven_day": ["utilization": 0.2, "resets_at": t + 86400]], "usage.json", in: directory)
        expect(store.read(now: now).remaining == 80, "a window that already reset no longer counts")
        write(["observed_at": t - 60, "status": "rejected", "five_hour": ["utilization": 0.5, "resets_at": t + 9]], "usage.json", in: directory)
        expect(store.read(now: now).remaining == 0, "a rejected status means nothing is left")
        write(["observed_at": Date().timeIntervalSince1970, "status": "allowed",
               "five_hour": ["utilization": 0.34, "resets_at": Date().timeIntervalSince1970 + 3600]], "usage.json", in: directory)
        write(["heartbeat": Date().timeIntervalSince1970, "state": "running", "message": "正在推进：加导出"], "status.json", in: directory)

        // The controller sends board changes through the script and never starts a runner here.
        var commands: [[String]] = []
        let script = directory.appendingPathComponent("source.py")
        try "print('x')".write(to: script, atomically: true, encoding: .utf8)
        let controller = AutopilotController(directory: directory, bundledScript: script, startsRunner: false) { _, arguments, _, _ in
            commands.append(arguments)
            return CommandResult(status: arguments.contains("remove") ? 1 : 0, output: "", errorOutput: "pause the task first")
        }
        var changes = 0
        controller.onChange = { changes += 1 }
        controller.refresh()
        expect(changes == 1 && controller.board.tasks.count == 4, "first refresh publishes the board")
        controller.refresh()
        expect(changes == 1, "an unchanged board is not republished")
        controller.addTask(title: "  新任务 ", repository: "/code/app", detail: "细节")
        settle { commands.count == 1 }
        expect(FileManager.default.contentsEqual(atPath: script.path, andPath: controller.scriptURL.path), "script installed next to the board")
        expect(Array(commands[0].dropFirst(3)) == ["add", "--title", "新任务", "--repo", "/code/app", "--detail", "细节"]
               && commands[0][1] == "--state-dir" && commands[0][2] == directory.path, "add command: \(commands[0])")
        controller.addTask(title: " ", repository: "/code/app", detail: "")
        expect(commands.count == 1 && controller.message != nil, "an empty title never reaches the script")
        let waiting = controller.board.tasks[1]
        controller.decide(waiting.pending[0], of: waiting, approve: true)
        settle { commands.count == 2 }
        expect(Array(commands[1].suffix(3)) == ["approve", "b", "c1"], "approve command")
        controller.act("remove", on: controller.board.tasks[0])
        settle { commands.count == 3 && controller.message != nil }
        expect(controller.message?.contains("pause the task first") == true, "the script's refusal is shown")
        controller.addTask(title: "子任务", repository: "/code/app", detail: "", project: "group-7", parentSession: "local_abc",
                           sourceNote: "lark-1")
        settle { commands.count == 4 }
        expect(Array(commands[3].suffix(6)) == ["--project", "group-7", "--parent-session", "local_abc", "--source-note", "lark-1"],
               "a task can be filed under a project and name the to-do it stands for")
        controller.link(controller.board.tasks[0], project: "group-9", parentSession: nil)
        settle { commands.count == 5 }
        expect(Array(commands[4].dropFirst(3)) == ["update", "a", "link", "--project", "group-9", "--parent-session", ""], "link command: \(commands[4])")
        controller.setThreshold(30)
        expect(controller.board.threshold == 30, "threshold applies at once")
        controller.setEnabled(false)
        expect(!controller.board.enabled && controller.board.menuTitle.hasPrefix("自主工作"), "switch applies at once")
        controller.setEnabled(true)

        // 待办 → 看板: what is offered, and for which repository.
        let todos = [
            AutopilotIntake.Todo(id: "n1", text: "修默认模型选择\nhttps://example.com/x", priority: 2, project: "cg-a",
                                 folder: "/code/app", parentSession: "local_1"),
            AutopilotIntake.Todo(id: "auto-0101-abc", text: "自主工作 · 待你确认", project: "cg-a", folder: "/code/app"),
            AutopilotIntake.Todo(id: "n2", text: "  \n", project: "cg-a", folder: "/code/app"),
            AutopilotIntake.Todo(id: "n3", text: "回消息", project: "cg-b", folder: "/notes"),
            AutopilotIntake.Todo(id: "n4", text: "已经拿过", project: "cg-a", folder: "/code/app"),
            AutopilotIntake.Todo(id: "n5", text: "在子目录", priority: 9, project: "cg-c", folder: "/code/app/Sources/"),
            AutopilotIntake.Todo(id: "n6", text: "放着好几个仓库的目录", project: "cg-d", folder: "/work"),
            AutopilotIntake.Todo(id: "n7", text: "只放着一个仓库的目录", project: "cg-e", folder: "/solo"),
            AutopilotIntake.Todo(id: "n8", text: "自己就是仓库", project: "cg-f", folder: "/plain"),
            AutopilotIntake.Todo(id: "n9", text: "没有目录", project: "cg-g", folder: nil),
            AutopilotIntake.Todo(id: "n10", text: "已经在一个会话里做", project: "cg-a", folder: "/code/app", session: "local_9"),
        ]
        let checkouts = ["/code/app", "/work/a", "/work/b", "/solo/only"]
        let isPlain: (String) -> Bool = { $0 == "/plain" }
        let offers = AutopilotIntake.offers(todos: todos, taken: ["n4"], checkouts: checkouts, isRepository: isPlain)
        expect(offers.map(\.note) == ["n1", "n3", "n5", "n6", "n7", "n8"],
               "offered in order, without notices, blanks, started or taken ones, or projects without a folder: \(offers.map(\.note))")
        expect(offers[0] == .init(note: "n1", title: "修默认模型选择", detail: "https://example.com/x", folder: "/code/app", repo: "/code/app",
                                  priority: 2, project: "cg-a", parentSession: "local_1"), "first line is the title, the rest the detail")
        expect(offers[2].repo == "/code/app/Sources" && offers[2].folder == "/code/app/Sources" && offers[2].priority == 2
               && offers[4].repo == "/solo/only" && offers[5].repo == "/plain", "the repository behind a project folder, when that is certain")
        expect(offers[1].repo == nil && offers[1].folder == "/notes" && offers[3].repo == nil && offers[3].folder == "/work",
               "a folder of several repositories, or of none the app knows, is left for the runner to work out")
        expect(offers[0].json["parent_session"] as? String == "local_1" && offers[1].json["parent_session"] == nil
               && offers[0].json["note"] as? String == "n1" && offers[0].json["repo"] as? String == "/code/app"
               && offers[3].json["repo"] == nil && offers[3].json["folder"] as? String == "/work", "what the runner is sent")

        // The controller offers them only when both switches are on, there is room, and something is new.
        let intakeDirectory = directory.appendingPathComponent("intake")
        try FileManager.default.createDirectory(at: intakeDirectory, withIntermediateDirectories: true)
        var offered: [[String]] = []
        var reply = #"{"result":"intake","added":[{"note":"n1","id":"t1"}],"refused":[{"note":"n8","reason":"no git repository in /plain"}]}"#
        let taker = AutopilotController(directory: intakeDirectory, bundledScript: script, startsRunner: false) { _, arguments, input, _ in
            guard arguments.last == "intake" else { return CommandResult(status: 0, output: "") }
            let list = (try? JSONSerialization.jsonObject(with: input ?? Data())) as? [[String: Any]] ?? []
            offered.append(list.compactMap { $0["note"] as? String })
            return CommandResult(status: reply.isEmpty ? 1 : 0, output: reply, errorOutput: reply.isEmpty ? "boom" : "")
        }
        var published = 0
        taker.onChange = { published += 1 }
        let pause = { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
        let start = Date()
        taker.intake(todos, checkouts: checkouts, now: start, isRepository: isPlain)
        pause()
        expect(offered.isEmpty, "switched off: nothing is offered")
        taker.setEnabled(true)
        taker.setAutoIntake(false)
        expect(!taker.board.autoIntake, "intake switch saved")
        taker.intake(todos, checkouts: checkouts, now: start, isRepository: isPlain)
        pause()
        expect(offered.isEmpty, "intake switched off: nothing is offered")
        taker.setAutoIntake(true)
        var seen = published
        taker.intake(todos, checkouts: checkouts, now: start, isRepository: isPlain)
        taker.intake(todos, checkouts: checkouts, now: start, isRepository: isPlain)
        settle { published > seen }
        expect(offered == [["n1", "n3", "n4", "n5", "n6", "n7", "n8"]], "one offer at a time: \(offered)")
        // The runner took n1 and remembers a to-do it gave back earlier.
        write(["tasks": [["id": "t1", "title": "修默认模型选择", "repo": "/code/app", "status": "queued", "source_note": "n1"],
                         ["id": "t9", "title": "还没选仓库", "repo": NSNull(), "workspace": "/work", "status": "paused"]]],
              "tasks.json", in: intakeDirectory)
        write(["notes": ["n1": ["task": "t1", "title": "修默认模型选择", "state": "taken", "at": "2026-12-01T10:00:00"],
                         "n0": ["task": "t0", "title": "回复 Cecilia", "state": "declined", "reason": "要在飞书里回复对方",
                                "at": "2026-12-01T09:00:00", "report": "/tmp/t0.md"]]], "intake.json", in: intakeDirectory)
        taker.refresh()
        expect(taker.board.heldNotes == ["n1"] && taker.board.takenNotes == ["n1", "n0"] && taker.board.intakeInHand == 1
               && taker.board.releasedNotes == ["n0"] && taker.board.tasks[0].sourceNote == "n1", "held, taken and released to-dos")
        expect(taker.board.tasks[1].repo.isEmpty && taker.board.tasks[1].workspace == "/work"
               && taker.board.tasks[1].repoName == "work（待选仓库）" && taker.board.tasks[0].repoName == "app",
               "a task whose repository is still to be chosen says so")
        // The mark follows the board: on while an open task stands for the to-do, off once it is over.
        let marks = AutopilotIntake.markers(notes: [("n1", nil), ("n0", "autopilot"), ("n5", nil), ("old", "autopilot"),
                                                    ("n10", "local_9")], board: taker.board)
        expect(marks.mark == ["n1"] && marks.clear == ["n0"], "marks: \(marks)")
        let settled = AutopilotIntake.markers(notes: [("n1", "autopilot"), ("n0", nil)], board: taker.board)
        expect(settled.mark.isEmpty && settled.clear.isEmpty, "nothing to change once the marks match the board")
        expect(taker.board.returned == [.init(note: "n0", title: "回复 Cecilia", reason: "要在飞书里回复对方", report: "/tmp/t0.md")],
               "to-dos given back are listed with the reason")
        reply = #"{"result":"intake","added":[],"refused":[]}"#
        seen = published
        taker.intake(todos, checkouts: checkouts, now: start.addingTimeInterval(1), isRepository: isPlain)
        settle { published > seen }
        expect(offered.last == ["n3", "n4", "n5", "n6", "n7"], "taken and refused to-dos are not offered again: \(offered)")
        taker.intake(todos, checkouts: checkouts, now: start.addingTimeInterval(30), isRepository: isPlain)
        pause()
        expect(offered.count == 2, "an offer that took nothing is not repeated at once")
        reply = ""
        seen = published
        taker.intake(todos, checkouts: checkouts, now: start.addingTimeInterval(62), isRepository: isPlain)
        settle { published > seen }
        expect(offered.count == 3 && taker.message?.contains("boom") == true, "a failing script is reported")
        taker.intake(todos, checkouts: checkouts, now: start.addingTimeInterval(200), isRepository: isPlain)
        pause()
        expect(offered.count == 3, "and not retried every few seconds")
        write(["tasks": [["id": "t1", "title": "一", "repo": "/code/app", "status": "queued", "source_note": "n1"],
                         ["id": "t2", "title": "二", "repo": "/code/app", "status": "running", "source_note": "n5"],
                         ["id": "t3", "title": "三", "repo": "/code/app", "status": "accepted", "source_note": "n7"],
                         ["id": "t4", "title": "手写的", "repo": "/code/app", "status": "queued", "confirmations": [
                            ["id": "q1", "command": "", "reason": "要不要开启严格校验？", "state": "pending"]]]]],
              "tasks.json", in: intakeDirectory)
        taker.refresh()
        expect(taker.board.intakeInHand == 2 && taker.board.heldNotes == ["n1", "n5"],
               "an accepted task no longer holds its to-do; typed-in tasks hold none")
        taker.intake(todos, checkouts: checkouts, now: start.addingTimeInterval(3600), isRepository: isPlain)
        pause()
        expect(offered.count == 3, "no room: nothing is offered")

        // Menu: switch, threshold choices, the pending decision, tasks.
        let menus = AutopilotMenus(controller: controller)
        var opened = 0
        menus.onShowBoard = { opened += 1 }
        let root = menus.makeItem()
        let menu = root.submenu!
        expect(root.title == "自主工作（1 个待确认）", "menu root title")
        let toggle = menu.items.first { $0.title == "开启自主工作" }!
        expect(toggle.state == .on, "switch shows on")
        let threshold = menu.items.first { $0.title.hasPrefix("剩余用量高于") }!
        expect(threshold.title == "剩余用量高于 30% 才开工", "threshold title")
        expect(titles(threshold.submenu!) == AutopilotBoard.thresholds.map { "\($0)%" }, "threshold choices")
        expect(threshold.submenu!.items.first { $0.state == .on }?.title == "30%", "current threshold is checked")
        let eighty = threshold.submenu!.items.first { $0.title == "80%" }!
        _ = eighty.target?.perform(eighty.action, with: eighty)
        expect(controller.board.threshold == 80, "choosing a threshold saves it")
        let intakeItem = menu.items.first { $0.title == "自动接手待办" }!
        expect(intakeItem.state == .on, "intake is on unless switched off")
        _ = intakeItem.target?.perform(intakeItem.action, with: intakeItem)
        expect(!controller.board.autoIntake, "menu switch turns intake off")
        controller.setAutoIntake(true)
        let takerMenu = AutopilotMenus(controller: taker).makeItem().submenu!
        expect(titles(takerMenu).contains("已退回 1 条待办（不适合在副本里做）：") && titles(takerMenu).contains("回复 Cecilia"),
               "to-dos given back are listed in the menu")
        let question = takerMenu.items.first { $0.title == "手写的：要不要开启严格校验？" }!
        expect(titles(question.submenu!) == ["同意它的建议", "不同意"], "a question is agreed with or not, not approved like a command")
        let confirm = menu.items.first { $0.title.hasPrefix("发版脚本：git push") }!
        expect(titles(confirm.submenu!) == ["批准这一条", "拒绝"], "approve / deny")
        let deny = confirm.submenu!.items[1]
        _ = deny.target?.perform(deny.action, with: deny)
        settle { commands.count == 6 }
        expect(Array(commands[5].suffix(3)) == ["deny", "b", "c1"], "deny from the menu")
        expect(titles(menu).contains("加导出 · 正在做 · 2 轮") && !titles(menu).contains { $0.hasPrefix("旧任务") }, "open tasks listed")
        _ = toggle.target?.perform(toggle.action, with: toggle)
        expect(!controller.board.enabled, "menu switch turns it off")
        let boardItem = menu.items.first { $0.title == "打开任务板…" }!
        _ = boardItem.target?.perform(boardItem.action, with: boardItem)
        expect(opened == 1, "opens the board")

        // Panel.
        let panel = AutopilotPanelController()
        var actions: [String] = [], decisions: [String] = [], added: [String] = [], notes: [String] = []
        var toggled: Bool?, chosen: Int?, intakeChosen: Bool?
        panel.repositories = { ["/code/app", "/code/docs"] }
        panel.onAction = { actions.append("\($0):\($1.id)") }
        panel.onDecide = { decisions.append("\($0.id):\($1.id):\($2)") }
        panel.onAdd = { added = [$0, $1, $2] }
        panel.onNote = { notes.append("\($1.id):\($0)") }
        panel.askNote = { _, deliver in deliver("补上测试") }
        panel.onToggle = { toggled = $0 }
        panel.onThreshold = { chosen = $0 }
        panel.onAutoIntake = { intakeChosen = $0 }
        panel.update(board: controller.board, message: nil)
        let content = panel.window!.contentView!
        content.layoutSubtreeIfNeeded()
        let box: NSButton = find("autopilot-enabled", in: content)!
        expect(box.state == .off, "panel switch mirrors the board")
        box.performClick(nil)
        expect(toggled == true, "panel switch reports the new state")
        let intakeBox: NSButton = find("autopilot-intake", in: content)!
        expect(intakeBox.state == .on, "panel intake switch mirrors the board")
        intakeBox.performClick(nil)
        expect(intakeChosen == false, "panel intake switch reports the new state")
        let popup: NSPopUpButton = find("autopilot-threshold", in: content)!
        expect(popup.selectedTag() == 80 && popup.numberOfItems == AutopilotBoard.thresholds.count, "panel threshold")
        popup.selectItem(withTag: 40)
        _ = popup.target?.perform(popup.action, with: popup)
        expect(chosen == 40, "panel threshold reports the choice")
        expect((find("autopilot-status:a", in: content) as NSTextField?)?.stringValue == "正在做 · app · 2 轮 · 约 $1.50", "task facts")
        expect((find("autopilot-remove:a", in: content) as NSButton?) == nil, "a running task cannot be removed")
        (find("autopilot-pause:a", in: content) as NSButton?)!.performClick(nil)
        (find("autopilot-approve:c1", in: content) as NSButton?)!.performClick(nil)
        (find("autopilot-accept:c", in: content) as NSButton?)!.performClick(nil)
        (find("autopilot-resume:c", in: content) as NSButton?)!.performClick(nil)
        (find("autopilot-note:a", in: content) as NSButton?)!.performClick(nil)
        expect(actions == ["pause:a", "accept:c", "resume:c"] && decisions == ["c1:b:true"] && notes == ["a:补上测试"], "row buttons: \(actions) \(decisions) \(notes)")
        expect((find("autopilot-confirm:c0", in: content) as NSTextField?) == nil, "decided confirmations are not asked again")
        let repository: NSComboBox = find("autopilot-new-repository", in: content)!
        expect(repository.stringValue == "/code/app" && repository.numberOfItems == 2, "known projects offered")
        (find("autopilot-add", in: content) as NSButton?)!.performClick(nil)
        expect(added.isEmpty, "no title, no task")
        (find("autopilot-new-title", in: content) as NSTextField?)!.stringValue = "清理告警"
        (find("autopilot-new-detail", in: content) as NSTextField?)!.stringValue = "只动 lint"
        (find("autopilot-add", in: content) as NSButton?)!.performClick(nil)
        expect(added == ["清理告警", "/code/app", "只动 lint"], "new task: \(added)")
        panel.update(board: taker.board, message: nil)
        expect((find("autopilot-status:t1", in: content) as NSTextField?)?.stringValue == "排队中 · app · 来自待办", "a task taken from a to-do says so")
        expect((find("autopilot-confirm:q1", in: content) as NSTextField?)?.stringValue == "需要你答复：要不要开启严格校验？"
               && (find("autopilot-approve:q1", in: content) as NSButton?)?.title == "同意"
               && (find("autopilot-deny:q1", in: content) as NSButton?)?.title == "不同意", "a question asks for an answer")
        expect((find("autopilot-returned-title:n0", in: content) as NSTextField?)?.stringValue == "回复 Cecilia"
               && (find("autopilot-returned-reason:n0", in: content) as NSTextField?)?.stringValue == "要在飞书里回复对方"
               && (find("autopilot-returned-report:n0", in: content) as NSButton?) != nil, "to-dos given back are shown with the reason")
        panel.update(board: AutopilotBoard(), message: "出错了")
        expect((find("autopilot-empty", in: content) as NSTextField?) != nil
               && (find("autopilot-state", in: content) as NSTextField?)?.stringValue == "出错了", "empty board and message")
        print("Autopilot tests passed (\(checks) checks)")
    }
}
