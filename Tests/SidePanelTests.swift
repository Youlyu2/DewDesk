import AppKit

@main
enum SidePanelTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }

    static func main() throws {
        _ = NSApplication.shared
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 290, height: 680)
        func frame(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(origin: CGPoint(x: x, y: y), size: size) }

        // Which edge a dropped panel docks to.
        expect(EdgeDock.edge(for: frame(5, 100), in: screen) == .left && EdgeDock.edge(for: frame(-40, 100), in: screen) == .left,
               "near or past the left edge docks left")
        expect(EdgeDock.edge(for: frame(1440 - 290 - 8, 100), in: screen) == .right, "near the right edge docks right")
        expect(EdgeDock.edge(for: frame(500, 900 - 680 - 3), in: screen) == .top, "near the top docks top")
        expect(EdgeDock.edge(for: frame(500, 100), in: screen) == nil && EdgeDock.edge(for: frame(500, 0), in: screen) == nil,
               "the middle and the bottom (where the Dock is) never dock")

        // Shown and hidden frames.
        let left = EdgeDock(edge: .left, screen: screen), right = EdgeDock(edge: .right, screen: screen), top = EdgeDock(edge: .top, screen: screen)
        expect(left.shown(frame(5, 100)) == frame(0, 100) && right.shown(frame(1140, 100)) == frame(1150, 100)
               && top.shown(frame(500, 215)) == frame(500, 220), "shown flush against its edge")
        expect(left.hidden(frame(0, 100)).maxX == EdgeDock.strip && right.hidden(frame(1150, 100)).minX == 1440 - EdgeDock.strip
               && top.hidden(frame(500, 220)).minY == 900 - EdgeDock.strip, "hidden leaves only a strip on screen")
        expect(left.shown(frame(0, 600)).maxY == 900 && left.shown(CGRect(x: 0, y: 0, width: 290, height: 2000)).height == 900,
               "never taller than, or hanging off, the screen")
        expect(left.trigger(for: frame(0, 100)).contains(CGPoint(x: 1, y: 300)) && !left.trigger(for: frame(0, 100)).contains(CGPoint(x: 30, y: 300))
               && right.trigger(for: frame(1150, 100)).contains(CGPoint(x: 1439, y: 300))
               && top.trigger(for: frame(500, 220)).contains(CGPoint(x: 600, y: 899)), "the strip is where the mouse brings it back")

        // Sliding away and back.
        var behaviour = EdgeDockBehaviour()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let shown = frame(0, 100)
        func step(_ mouse: CGPoint, _ seconds: TimeInterval, dock: EdgeDock? = left, dragging: Bool = false, pinned: Bool = false) -> EdgeDockBehaviour.State? {
            behaviour.step(mouse: mouse, frame: shown, dock: dock, dragging: dragging, pinned: pinned, at: start.addingTimeInterval(seconds))
        }
        expect(step(CGPoint(x: 100, y: 300), 0) == .shown, "docking starts shown")
        expect(step(CGPoint(x: 700, y: 300), 0.1) == nil && step(CGPoint(x: 700, y: 300), 0.5) == nil, "leaving does not hide at once")
        expect(step(CGPoint(x: 100, y: 300), 0.6) == nil && step(CGPoint(x: 700, y: 300), 0.7) == nil && step(CGPoint(x: 700, y: 300), 1.2) == nil,
               "coming back resets the delay")
        expect(step(CGPoint(x: 700, y: 300), 1.4) == .hidden, "it slides away once the mouse has been gone a moment")
        expect(step(CGPoint(x: 700, y: 300), 2) == nil && step(CGPoint(x: 1, y: 300), 2.1) == .shown, "touching the strip brings it back")
        expect(step(CGPoint(x: 700, y: 300), 3, dragging: true) == nil && step(CGPoint(x: 700, y: 300), 5, dragging: true) == nil
               && step(CGPoint(x: 700, y: 300), 7, pinned: true) == nil, "it stays while being dragged or typed in")
        _ = step(CGPoint(x: 700, y: 300), 7.5)
        expect(behaviour.state == .shown, "still shown after being pinned")
        _ = step(CGPoint(x: 700, y: 300), 7.6); _ = step(CGPoint(x: 700, y: 300), 8.3)
        expect(behaviour.state == .hidden, "hidden again")
        behaviour.reset()
        expect(step(CGPoint(x: 700, y: 300), 8.4) == .shown, "a window moved while hidden starts over as shown, so it can hide again")
        expect(step(CGPoint(x: 700, y: 300), 8, dock: nil) == .free && step(CGPoint(x: 700, y: 300), 20, dock: nil) == nil,
               "moved off the edge, it is an ordinary window")

        // What it lists.
        func entry(_ id: String, _ status: ProjectEntry.Status, detail: String? = nil, depth: Int = 0, ago: TimeInterval = 60) -> ProjectEntry {
            ProjectEntry(id: id, title: "T-\(id)", detail: detail, status: status, since: start.addingTimeInterval(-ago),
                         link: URL(string: "claude://code/continue?session=\(id)"), depth: depth)
        }
        let projects = [
            Project(id: "cg-a", name: "新模型上线", coordinator: entry("local_c", .idle),
                    entries: [entry("local_w", .waiting(.blocked), detail: "要提交吗？", ago: 30), entry("local_r", .running),
                              entry("n1", .todo), entry("local_f", .idle, depth: 1)]),
            Project(id: "cg-b", name: "生活", coordinator: nil, entries: [entry("local_q", .idle)]),
            Project(id: "cg-c", name: "空的", coordinator: nil, entries: []),
            Project(id: "", name: "未归类", coordinator: nil, entries: [entry("local_x", .waiting(.question), ago: 10)])
        ]
        var withOld = projects
        withOld[1].entries.append(entry("local_old", .waiting(.blocked), ago: 5 * 86_400))
        let content = SidePanelContent.build(projects: withOld, now: start)
        expect(!content.groups[0].rows.contains { $0.id == "local_old" } && content.groups.first { $0.title == "生活" }?.rows.contains { $0.id == "local_old" } == true,
               "a question left for days stays in its project, not in 等你回复")
        expect(content.groups.map(\.title) == ["等你回复", "新模型上线", "生活", "空的", "未归类"] && content.waitingCount == 2,
               "等你回复 first, then every project (an empty one too, so a task can be added to it)")
        expect(content.groups[0].rows.map(\.id) == ["local_x", "local_w"] && content.groups[0].rows[1].subtitle == "新模型上线 · 要提交吗？",
               "waiting conversations from every project, newest first, with where they belong")
        expect(content.groups[1].count == "3/5" && content.groups[1].attention && content.groups[1].rows.first?.status == "统筹 · 空闲",
               "a project header counts what is moving; its coordinator leads")
        expect(content.groups[1].rows.map(\.tone) == [.quiet, .attention, .running, .todo, .quiet]
               && content.groups[1].rows.last?.depth == 1 && content.groups[1].rows[3].opens == .task
               && content.groups[1].rows[1].opens == .conversation(URL(string: "claude://code/continue?session=local_w")!),
               "rows show their state; a conversation opens in Claude, a task not started opens the board")
        var pilotEntry = entry("autopilot-a1", .autopilot(needsYou: true, running: false, label: "待你确认"))
        pilotEntry.link = URL(fileURLWithPath: "/tmp/report.md")
        expect(SidePanelContent.row(pilotEntry, project: nil).opens == .autopilot,
               "a 自主工作 task opens its own dialog, never its report file in some editor")

        // The panel itself.
        let panel = SidePanelController()
        var opened: [URL] = [], shownPilot = 0, actions: [ProjectAction] = []
        panel.onOpen = { opened.append($0) }
        panel.onShowAutopilot = { shownPilot += 1 }
        panel.onAction = { actions.append($0) }
        panel.update(projects: projects, now: start)
        let root = panel.window?.contentView
        func find<T: NSView>(_ id: String, in view: NSView? = root) -> T? {
            guard let view else { return nil }
            if view.identifier?.rawValue == id, let match = view as? T { return match }
            for child in view.subviews { if let match: T = find(id, in: child) { return match } }
            return nil
        }
        expect((find("side-status") as NSTextField?)?.stringValue == "2 个会话等你回复", "the status line counts waiting conversations")
        expect(panel.tab == .messages && (find("side-row:waiting:local_w") as NSView?) != nil && (find("side-row:cg-a:local_r") as NSView?) == nil,
               "the panel opens on 消息, which lists what waits on you")
        (find("side-row:waiting:local_w") as NSButton?)?.performClick(nil)
        expect(opened == [URL(string: "claude://code/continue?session=local_w")!] && shownPilot == 0,
               "a conversation opens in Claude")
        panel.select(.projects)
        expect(panel.collapsed == ["cg-b", "cg-c"], "a group with nothing going on starts folded")
        expect((find("side-group:waiting") as NSView?) == nil && (find("side-group:cg-a") as NSView?) != nil,
               "项目 lists the projects; 等你回复 stays on 消息")
        let projectsTab: NSButton = find("side-tab-projects")!, reposTab: NSButton = find("side-tab-repos")!
        expect((projectsTab as? QQTabButton)?.selected == true && (reposTab as? QQTabButton)?.selected == false, "the chosen tab is marked")

        // Right-click menus replace the project window.
        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "—" : $0.title } }
        func choose(_ title: String, in menu: NSMenu) {
            if let index = menu.items.firstIndex(where: { $0.title == title }) { menu.performActionForItem(at: index) }
            else { fatalError("FAIL: no menu item \(title) in \(titles(menu))") }
        }
        let rowsByID = Dictionary(panel.content.groups.flatMap { group in group.rows.map { ("\(group.id):\($0.id)", $0) } }, uniquingKeysWith: { a, _ in a })
        let task = panel.menu(for: rowsByID["cg-a:n1"]!)
        expect(titles(task) == ["在 Claude 里开始", "交给自主工作", "打开原链接", "—", "归到…", "—", "完成"], "a task's menu: \(titles(task))")
        actions.removeAll()
        choose("在 Claude 里开始", in: task); choose("交给自主工作", in: task); choose("完成", in: task)
        let fileTo = task.items.first { $0.title == "归到…" }!.submenu!
        expect(titles(fileTo) == ["生活", "空的", "—", "移出项目"], "a filed task can move to another project or out: \(titles(fileTo))")
        choose("生活", in: fileTo)
        expect(actions == [.start(noteID: "n1", project: "cg-a"), .delegate(noteID: "n1", project: "cg-a"), .done(noteID: "n1"),
                           .file(entryID: "n1", isNote: true, project: "cg-b")], "each item does what it says")
        let session = panel.menu(for: rowsByID["cg-b:local_q"]!)
        expect(titles(session) == ["在 Claude 里打开", "设为「生活」的统筹"], "a conversation in a Claude group: open or make it the coordinator")
        actions.removeAll(); choose("设为「生活」的统筹", in: session)
        expect(actions == [.setCoordinator(project: "cg-b", session: "local_q")], "picking a coordinator")
        expect(!titles(panel.menu(for: rowsByID["cg-a:local_c"]!)).contains { $0.hasPrefix("设为") }, "the coordinator is not offered again")
        let loose = panel.menu(for: rowsByID["unfiled:local_x"]!)
        expect(titles(loose).contains("归到…") && titles(loose.items.first { $0.title == "归到…" }!.submenu!) == ["新模型上线", "生活", "空的"],
               "an unfiled conversation can be filed")
        let groupA = panel.menu(for: panel.content.groups.first { $0.id == "cg-a" }!)
        let groupB = panel.menu(for: panel.content.groups.first { $0.id == "cg-b" }!)
        expect(titles(groupA) == ["收起", "—", "在这里加一件事", "打开统筹会话"] && titles(groupB) == ["展开", "—", "在这里加一件事", "新建统筹会话"],
               "a project header offers adding a task and its coordinator: \(titles(groupA)) \(titles(groupB))")
        actions.removeAll(); choose("新建统筹会话", in: groupB)
        expect(actions == [.newCoordinator(project: "cg-b")], "creating a coordinator")
        expect(titles(panel.menu(for: panel.content.groups.first { $0.id == "waiting" }!)) == ["收起"], "等你回复 is only a group")

        // Adding a task.
        choose("在这里加一件事", in: groupA)
        let field: NSTextField = find("side-input")!
        expect(panel.addTarget == "cg-a" && field.placeholderString == "＋ 加到「新模型上线」，回车添加", "adding goes to that project")
        field.stringValue = "  补一个回归测试 "
        actions.removeAll()
        _ = field.target?.perform(field.action)
        expect(actions == [.add(text: "补一个回归测试", project: "cg-a")] && field.stringValue.isEmpty && panel.addTarget == nil,
               "enter adds it there; the next one is guessed again")
        field.stringValue = "随手一件事"
        _ = field.target?.perform(field.action)
        expect(actions.last == .add(text: "随手一件事", project: nil), "without a project Dewdesk guesses")
        panel.say("已加好")
        expect((find("side-message") as NSTextField?)?.stringValue == "已加好" && (find("side-message") as NSTextField?)?.isHidden == false,
               "what happened is said above the input")
        let search: NSSearchField = find("side-search")!
        search.stringValue = "local_q"
        _ = search.target?.perform(search.action)
        expect((find("side-row:cg-b:local_q") as NSView?) != nil && (find("side-row:cg-a:local_w") as NSView?) == nil,
               "searching shows matching rows, even in folded groups, and hides the rest")
        search.stringValue = ""
        _ = search.target?.perform(search.action)
        (find("side-group:cg-b") as NSButton?)?.performClick(nil)
        (find("side-group:cg-a") as NSButton?)?.performClick(nil)
        expect(!panel.collapsed.contains("cg-b") && panel.collapsed.contains("cg-a")
               && (find("side-row:cg-b:local_q") as NSView?) != nil && (find("side-row:cg-a:local_r") as NSView?) == nil,
               "group headers fold and unfold, and stay as the person left them")
        panel.update(projects: projects, now: start)
        expect(!panel.collapsed.contains("cg-b"), "an unfolded quiet group stays open across updates")
        // The window can be picked up: some view under the header must let the mouse move it.
        func movable(_ view: NSView?) -> Bool {
            guard let view else { return false }
            if view.mouseDownCanMoveWindow && !(view is NSControl) && view.frame.height > 60 { return true }
            return view.subviews.contains(where: movable)
        }
        expect(panel.window?.isMovableByWindowBackground == true && movable(root), "the panel can be dragged by its header")
        var startedEntry = entry("local_s", .running); startedEntry.noteID = "n9"
        let startedMenu = panel.menu(for: SidePanelContent.row(startedEntry, project: nil, owner: "cg-a"))
        let startedTitles = startedMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
        var picked: [ProjectAction] = []
        panel.onAction = { picked.append($0) }
        if let index = startedMenu.items.firstIndex(where: { $0.title == "完成" }) { startedMenu.performActionForItem(at: index) }
        expect(startedTitles == ["在 Claude 里打开", "归到…", "完成"] && picked == [.done(noteID: "n9")],
               "a started task opens its conversation and is finished only by the person: \(startedTitles)")
        // 我记的: the person's own tasks, across projects, not Lark's or 自主工作's.
        var own = entry("n-own", .todo, ago: 100); own.noteID = "n-own"
        var lark = entry("lark-om_1", .todo, ago: 50); lark.noteID = "lark-om_1"
        var auto = entry("auto-1", .todo, ago: 40); auto.noteID = "auto-1"
        var ownStarted = entry("local_go", .running, ago: 5); ownStarted.noteID = "n-go"
        let mixed = [Project(id: "cg-a", name: "新模型上线", coordinator: nil, entries: [own, lark, ownStarted]),
                     Project(id: "", name: "未归类", coordinator: nil, entries: [auto, { var e = entry("n-loose", .todo, ago: 10); e.noteID = "n-loose"; return e }()])]
        let mineGroup = SidePanelContent.build(projects: mixed, now: start).groups.first { $0.id == "mine" }
        expect(mineGroup?.title == "我记的" && mineGroup?.rows.map(\.id) == ["n-loose", "n-own", "local_go"]
               && mineGroup?.rows.map(\.subtitle) == ["未归类", "新模型上线", "新模型上线"],
               "我记的 lists only hand-written tasks, not-started first, newest first, with their project: \(mineGroup?.rows.map(\.id) ?? [])")
        expect(SidePanelContent.build(projects: mixed, now: start).groups.map(\.id).prefix(2) == ["mine", "cg-a"],
               "it sits at the top when nothing is waiting")
        // 仓库, 开发机 and 更多 pages.
        var behind = ProjectCheckout(path: "/w/app", name: "app", repository: "/w/app/.git", branch: "main", head: "abc", upstream: "origin/main")
        behind.behind = 2
        let level = ProjectCheckout(path: "/w/app2", name: "app2", repository: "/w/app/.git", branch: "dev", head: "abc", upstream: "origin/dev")
        var forwarded: [String] = [], synced = 0, forwardAll = 0
        panel.onFastForward = { forwarded.append($0.path) }
        panel.onSyncRepositories = { synced += 1 }
        panel.onFastForwardAll = { forwardAll += 1 }
        panel.update(repositories: [ProjectRepository(id: "/w/app/.git", name: "app", checkouts: [behind, level], fetchedAt: nil, fetchError: nil)],
                     status: "已拉取 1 个仓库", busy: false)
        expect((find("side-tab-badge-repos") as NSTextField?)?.stringValue == "1", "the 仓库 tab counts checkouts behind")
        panel.select(.repos)
        expect((find("side-row:repo-app:/w/app") as NSView?) != nil && (find("side-action-note") as NSTextField?)?.stringValue == "已拉取 1 个仓库",
               "仓库 lists what needs attention under its repository, with the last outcome")
        (find("side-repo-sync") as NSButton?)?.performClick(nil)
        (find("side-repo-forward-all") as NSButton?)?.performClick(nil)
        expect(synced == 1 && forwardAll == 1, "sync and fast-forward everything are one click each")
        var checked = 0, toggled: [String] = []
        panel.onCheckMachines = { checked += 1 }
        panel.onToggleKeepAlive = { toggled.append($0) }
        var health = DevMachineHealth(checkedAt: Date()); health.reachable = false; health.error = "网络不通"
        panel.update(machines: [DevMachine(name: "开发机 A", ssh: "me@a")], health: ["me@a": health], checking: false, note: nil)
        panel.select(.machines)
        expect((find("side-row:machines:me@a") as NSView?) != nil && (find("side-tab-badge-machines") as NSTextField?)?.isHidden == false,
               "开发机 lists each machine; one that is down shows on the tab")
        (find("side-machines-check") as NSButton?)?.performClick(nil)
        expect(checked == 1, "check now")
        var ran = 0
        let sub = NSMenu(); sub.addItem(withTitle: "子项", action: nil, keyEquivalent: "")
        panel.moreItems = { [SideMoreItem(id: "a", title: "动作", subtitle: "说明", symbol: "star", action: { ran += 1 }),
                             SideMoreItem(id: "m", title: "带菜单", subtitle: nil, symbol: "gear", menu: sub)] }
        panel.select(.more)
        (find("side-row:more:a") as NSButton?)?.performClick(nil)
        expect(ran == 1 && (find("side-row:more:m") as NSView?)?.menu === sub, "更多 runs actions and offers each setting's own menu")
        panel.select(.messages)
        expect((find("side-scene") as NSView?) != nil && panel.sceneView.maximumFramesPerSecond == 8,
               "消息 shows the room, small and at a few frames a second")
        expect(panel.window?.isVisible == false, "the test never shows a window")

        print("PASS: \(checks) side panel checks")
    }
}
