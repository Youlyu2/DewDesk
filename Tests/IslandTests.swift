import Foundation

@main
enum IslandTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)", file: file, line: line) }
    }

    static func event(_ name: String, session: String = "s1", source: String = "claude", _ extra: [String: Any] = [:]) -> IslandEvent {
        var json: [String: Any] = ["hook_event_name": name, "session_id": session, "_source": source, "cwd": "/tmp/demo-project"]
        for (key, value) in extra { json[key] = value }
        return IslandEvent(json: json)!
    }

    static func decision(_ data: Data?) -> [String: Any]? {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = object["hookSpecificOutput"] as? [String: Any],
              output["hookEventName"] as? String == "PermissionRequest" else { return nil }
        return output["decision"] as? [String: Any]
    }

    static func main() {
        stateMachine()
        permissions()
        questions()
        hooksConfig()
        preferences()
        fileSafety()
        endToEnd()
        print("IslandTests passed \(checks) checks")
    }

    static func stateMachine() {
        let store = IslandStore()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        expect(IslandEvent(json: ["hook_event_name": "Stop"]) == nil, "an event without a session is dropped")
        expect(IslandEvent(json: ["hook_event_name": "Stop", "session_id": "../../etc"]) == nil, "unsafe session ids are dropped")
        store.apply(event("SessionStart"), now: t0)
        expect(store.session("claude:s1")?.status == .idle, "session start is idle")
        expect(store.session("claude:s1")?.projectName == "demo-project", "project from cwd")
        store.apply(event("UserPromptSubmit", ["prompt": "修复登录页的样式\n第二行"]), now: t0.addingTimeInterval(1))
        var session = store.session("claude:s1")!
        expect(session.status == .running && session.turnStartedAt == t0.addingTimeInterval(1), "prompt starts a turn")
        expect(session.displayTitle == "修复登录页的样式 第二行", "first prompt titles the session")
        store.apply(event("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "npm test"]]), now: t0.addingTimeInterval(2))
        session = store.session("claude:s1")!
        expect(session.tool == "Bash" && session.toolDetail == "npm test", "tool in use")
        store.apply(event("PostToolUse", ["tool_name": "Bash"]), now: t0.addingTimeInterval(3))
        expect(store.session("claude:s1")?.tool == nil, "tool done")
        // A subagent's stop does not finish the parent's turn.
        store.apply(event("Stop", ["agent_id": "sub1", "stop_hook_active": false]), now: t0.addingTimeInterval(4))
        expect(store.session("claude:s1")?.status == .running, "subagent stop keeps the parent running")
        let (_, signals) = store.apply(event("Stop", ["stop_hook_active": false, "last_assistant_message": "全部改好了，测试通过。"]),
                                       now: t0.addingTimeInterval(5))
        session = store.session("claude:s1")!
        expect(session.status == .completed && session.lastMessage == "全部改好了，测试通过。", "stop completes with the reply")
        expect(signals == [.completed("claude:s1")], "completion signal")
        store.apply(event("Stop", ["background_tasks": [["status": "running"]]]), now: t0.addingTimeInterval(6))
        expect(store.session("claude:s1")?.status == .running, "background work keeps it running")
        store.apply(event("StopFailure", ["error": "rate limited"]), now: t0.addingTimeInterval(7))
        expect(store.session("claude:s1")?.status == .failed, "stop failure")
        // Cross-session notes are not the session's title.
        store.apply(event("UserPromptSubmit", session: "s2", ["prompt": "<cross-session-message>hi"]), now: t0)
        expect(store.session("claude:s2")?.firstPrompt == nil, "tagged prompts do not title")
        store.apply(event("SessionStart", session: "s2", ["session_title": "我的标题"]), now: t0)
        expect(store.session("claude:s2")?.displayTitle == "我的标题", "explicit title wins")
        store.apply(event("SessionEnd", session: "s2"), now: t0)
        expect(store.session("claude:s2") == nil, "session end removes it")
        // Codex and Claude sessions with the same id stay apart.
        store.apply(event("UserPromptSubmit", session: "s1", source: "codex", ["prompt": "x"]), now: t0)
        expect(store.sessions.count == 2, "sources are separate")
        // Ordering: needs attention first.
        expect(store.orderedSessions.first?.id == "claude:s1", "failed sorts before running")
        // Pruning dead agents.
        store.apply(event("PreToolUse", session: "s3", ["_agent_pid": 4242, "tool_name": "Read"]), now: t0)
        store.prune(now: t0.addingTimeInterval(10)) { $0 != 4242 }
        expect(store.session("claude:s3") == nil, "dead agent pruned")
        store.prune(now: t0.addingTimeInterval(IslandStore.staleAfter + 100)) { _ in true }
        expect(store.sessions.isEmpty, "stale sessions pruned")
    }

    static func permissions() {
        let store = IslandStore(autoApprove: ["TodoWrite"])
        let (auto, _) = store.apply(event("PermissionRequest", ["tool_name": "TodoWrite", "tool_input": [:]]))
        guard case .reply(let autoData) = auto else { return expect(false, "auto-approved tool answers at once") }
        expect(decision(autoData)?["behavior"] as? String == "allow", "auto allow")
        expect(store.requests.isEmpty, "no card for auto-approved tools")

        let (held, signals) = store.apply(event("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "rm -rf build", "description": "清理"],
            "permission_suggestions": [["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "rm:*"]], "behavior": "allow", "destination": "localSettings"]]]))
        guard case .hold(let id) = held else { return expect(false, "a permission request is held") }
        expect(signals == [.attention("claude:s1")], "attention signal")
        expect(store.session("claude:s1")?.status == .waiting, "waiting for the user")
        expect(store.attentionCount == 1, "counts as attention")
        let request = store.request(id)!
        expect(request.summary == "rm -rf build" && request.detail?.contains("# 清理") == true, "card shows the command")

        // A second request for the same tool waits behind; "always" answers both.
        guard case .hold(let second) = store.apply(event("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "rm a"]])).0 else {
            return expect(false, "second held")
        }
        let always = decision(store.resolve(id, with: .allowAlways))!
        expect(always["behavior"] as? String == "allow", "always allows")
        let rules = always["updatedPermissions"] as? [[String: Any]]
        expect(rules?.first?["destination"] as? String == "session", "always is held for the session only")
        expect((rules?.first?["rules"] as? [[String: Any]])?.first?["ruleContent"] as? String == "rm:*", "uses Claude's own suggestion")
        expect(store.coveredByAlways == [second] && store.requests.isEmpty, "queued same-tool request covered")
        expect(store.session("claude:s1")?.status == .running, "back to running")

        // Without suggestions, the rule names the tool; MCP tools take no rule content.
        let mcp = store.apply(event("PermissionRequest", ["tool_name": "mcp__lark__send", "tool_input": ["text": "hi"]])).0
        guard case .hold(let mcpID) = mcp else { return expect(false, "mcp held") }
        let mcpRule = ((decision(store.resolve(mcpID, with: .allowAlways))?["updatedPermissions"] as? [[String: Any]])?.first?["rules"] as? [[String: Any]])?.first
        expect(mcpRule?["toolName"] as? String == "mcp__lark__send" && mcpRule?["ruleContent"] == nil, "bare MCP rule")
        expect(IslandText.toolLabel("mcp__lark__send") == "lark · send", "MCP label")

        guard case .hold(let denyID) = store.apply(event("PermissionRequest", ["tool_name": "Write", "tool_input": ["file_path": NSHomeDirectory() + "/x.txt", "content": "hello"]])).0 else {
            return expect(false, "write held")
        }
        expect(store.request(denyID)?.summary == "~/x.txt", "home shortened")
        let denied = decision(store.resolve(denyID, with: .deny))!
        expect(denied["behavior"] as? String == "deny" && denied["message"] as? String == IslandAnswers.denyMessage, "deny with a message")

        guard case .hold(let passID) = store.apply(event("PermissionRequest", ["tool_name": "Edit", "tool_input": [:]])).0 else { return expect(false, "edit held") }
        expect(store.resolve(passID, with: .passThrough) == nil, "pass-through prints nothing")

        // The hook went away (answered in Claude itself).
        guard case .hold(let goneID) = store.apply(event("PermissionRequest", ["tool_name": "Edit", "tool_input": [:]])).0 else { return expect(false, "held") }
        store.cancel(goneID)
        expect(store.requests.isEmpty && store.session("claude:s1")?.status == .running, "cancelled card removed")

        // A stop closes whatever was still waiting.
        _ = store.apply(event("PermissionRequest", ["tool_name": "Edit", "tool_input": [:]]))
        store.apply(event("Stop", ["stop_hook_active": false]))
        expect(store.requests.isEmpty, "stop clears waiting cards")

        // Codex: "always" is kept by the island, per tool and command head.
        guard case .hold(let codexID) = store.apply(event("PermissionRequest", session: "c1", source: "codex",
            ["tool_name": "shell", "tool_input": ["command": ["bash", "-lc", "git status --short"]]])).0 else { return expect(false, "codex held") }
        expect(store.request(codexID)?.summary == "git status --short", "codex command unwrapped")
        let codexAlways = decision(store.resolve(codexID, with: .allowAlways))!
        expect(codexAlways["updatedPermissions"] == nil, "codex gets a plain allow")
        let again = store.apply(event("PermissionRequest", session: "c1", source: "codex",
            ["tool_name": "shell", "tool_input": ["command": ["bash", "-lc", "git diff"]]])).0
        if case .reply = again { expect(true, "codex always covers the same command head") } else { expect(false, "codex always") }
        let other = store.apply(event("PermissionRequest", session: "c1", source: "codex",
            ["tool_name": "shell", "tool_input": ["command": ["bash", "-lc", "rm -rf /tmp/x"]]])).0
        if case .hold = other { expect(true, "other commands still ask") } else { expect(false, "other commands ask") }
    }

    static func questions() {
        let store = IslandStore()
        let input: [String: Any] = ["questions": [
            ["question": "用哪个方案？", "header": "方案", "multiSelect": false,
             "options": [["label": "A", "description": "快"], ["label": "B", "description": "稳"]]],
            ["question": "要哪些检查？", "header": "检查", "multiSelect": true, "options": [["label": "单测"], ["label": "lint"]]],
        ]]
        guard case .hold(let id) = store.apply(event("PermissionRequest", ["tool_name": "AskUserQuestion", "tool_input": input])).0 else {
            return expect(false, "question held")
        }
        let request = store.request(id)!
        guard case .question(let questions) = request.kind else { return expect(false, "parsed as a question") }
        expect(questions.count == 2 && questions[0].options[1].detail == "稳" && questions[1].multiSelect, "questions parsed")
        let answer = decision(store.resolve(id, with: .answer(["用哪个方案？": "B", "要哪些检查？": "单测, lint"])))!
        let updated = answer["updatedInput"] as? [String: Any]
        expect(answer["behavior"] as? String == "allow", "answers allow the tool")
        expect((updated?["answers"] as? [String: String])?["用哪个方案？"] == "B", "answer by question text")
        expect((updated?["questions"] as? [Any])?.count == 2, "questions kept in the input")
    }

    static func hooksConfig() {
        let bridge = "/Users/me/Library/Application Support/VirtualWorkplace/Island/bin/dewdesk-bridge"
        let other: [String: Any] = ["type": "command", "command": "/usr/local/bin/other-hook"]
        let settings: [String: Any] = [
            "theme": "dark",
            "hooks": [
                "Stop": [["hooks": [other]], ["hooks": [["type": "command", "command": "/Users/me/.codeisland/codeisland-bridge"]]]],
                "PermissionRequest": [["hooks": [["type": "command", "command": "~/.codeisland/codeisland-hook.sh", "timeout": 86400]]]],
                "PreToolUse": [["matcher": "Bash", "hooks": [other, ["type": "command", "command": "python3 'x/workplace-claude-hook.py' --managed-hook"]]]],
            ],
        ]
        let before = IslandHooks.status(of: settings, bridge: bridge, source: .claude)
        expect(before == .init(dewdesk: false, codeIsland: true, staleDewdesk: true), "status before")
        let removed = IslandHooks.removing(from: settings, where: IslandHooks.isCodeIsland)
        expect(removed.removed == 2, "two CodeIsland hooks removed")
        let hooks = removed.settings["hooks"] as! [String: Any]
        expect(hooks["PermissionRequest"] == nil, "empty event dropped")
        expect((hooks["Stop"] as! [[String: Any]]).count == 1, "other Stop hook kept")
        let installed = IslandHooks.installing(into: removed.settings, bridge: bridge, source: .claude)
        let after = IslandHooks.status(of: installed, bridge: bridge, source: .claude)
        expect(after == .init(dewdesk: true, codeIsland: false, staleDewdesk: false), "installed, old telemetry hook replaced")
        expect(installed["theme"] as? String == "dark", "unrelated settings kept")
        let commands = IslandHooks.commands(in: installed)
        expect(commands.filter { $0.contains("dewdesk-bridge") }.count == IslandHooks.claudeEvents.count, "one hook per event")
        expect(commands.contains("/usr/local/bin/other-hook"), "other hooks kept")
        let permission = ((installed["hooks"] as! [String: Any])["PermissionRequest"] as! [[String: Any]]).last!["hooks"] as! [[String: Any]]
        expect(permission.first?["timeout"] as? Int == 86400, "permission hook waits a day")
        expect(permission.first?["command"] as? String == "'\(bridge)' --source claude", "quoted bridge path")
        let twice = IslandHooks.installing(into: installed, bridge: bridge, source: .claude)
        expect(IslandHooks.commands(in: twice).count == commands.count, "install is idempotent")
        let codex = IslandHooks.installing(into: [:], bridge: bridge, source: .codex)
        expect(IslandHooks.status(of: codex, bridge: bridge, source: .codex).dewdesk, "codex install")
        expect(IslandHooks.command(bridge: "/a'b", source: .codex) == "'/a'\\''b' --source codex", "single quotes escaped")
        let uninstalled = IslandHooks.removing(from: installed, where: IslandHooks.isDewdesk)
        expect(!IslandHooks.status(of: uninstalled.settings, bridge: bridge, source: .claude).dewdesk, "removed again")
    }

    static func preferences() {
        let suite = "dewdesk.island.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("ExitPlanMode, TodoWrite", forKey: "autoApproveTools")
        defaults.set(false, forKey: "soundEnabled")
        let imported = IslandPreferences.importedFromCodeIsland(defaults)
        expect(imported.autoApprove == ["ExitPlanMode", "TodoWrite"] && !imported.playsSounds, "CodeIsland settings imported")
        defaults.removePersistentDomain(forName: suite)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("island-prefs-\(UUID().uuidString).json")
        try! imported.save(to: url)
        expect(IslandPreferences.load(from: url) == imported, "preferences round-trip")
        try? FileManager.default.removeItem(at: url)

        // Desktop session lookup from Claude's registry.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("island-claude-\(UUID().uuidString)")
        let sessions = root.appendingPathComponent(".claude/sessions")
        let desktop = root.appendingPathComponent("desktop/acct/org")
        try! FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        try! JSONSerialization.data(withJSONObject: ["sessionId": "cli-1", "hostSessionId": "local_abc", "entrypoint": "claude-desktop"])
            .write(to: sessions.appendingPathComponent("777.json"))
        try! JSONSerialization.data(withJSONObject: ["sessionId": "cli-2", "entrypoint": "sdk-cli"]).write(to: sessions.appendingPathComponent("778.json"))
        try! JSONSerialization.data(withJSONObject: ["sessionId": "local_abc", "title": "桌面会话标题"]).write(to: desktop.appendingPathComponent("local_abc.json"))
        var directory = ClaudeSessionDirectory()
        directory.claudeHome = root.appendingPathComponent(".claude")
        directory.desktopSessions = root.appendingPathComponent("desktop")
        expect(directory.info(agentPID: 777, cliSessionID: "cli-1") == .init(hostSessionID: "local_abc", title: "桌面会话标题", isSDK: false), "desktop session found")
        expect(directory.info(agentPID: 778, cliSessionID: "cli-2").isSDK, "SDK run recognised")
        expect(directory.registry(agentPID: 777, cliSessionID: "cli-1") == .init(hostSessionID: "local_abc", title: nil, isSDK: false),
               "the registry read alone leaves the desktop title for later")
        expect(directory.info(agentPID: 777, cliSessionID: "other") == .init(hostSessionID: nil, title: nil, isSDK: false), "pid reuse ignored")
        try? FileManager.default.removeItem(at: root)
    }

    /// Reads that once froze Dewdesk: a FIFO where a file should be must not block.
    static func fileSafety() {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("island-git-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        // A normal checkout, a worktree, and a detached HEAD.
        let repo = root.appendingPathComponent("repo")
        try! manager.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try! "ref: refs/heads/feat/island\n".write(to: repo.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
        try! manager.createDirectory(at: repo.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        expect(IslandGit.branch(at: repo.appendingPathComponent("src/deep").path) == "feat/island", "branch from a subfolder")
        let gitdir = root.appendingPathComponent("repo/.git/worktrees/wt")
        try! manager.createDirectory(at: gitdir, withIntermediateDirectories: true)
        try! "0123456789abcdef\n".write(to: gitdir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let worktree = root.appendingPathComponent("wt")
        try! manager.createDirectory(at: worktree, withIntermediateDirectories: true)
        try! "gitdir: \(gitdir.path)\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        expect(IslandGit.branch(at: worktree.path) == "0123456", "worktree with a detached HEAD")
        // FIFOs: opening one for reading would wait for a writer forever.
        let fifoRepo = root.appendingPathComponent("fifo-repo")
        try! manager.createDirectory(at: fifoRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        expect(mkfifo(fifoRepo.appendingPathComponent(".git/HEAD").path, 0o600) == 0, "made a FIFO HEAD")
        let fifoWorktree = root.appendingPathComponent("fifo-wt")
        try! manager.createDirectory(at: fifoWorktree, withIntermediateDirectories: true)
        expect(mkfifo(fifoWorktree.appendingPathComponent(".git").path, 0o600) == 0, "made a FIFO .git")
        let started = Date()
        expect(IslandGit.branch(at: fifoRepo.path) == nil, "FIFO HEAD gives no branch")
        expect(IslandGit.branch(at: fifoWorktree.path) == nil, "FIFO .git gives no branch")
        expect(IslandFile.read(fifoRepo.appendingPathComponent(".git/HEAD").path, limit: 100) == nil, "FIFO is not read")
        expect(Date().timeIntervalSince(started) < 1, "and none of it waits")
        // Size cap.
        let big = root.appendingPathComponent("big")
        try! Data(count: 5000).write(to: big)
        expect(IslandFile.read(big.path, limit: 4096) == nil && IslandFile.read(big.path, limit: 5000)?.count == 5000, "size cap")
        expect(IslandGit.branch(at: "/nonexistent/folder") == nil, "missing folder")
    }

    /// The real bridge binary against the real socket server.
    static func endToEnd() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--bridge"), index + 1 < arguments.count else {
            print("(skipping end-to-end: no --bridge)")
            return
        }
        let bridge = arguments[index + 1]
        let folder = URL(fileURLWithPath: "/tmp/dwi-\(getpid())")
        try? FileManager.default.removeItem(at: folder)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let socket = folder.appendingPathComponent("island.sock").path

        func run(_ payload: [String: Any], socketPath: String = socket, onStart: ((Process) -> Void)? = nil) -> (Process, Pipe) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: bridge)
            process.arguments = ["--source", "claude", "--socket", socketPath]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try! process.run()
            input.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: payload))
            try! input.fileHandleForWriting.close()
            onStart?(process)
            return (process, output)
        }
        func spin(until done: () -> Bool, timeout: TimeInterval = 5) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return done()
        }

        // No island running: exit at once, print nothing.
        let started = Date()
        let (lonely, lonelyOut) = run(["hook_event_name": "PermissionRequest", "session_id": "e1", "tool_name": "Bash"])
        lonely.waitUntilExit()
        expect(lonely.terminationStatus == 0 && Date().timeIntervalSince(started) < 2, "bridge without island exits fast and clean")
        expect(lonelyOut.fileHandleForReading.readDataToEndOfFile().isEmpty, "and prints nothing")

        let server = IslandServer(path: socket)
        try! server.start()
        defer { server.stop() }
        var info = stat()
        expect(lstat(socket, &info) == 0 && (info.st_mode & 0o777) == 0o600, "socket is private")
        let store = IslandStore()
        var held: [UUID: IslandConnection] = [:]
        var received: [IslandEvent] = []
        server.onEvent = { data, connection in
            guard let event = IslandEvent(data: data) else { connection.reply(nil); return }
            received.append(event)
            switch store.apply(event).0 {
            case .close: connection.reply(nil)
            case .reply(let answer): connection.reply(answer)
            case .hold(let id): held[id] = connection
            }
        }

        // An observing event: delivered with the bridge's facts, no output.
        let (observe, observeOut) = run(["hook_event_name": "PreToolUse", "session_id": "e1", "tool_name": "Read",
                                         "tool_input": ["file_path": "/tmp/a"], "tool_response": String(repeating: "x", count: 100)])
        expect(spin { !observe.isRunning }, "observing hook returns")
        expect(observeOut.fileHandleForReading.readDataToEndOfFile().isEmpty, "observing hook prints nothing")
        expect(spin { received.count == 1 }, "event received")
        expect(received.first?.raw["_source"] as? String == "claude" && received.first?.agentPID != nil, "bridge adds its facts")
        expect(received.first?.raw["tool_response"] == nil, "tool output stripped")

        // A permission request waits for the card, then prints the answer.
        let (asking, askingOut) = run(["hook_event_name": "PermissionRequest", "session_id": "e1", "tool_name": "Bash",
                                       "tool_input": ["command": "make deploy"]])
        expect(spin { held.count == 1 }, "request held")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        expect(asking.isRunning, "bridge keeps waiting for the user")
        let (id, connection) = held.first!
        expect(connection.peerIsAlive, "waiting bridge is alive")
        connection.reply(store.resolve(id, with: .allow))
        held.removeAll()
        expect(spin { !asking.isRunning }, "bridge returns after the answer")
        let printed = askingOut.fileHandleForReading.readDataToEndOfFile()
        expect(decision(printed)?["behavior"] as? String == "allow", "bridge prints the decision")

        // The agent answered by itself: the bridge is killed and the card goes.
        let (abandoned, _) = run(["hook_event_name": "PermissionRequest", "session_id": "e1", "tool_name": "Bash",
                                  "tool_input": ["command": "sleep 1"]])
        expect(spin { held.count == 1 }, "second request held")
        abandoned.terminate()
        abandoned.waitUntilExit()
        let waiting = held.first!.value
        expect(spin { !waiting.peerIsAlive }, "killed bridge noticed")
        waiting.reply(nil)

        // A socket that is not ours is never used.
        let fake = folder.appendingPathComponent("fake.sock").path
        FileManager.default.createFile(atPath: fake, contents: Data())
        let (refused, refusedOut) = run(["hook_event_name": "PermissionRequest", "session_id": "e1"], socketPath: fake)
        refused.waitUntilExit()
        expect(refusedOut.fileHandleForReading.readDataToEndOfFile().isEmpty, "a plain file is not a socket")
    }
}
