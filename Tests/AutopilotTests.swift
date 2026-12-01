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
            ["id": "c", "title": "修文档", "repo": "/code/docs", "status": "review"],
            ["id": "d", "title": "旧任务", "repo": "/code/docs", "status": "accepted"],
            ["title": "no id"],
        ]], "tasks.json", in: directory)
        board = store.read(now: now)
        expect(board.enabled && board.threshold == 70, "settings read back")
        expect(board.fiveHourUsed == 34 && board.sevenDayUsed == 18 && board.remaining == 66, "remaining follows the tighter window")
        expect(board.tasks.count == 4 && board.openTasks.count == 3, "malformed task dropped, accepted not open")
        expect(board.pendingConfirmations == 1 && board.awaitingReview == 1, "counts")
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
        controller.setThreshold(30)
        expect(controller.board.threshold == 30, "threshold applies at once")
        controller.setEnabled(false)
        expect(!controller.board.enabled && controller.board.menuTitle.hasPrefix("自主工作"), "switch applies at once")
        controller.setEnabled(true)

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
        let confirm = menu.items.first { $0.title.hasPrefix("发版脚本：git push") }!
        expect(titles(confirm.submenu!) == ["批准这一条", "拒绝"], "approve / deny")
        let deny = confirm.submenu!.items[1]
        _ = deny.target?.perform(deny.action, with: deny)
        settle { commands.count == 4 }
        expect(Array(commands[3].suffix(3)) == ["deny", "b", "c1"], "deny from the menu")
        expect(titles(menu).contains("加导出 · 正在做 · 2 轮") && !titles(menu).contains { $0.hasPrefix("旧任务") }, "open tasks listed")
        _ = toggle.target?.perform(toggle.action, with: toggle)
        expect(!controller.board.enabled, "menu switch turns it off")
        let boardItem = menu.items.first { $0.title == "打开任务板…" }!
        _ = boardItem.target?.perform(boardItem.action, with: boardItem)
        expect(opened == 1, "opens the board")

        // Panel.
        let panel = AutopilotPanelController()
        var actions: [String] = [], decisions: [String] = [], added: [String] = [], notes: [String] = []
        var toggled: Bool?, chosen: Int?
        panel.repositories = { ["/code/app", "/code/docs"] }
        panel.onAction = { actions.append("\($0):\($1.id)") }
        panel.onDecide = { decisions.append("\($0.id):\($1.id):\($2)") }
        panel.onAdd = { added = [$0, $1, $2] }
        panel.onNote = { notes.append("\($1.id):\($0)") }
        panel.askNote = { _, deliver in deliver("补上测试") }
        panel.onToggle = { toggled = $0 }
        panel.onThreshold = { chosen = $0 }
        panel.update(board: controller.board, message: nil)
        let content = panel.window!.contentView!
        content.layoutSubtreeIfNeeded()
        let box: NSButton = find("autopilot-enabled", in: content)!
        expect(box.state == .off, "panel switch mirrors the board")
        box.performClick(nil)
        expect(toggled == true, "panel switch reports the new state")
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
        panel.update(board: AutopilotBoard(), message: "出错了")
        expect((find("autopilot-empty", in: content) as NSTextField?) != nil
               && (find("autopilot-state", in: content) as NSTextField?)?.stringValue == "出错了", "empty board and message")
        print("Autopilot tests passed (\(checks) checks)")
    }
}
