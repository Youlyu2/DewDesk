import AppKit

/// Puts a real approval card on screen, finds the green 允许 button in a
/// capture of the panel, and clicks it with window events: the click must
/// reach the card's decision handler without DewDesk being active.
@main
enum IslandPanelTests {
    static var checks = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !value() { fatalError("FAIL: \(message)") }
    }

    static func capture(_ window: NSWindow, to url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", url.path]
        try? process.run()
        process.waitUntilExit()
    }

    /// Renders the session list and a question card to PNGs for a look.
    static func showcase(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = IslandStore()
        let home = NSHomeDirectory()
        func send(_ name: String, _ id: String, _ source: String, _ extra: [String: Any]) {
            var json: [String: Any] = ["hook_event_name": name, "session_id": id, "_source": source]
            for (k, v) in extra { json[k] = v }
            store.apply(IslandEvent(json: json)!)
        }
        let dewdesk = home + "/Documents/virtual-workplace", vine = home + "/Documents/projects"
        send("UserPromptSubmit", "a", "claude", ["cwd": dewdesk, "prompt": "给刘海岛换成 CodeIsland 的风格", "_term_bundle": "com.anthropic.claudefordesktop"])
        send("PreToolUse", "a", "claude", ["cwd": dewdesk, "tool_name": "Edit", "tool_input": ["file_path": dewdesk + "/Sources/App/IslandPanel.swift"]])
        send("UserPromptSubmit", "b", "codex", ["cwd": vine, "prompt": "跑一遍新模型的离线评估", "_term_bundle": "com.openai.codex"])
        send("Stop", "b", "codex", ["cwd": vine, "stop_hook_active": false, "last_assistant_message": "离线评估完成：覆盖 3,581,795 条，AUC 0.912，比 v2 高 1.8 个点，报告已写到 eval/report.md。"])
        send("UserPromptSubmit", "c", "claude", ["cwd": vine, "prompt": "排查推理服务内存打满", "_term_program": "iTerm.app"])
        send("Notification", "c", "claude", ["cwd": vine, "notification_type": "permission_prompt"])
        send("SessionStart", "d", "claude", ["cwd": home + "/Documents", "_term_program": "Apple_Terminal"])
        store.annotate("claude:a", branch: IslandGit.branch(at: dewdesk) ?? "")
        store.annotate("codex:b", branch: "main")
        store.annotate("claude:c", branch: "fix/oom")
        let controller = IslandPanelController()
        let model = controller.model
        model.sessions = store.orderedSessions
        model.expanded = true
        controller.show(on: NSScreen.screens.first)
        spin(1.0); controller.relayout(animated: false); spin(0.5)
        capture(controller.window, to: folder.appendingPathComponent("list.png"))
        send("PermissionRequest", "c", "claude", ["cwd": vine, "tool_name": "AskUserQuestion", "tool_input": ["questions": [[
            "question": "内存打满先从哪里查？", "header": "排查方向", "multiSelect": false,
            "options": [["label": "模型加载 (推荐)", "description": "看每次请求是否重复加载权重"],
                        ["label": "请求扇出", "description": "并发请求数是否超过实例上限"],
                        ["label": "缓存清理", "description": "LRU 缓存是否从不过期"]]]]]])
        model.sessions = store.orderedSessions
        model.requests = store.requests
        spin(1.0); controller.relayout(animated: false); spin(0.5)
        capture(controller.window, to: folder.appendingPathComponent("question.png"))
        model.requests = []
        model.expanded = false
        spin(0.5); controller.relayout(animated: false); spin(0.5)
        capture(controller.window, to: folder.appendingPathComponent("collapsed.png"))
        controller.hide()
    }

    static func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let store = IslandStore()
        let event = IslandEvent(json: ["hook_event_name": "PermissionRequest", "session_id": "panel-1", "cwd": "/tmp/panel-demo",
                                       "tool_name": "Bash", "tool_input": ["command": "make deploy"]])!
        store.apply(event)
        let controller = IslandPanelController()
        let model = controller.model
        var decisions: [IslandDecision] = []
        model.onDecide = { _, decision in decisions.append(decision) }
        model.sessions = store.orderedSessions
        model.requests = store.requests
        model.expanded = true
        controller.show(on: NSScreen.screens.first)
        spin(0.6)
        controller.relayout(animated: false)
        spin(0.4)
        let window = controller.window
        expect(window.isVisible, "panel on screen")
        let screen = window.screen ?? NSScreen.screens[0]
        expect(abs(window.frame.maxY - screen.frame.maxY) < 1, "panel hangs from the top of the screen")
        expect(window.frame.height > 150 && window.frame.height < 340, "panel fits its content (\(window.frame.height))")

        // Capture just this window and find the green button.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("island-panel-\(getpid()).png")
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", file.path]
        try! capture.run()
        capture.waitUntilExit()
        guard let image = NSImage(contentsOf: file), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            fatalError("FAIL: could not capture the panel (screen recording permission?)")
        }
        if ProcessInfo.processInfo.environment["KEEP_CAPTURE"] == nil { try? FileManager.default.removeItem(at: file) } else { print(file.path) }
        let bitmap = NSBitmapImageRep(cgImage: cg)
        var sumX = 0, sumY = 0, count = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if (0.08...0.32).contains(color.redComponent), (0.35...0.62).contains(color.greenComponent), (0.12...0.36).contains(color.blueComponent), color.greenComponent > color.redComponent + 0.15 {
                    sumX += x; sumY += y; count += 1
                }
            }
        }
        expect(count > 20, "green 允许一次 button visible (\(count) px)")
        let scaleX = CGFloat(bitmap.pixelsWide) / window.frame.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / window.frame.height
        let point = NSPoint(x: CGFloat(sumX / count) / scaleX, y: window.frame.height - CGFloat(sumY / count) / scaleY)

        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
            spin(0.05)
        }
        spin(0.3)
        expect(decisions == [.allow], "clicking 允许一次 decides allow (got \(decisions))")
        controller.hide()

        // The mascot draws each pose once into a 12x12 bitmap and reuses it,
        // instead of redrawing a vector Canvas (which held ~100 MB of GPU buffers).
        let tint = IslandStyle.source(.codex)
        let first = IslandMascot.frame(mood: .working, tint: tint, phase: 0)
        let again = IslandMascot.frame(mood: .working, tint: tint, phase: 0)
        let typing = IslandMascot.frame(mood: .working, tint: tint, phase: 1)
        expect(first != nil && first === again, "mascot frames are cached")
        expect(first?.width == 12 && first?.height == 12, "mascot frame is one bitmap pixel per art pixel")
        expect(first?.dataProvider?.data as Data? != typing?.dataProvider?.data as Data?, "working poses differ")
        if let first, let data = first.dataProvider?.data as Data? {
            // RGBA rows, top down: art row 8 (hoodie) is bitmap row 10.
            let offset = 10 * first.bytesPerRow + 5 * 4
            let rgb = [data[offset], data[offset + 1], data[offset + 2]].map(Int.init)
            expect(abs(rgb[0] - 153) <= 2 && abs(rgb[1] - 158) <= 2 && rgb[2] >= 253, "hoodie wears the agent's colour (\(rgb))")
        } else {
            expect(false, "hoodie pixel readable")
        }
        expect(IslandMascot.phase(.idle, tick: 5) == 2 && IslandMascot.phase(.attention, tick: 7) == 1
               && IslandMascot.phase(.done, tick: 3) == 0, "each mood cycles through its own poses")
        // A long AskUserQuestion (3 questions, long options) scrolls inside the
        // island instead of growing past the screen and hiding 收起 / 提交.
        let long = IslandStore()
        let detail = String(repeating: "绑定分支、部署范围和需求关联都在这里说明，选项描述会换好几行。", count: 3)
        let questions: [[String: Any]] = (1...3).map { n in
            ["question": "第 \(n) 个问题：这次改造要怎么落地，选哪一个？", "header": "问题\(n)", "multiSelect": false,
             "options": (1...4).map { ["label": "选项 \($0)", "description": detail] }]
        }
        long.apply(IslandEvent(json: ["hook_event_name": "PermissionRequest", "session_id": "panel-2", "cwd": "/tmp/panel-demo",
                                      "tool_name": "AskUserQuestion", "tool_input": ["questions": questions]])!)
        model.sessions = long.orderedSessions
        model.requests = long.requests
        model.contentHeight = 0
        model.expanded = true
        controller.show(on: NSScreen.screens.first)
        spin(0.8)
        controller.relayout(animated: false)
        spin(0.4)
        let limit = IslandPanelController.maxHeight(on: window.screen ?? NSScreen.screens[0])
        expect(window.frame.height <= limit + 0.5, "tall question card stays within \(limit) pt (\(window.frame.height))")
        expect(model.contentHeight <= limit + 0.5, "nothing is cut off: content \(model.contentHeight) ≤ \(limit)")
        expect(window.frame.height > 300, "the card still gets room (\(window.frame.height))")
        expect(abs(window.frame.maxY - (window.screen ?? NSScreen.screens[0]).frame.maxY) < 1, "tall panel still hangs from the top")
        if let folder = ProcessInfo.processInfo.environment["ISLAND_SHOWCASE"] {
            Self.capture(window, to: URL(fileURLWithPath: folder).appendingPathComponent("tall-question.png"))
        }
        controller.hide()

        if let folder = ProcessInfo.processInfo.environment["ISLAND_SHOWCASE"] { showcase(URL(fileURLWithPath: folder)) }
        print("IslandPanelTests passed \(checks) checks")
    }
}
