import AppKit

@main
enum WorkbenchTests {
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
    static func identifiers(in view: NSView, prefix: String) -> [String] {
        var found: [String] = []
        if let id = view.identifier?.rawValue, id.hasPrefix(prefix) { found.append(String(id.dropFirst(prefix.count))) }
        for child in view.subviews { found += identifiers(in: child, prefix: prefix) }
        return found
    }
    static func settle(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } while !condition() && Date() < deadline
        if !condition() { fatalError("FAIL: timed out waiting") }
    }

    static func main() throws {
        _ = NSApplication.shared
        let now = Date(timeIntervalSince1970: 1_796_000_000)

        // What the probe's answer means.
        let healthy = DevMachineHealth.parse("""
            dewdesk=1
            claude=2.1.331 (Claude Code)
            auth={  "loggedIn": true,  "authMethod": "claude.ai",  "email": "someone@example.com",  "loginExpiresAt": "2026-12-14T06:12:25.907Z"}
            sessions=2
            keeper=1
            disk=55%
            """, at: now)
        expect(healthy.reachable && healthy.claude == "2.1.331" && healthy.loggedIn == true && healthy.sessions == 2 && healthy.keeper
               && healthy.diskPercent == 55 && healthy.level == .ok && healthy.summary == "正常 · 2 个 Claude 会话在跑", "a working machine reads as fine")
        expect(healthy.loginExpires != nil && !healthy.details(at: now).contains("example.com") && healthy.details(at: now).hasPrefix("Claude 2.1.331 · 登录 "),
               "only the version, login expiry and disk are kept; the account is not")
        expect(healthy.warning(at: now) == nil && healthy.warning(at: healthy.loginExpires!.addingTimeInterval(-86_400)) == "Claude 登录快过期了",
               "a login about to lapse is flagged ahead of time")
        let idle = DevMachineHealth.parse("dewdesk=1\nclaude=2.1.331 (Claude Code)\nauth={\"loggedIn\": true}\nsessions=0\nkeeper=0\ndisk=93%\n", at: now)
        expect(idle.level == .idle && idle.summary == "没有 Claude 会话在跑" && idle.warning(at: now) == "磁盘快满了" && idle.hasTmux && !idle.keeper,
               "installed and logged in but nothing running")
        let loggedOut = DevMachineHealth.parse("dewdesk=1\nclaude=2.1.331\nauth={\"loggedIn\": false}\nsessions=0\nkeeper=none\n", at: now)
        expect(loggedOut.level == .down && loggedOut.summary == "Claude 没有登录" && !loggedOut.hasTmux, "a logged-out Claude is a problem")
        let silentAuth = DevMachineHealth.parse("dewdesk=1\nclaude=2.1.331\nauth=\nsessions=0\nkeeper=0\n", at: now)
        expect(silentAuth.loggedIn == false && silentAuth.level == .down, "no login report counts as not logged in")
        let bare = DevMachineHealth.parse("dewdesk=1\nsessions=0\nkeeper=0\ndisk=10%\n", at: now)
        expect(bare.level == .down && bare.summary == "没有装 Claude Code", "a machine without Claude says so")
        let noise = DevMachineHealth.parse("Welcome to the jump host!\n", at: now)
        expect(!noise.reachable && noise.level == .down && noise.summary == "连不上：开发机没有按预期回应", "a banner without the probe's marker is not a result")
        expect(DevMachineHealth.parse("dewdesk=1\nclaude=x\nauth={\"loggedIn\":true}\nsessions=99999\ndisk=abc\n", at: now).sessions == 999,
               "numbers from the remote side are bounded")

        // Which targets are allowed.
        expect(DevMachine(name: "a", ssh: "1234.me.ws@gateway-us.example.org").isValid && DevMachine(name: "a", ssh: "devbox", port: 22222).isValid,
               "a user@host or an ssh alias is fine")
        for bad in ["", "-oProxyCommand=evil", "host; rm -rf /", "a b", "@host", "user@", "a@b@c", "host$(x)", "主机"] {
            expect(!DevMachine(name: "a", ssh: bad).isValid, "refused as an ssh target: \(bad)")
        }
        expect(!DevMachine(name: " ", ssh: "host").isValid && !DevMachine(name: "a", ssh: "host", port: 0).isValid, "a name and a real port are required")
        expect(DevMachineMonitor.arguments(for: DevMachine(name: "a", ssh: "me@box", port: 2222)).suffix(6) == ["-p", "2222", "--", "me@box", "sh", "-s"]
               && DevMachineMonitor.arguments(for: DevMachine(name: "a", ssh: "box")).contains("BatchMode=yes"),
               "ssh never prompts and the target cannot be read as an option")
        expect(!DevMachineMonitor.probe.contains("new-session") && DevMachineMonitor.starter.contains("claude --remote-control")
               && DevMachineMonitor.starter.contains("has-session -t dewdesk-claude"), "the probe only reads; the starter never starts a second session")

        // The monitor against a fake ssh.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workbench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = folder.appendingPathComponent("machines.json")
        var calls: [(target: String, script: String)] = []
        var answers: [String: CommandResult] = [:], remoteSessions = 0, keeper = false
        let lock = NSLock()
        let monitor = DevMachineMonitor(configURL: config) { executable, arguments, input, _ in
            lock.lock(); defer { lock.unlock() }
            let target = arguments[arguments.count - 3], script = String(decoding: input ?? Data(), as: UTF8.self)
            calls.append((target, script))
            if executable != "/usr/bin/ssh" { return CommandResult(status: 127, output: "") }
            if let fixed = answers[target] { return fixed }
            if script == DevMachineMonitor.starter { keeper = true; remoteSessions = 1; return CommandResult(status: 0, output: "started=1\n") }
            return CommandResult(status: 0, output: "dewdesk=1\nclaude=2.1.331\nauth={\"loggedIn\":true}\nsessions=\(remoteSessions)\nkeeper=\(keeper ? 1 : 0)\ndisk=40%\n")
        }
        var notified = 0
        monitor.onChange = { notified += 1 }
        expect(monitor.machines.isEmpty && monitor.configError == nil && monitor.attention == nil, "no list yet is not an error")
        monitor.checkNow()
        expect(!monitor.isChecking && calls.isEmpty && notified == 1, "with no machines nothing is contacted")
        try monitor.ensureConfigFile()
        expect(FileManager.default.fileExists(atPath: config.path) && monitor.machines.isEmpty && monitor.configError == "有 1 台开发机的配置不完整，已跳过",
               "the first edit starts from a placeholder that is never contacted")
        try Data("""
            [{"name": "A 机", "ssh": "me@a.example"}, {"name": "B 机", "ssh": "b-box", "port": 2222}, {"name": "坏的", "ssh": "-oEvil"},
             {"name": "重复", "ssh": "me@a.example"}]
            """.utf8).write(to: config)
        answers["b-box"] = CommandResult(status: 255, output: "", errorOutput: "me@b: Permission denied (gssapi-with-mic).\n")
        monitor.checkNow(at: now)
        expect(monitor.isChecking, "a check is visible while it runs")
        monitor.checkNow(at: now)
        settle { !monitor.isChecking }
        expect(monitor.machines.map(\.name) == ["A 机", "B 机"] && monitor.configError == "有 2 台开发机的配置不完整，已跳过",
               "unusable and repeated entries are skipped and reported")
        expect(calls.map(\.target) == ["me@a.example", "b-box"] && calls.allSatisfy { $0.script == DevMachineMonitor.probe },
               "each usable machine is probed once, read-only")
        expect(monitor.health["me@a.example"]?.level == .idle && monitor.health["b-box"]?.summary == "连不上：认证失败，在终端运行 kinit 后再试"
               && monitor.attention == "1 台有问题", "one idle, one unreachable")
        answers["b-box"] = nil; remoteSessions = 1
        monitor.checkNow(at: now); settle { !monitor.isChecking }
        expect(monitor.attention == nil && monitor.health["b-box"]?.level == .ok, "both fine once sessions are running")

        // Keep-alive is opt-in, per machine, and paced.
        remoteSessions = 0; calls.removeAll()
        monitor.checkNow(at: now); settle { !monitor.isChecking }
        expect(!calls.contains { $0.script == DevMachineMonitor.starter } && monitor.attention == "2 台没有会话",
               "without the switch an idle machine is only reported")
        try monitor.setKeepAlive(true, for: "me@a.example")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! [[String: Any]]
        expect(saved.count == 4 && saved[0]["keepAlive"] as? Bool == true && saved[1]["keepAlive"] == nil && saved[2]["ssh"] as? String == "-oEvil",
               "the switch is saved for that machine only, and entries not in use are kept as written")
        calls.removeAll()
        monitor.checkNow(at: now); settle { !monitor.isChecking }
        expect(calls.filter { $0.script == DevMachineMonitor.starter }.map(\.target) == ["me@a.example"], "only the switched-on machine gets a session started")
        expect(monitor.health["me@a.example"]?.level == .ok && monitor.health["me@a.example"]?.startNote == "刚拉起了一个会话"
               && monitor.health["me@a.example"]?.keeper == true, "and is checked again afterwards")
        remoteSessions = 0; keeper = false; calls.removeAll()
        monitor.checkNow(at: now.addingTimeInterval(600)); settle { !monitor.isChecking }
        expect(!calls.contains { $0.script == DevMachineMonitor.starter }, "a session that died again is not restarted more than once per half hour")
        monitor.checkNow(at: now.addingTimeInterval(1900)); settle { !monitor.isChecking }
        expect(calls.contains { $0.script == DevMachineMonitor.starter }, "after that it is tried again")
        remoteSessions = 0; keeper = true; calls.removeAll()
        monitor.checkNow(at: now.addingTimeInterval(9000)); settle { !monitor.isChecking }
        expect(!calls.contains { $0.script == DevMachineMonitor.starter }, "an existing keeper session is never doubled")
        try monitor.setKeepAlive(false, for: "me@a.example")
        expect(monitor.machines[0].keepAlive == nil, "the switch turns off again")
        try Data("{broken".utf8).write(to: config)
        monitor.reload()
        expect(monitor.machines.isEmpty && monitor.configError == "开发机列表读不懂，请检查 JSON 格式", "a damaged list contacts nobody")
        try monitor.setKeepAlive(true, for: "me@a.example")
        let untouched = String(decoding: try Data(contentsOf: config), as: UTF8.self)
        expect(untouched == "{broken", "and is never overwritten")

        // The project panel.
        func checkout(_ name: String, repository: String, behind: Int = 0, ahead: Int = 0, changes: Int = 0) -> ProjectCheckout {
            ProjectCheckout(path: "/w/\(name)", name: name, repository: "/w/\(repository)/.git", branch: "main", head: "abc",
                            upstream: "origin/main", ahead: ahead, behind: behind, changes: changes)
        }
        let repositories = [
            ProjectRepository(id: "/w/server/.git", name: "server", checkouts: [checkout("server_fix", repository: "server", behind: 3),
                checkout("server", repository: "server", behind: 1, changes: 2), checkout("server_a", repository: "server"), checkout("server_b", repository: "server")],
                fetchedAt: now.addingTimeInterval(-600), fetchError: nil),
            ProjectRepository(id: "/w/web/.git", name: "web", checkouts: [checkout("web", repository: "web")], fetchedAt: nil, fetchError: "认证失败：在终端运行 kinit 后再试")]
        let panel = ProjectSyncPanelController()
        let root = panel.window!.contentView!
        var synced = 0, forwarded: [String] = [], forwardedAll = 0, revealed: [String] = []
        panel.onSync = { synced += 1 }
        panel.onFastForward = { forwarded.append($0.name) }
        panel.onFastForwardAll = { forwardedAll += 1 }
        panel.onReveal = { revealed.append($0.name) }
        panel.update(repositories: repositories, headline: ProjectSyncController.headline(repositories: repositories, scanned: true),
                     activity: .idle, message: "已拉取 1 个仓库，1 个失败", now: now)
        root.layoutSubtreeIfNeeded()
        expect((find("project-headline", in: root) as NSTextField?)?.stringValue == "2 个仓库 · 5 个工作区 · 2 个落后远端 · 1 个有未提交改动"
               && (find("project-status", in: root) as NSTextField?)?.stringValue == "已拉取 1 个仓库，1 个失败", "the heading counts and the last outcome is shown")
        expect((find("project-repository:server", in: root) as NSTextField?)?.stringValue == "server · 4 个工作区 · 10 分钟前拉取"
               && (find("project-repository:web", in: root) as NSTextField?)?.stringValue == "web · 1 个工作区 · 还没拉取过", "each repository says when it was fetched")
        expect(identifiers(in: root, prefix: "project-name:") == ["/w/server_fix", "/w/server"]
               && (find("project-level:server", in: root) as NSTextField?)?.stringValue == "另有 2 个与远端一致"
               && (find("project-level:web", in: root) as NSTextField?)?.stringValue == "全部与远端一致", "only working copies that need attention get a row")
        expect((find("project-summary:/w/server", in: root) as NSTextField?)?.stringValue == "main · 落后 1 · 2 处未提交"
               && (find("project-error:web", in: root) as NSTextField?)?.stringValue == "上次拉取失败：认证失败：在终端运行 kinit 后再试", "rows explain themselves")
        expect(identifiers(in: root, prefix: "project-forward:") == ["/w/server_fix"], "only a clean branch that is strictly behind offers a fast-forward")
        let forwardAll: NSButton = find("project-forward-all", in: root)!, sync: NSButton = find("project-sync", in: root)!
        expect(forwardAll.title == "全部快进（1）" && forwardAll.isEnabled && !forwardAll.isHidden && sync.isEnabled, "the buttons reflect what can be done")
        (find("project-forward:/w/server_fix", in: root) as NSButton?)?.performClick(nil)
        (find("project-reveal:/w/server", in: root) as NSButton?)?.performClick(nil)
        sync.performClick(nil); forwardAll.performClick(nil)
        expect(forwarded == ["server_fix"] && revealed == ["server"] && synced == 1 && forwardedAll == 1, "each control reports to its owner only")
        panel.update(repositories: repositories, headline: "x", activity: .fetching(done: 1, total: 2), message: "旧消息", now: now)
        expect((find("project-status", in: root) as NSTextField?)?.stringValue == "正在拉取 1/2…" && !sync.isEnabled && !forwardAll.isEnabled
               && (find("project-forward:/w/server_fix", in: root) as NSButton?)?.isEnabled == false, "everything is locked while git is running")
        panel.update(repositories: [], headline: "没有找到 git 项目", activity: .idle, message: nil, now: now)
        expect(identifiers(in: root, prefix: "project-repository:").isEmpty && forwardAll.isHidden, "an empty list is empty")
        expect(ProjectSyncPanelController.fetched(now.addingTimeInterval(-30), now: now) == "刚刚拉取"
               && ProjectSyncPanelController.fetched(now.addingTimeInterval(-7300), now: now) == "2 小时前拉取"
               && ProjectSyncPanelController.fetched(now.addingTimeInterval(-200_000), now: now) == "2 天前拉取", "fetch age reads in whole units")

        // Menus.
        try Data("[{\"name\": \"A 机\", \"ssh\": \"me@a.example\", \"keepAlive\": true}]".utf8).write(to: config)
        remoteSessions = 0; keeper = true
        monitor.checkNow(at: now); settle { !monitor.isChecking }
        let projects = ProjectSyncController(roots: { [] })
        let menus = WorkbenchMenus(projects: projects, machines: monitor)
        var shown = 0, edited = 0
        menus.onShowProjects = { shown += 1 }
        menus.onEditMachines = { edited += 1 }
        let projectItem = menus.makeProjectItem(), machineItem = menus.makeMachineItem()
        menus.refresh()
        expect(projectItem.title == "仓库" && machineItem.title == "开发机（1 台没有会话）", "titles carry what needs attention")
        expect(WorkbenchMenus.projectTitle(behind: 3) == "仓库（3 个落后）" && WorkbenchMenus.machineTitle(attention: nil) == "开发机", "and nothing when all is well")
        var titles = projectItem.submenu!.items.map { $0.isSeparatorItem ? "—" : $0.title }
        expect(titles == ["还没有看过项目", "—", "同步全部（只拉取，不动文件）", "—", "打开仓库清单…"], "the project menu before any scan: \(titles)")
        projectItem.submenu!.performActionForItem(at: 4)
        expect(shown == 1, "the last item opens the panel")
        titles = machineItem.submenu!.items.map { $0.isSeparatorItem ? "—" : $0.title }
        expect(titles.count == 6 && titles[0] == "🟡 A 机 · 没有 Claude 会话在跑" && titles[1].contains("Claude 2.1.331") && titles[1].contains("磁盘 40%")
               && titles[2].contains("没有会话时自动拉起一个") && titles[4] == "立即检查" && titles[5] == "编辑开发机列表…", "the machine menu: \(titles)")
        expect(machineItem.submenu!.items[2].state == .on && machineItem.submenu!.items[0].isEnabled == false, "the keep-alive switch shows its state")
        machineItem.submenu!.performActionForItem(at: 2)
        settle { !monitor.isChecking }
        expect(monitor.machines[0].keepAlive == nil, "choosing the switch flips it and saves")
        machineItem.submenu!.performActionForItem(at: machineItem.submenu!.items.count - 1)
        expect(edited == 1, "the list can be edited from the menu")

        print("PASS: \(checks) dev machine, project panel and menu checks (fake ssh; no network)")
    }
}
