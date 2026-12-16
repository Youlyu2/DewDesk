import AppKit

/// 刘海岛: DewDesk's replacement for CodeIsland. Owns the socket server, the
/// session store, the panel, sounds, jumping back to a session, and the
/// hook set-up for Claude Code and Codex.
final class IslandController {
    let directory: URL
    private let preferencesURL: URL
    private(set) var preferences: IslandPreferences
    private let store: IslandStore
    private let server: IslandServer
    private let panel = IslandPanelController()
    private var connections: [UUID: IslandConnection] = [:]
    private var claudeInfo: [String: ClaudeSessionDirectory.Info] = [:]
    private let claudeDirectory = ClaudeSessionDirectory()
    private var timer: Timer?
    private var hoverWork: DispatchWorkItem?
    private var flashWork: DispatchWorkItem?
    private var hovering = false
    private var pinnedOpen = false
    /// Watches for clicks in other apps while the island is open.
    private var outsideClicks: Any?
    private var lastPrune = Date.distantPast
    private var menuItems: [NSMenuItem] = []
    private(set) var serverError: String?
    var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Lets the room react (a wave) when something needs the user.
    var onAttention: (() -> Void)?

    static let claudeSettingsURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/settings.json")
    static let codexHooksURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/hooks.json")

    init(stateDirectory: URL, socketPath: String? = nil) {
        directory = stateDirectory.appendingPathComponent("Island", isDirectory: true)
        preferencesURL = directory.appendingPathComponent("preferences.json")
        preferences = IslandPreferences.load(from: preferencesURL)
        store = IslandStore(autoApprove: Set(preferences.autoApprove))
        server = IslandServer(path: socketPath ?? IslandServer.defaultPath(stateDirectory: stateDirectory))
        let model = panel.model
        model.onDecide = { [weak self] id, decision in self?.decide(id, decision) }
        model.onOpen = { [weak self] session in self?.open(session) }
        model.onHover = { [weak self] inside in self?.hoverChanged(inside) }
        model.onCollapse = { [weak self] in self?.collapsedByUser = true; self?.collapse() }
        model.onInstall = { [weak self] in self?.installHooks(confirm: true) }
        model.onClearFinished = { [weak self] in self?.store.clearFinished(); self?.refresh() }
        model.onToggleSound = { [weak self] in self?.toggleSounds() }
        model.onEditAutoApprove = { [weak self] in self?.editAutoApprove() }
    }

    /// The installed copy of the bridge the hooks run. It lives outside the
    /// app bundle so rebuilding or moving DewDesk never breaks the hooks.
    var bridgeURL: URL { directory.appendingPathComponent("bin/\(IslandHooks.bridgeName)") }

    func start() {
        server.onEvent = { [weak self] data, connection in self?.handle(data, connection) }
        do { try server.start(); serverError = nil }
        catch { serverError = error.localizedDescription }
        refreshBridgeCopy()
        if preferences.showsIsland { panel.show(on: nil) }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
        // Scripts and shortcuts can open the island: the object is the state folder.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(toggleOpen),
            name: Notification.Name("local.dewdesk.island.open"), object: directory.deletingLastPathComponent().path,
            suspensionBehavior: .deliverImmediately)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            guard let self, self.preferences.showsIsland else { return }
            self.panel.show(on: nil)
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        // Hand every waiting request back to the agent's own prompt.
        for connection in connections.values { connection.reply(nil) }
        connections.removeAll()
        server.stop()
        panel.hide()
    }

    // MARK: Events

    private func handle(_ data: Data, _ connection: IslandConnection) {
        guard let event = IslandEvent(data: data) else { connection.reply(nil); return }
        if event.source == .claude {
            let info = claudeInfo(for: event)
            // A plugin's or script's SDK run is not the user's session.
            if info.isSDK { connection.reply(nil); return }
        }
        let before = Set(store.requests.map(\.id))
        let (outcome, signals) = store.apply(event)
        if let info = claudeInfo[event.sessionKey] {
            store.annotate(event.sessionKey, title: info.title, hostSessionID: info.hostSessionID)
        }
        if let cwd = event.cwd { lookUpBranch(cwd, for: event.sessionKey) }
        switch outcome {
        case .close: connection.reply(nil)
        case .reply(let answer): connection.reply(answer)
        case .hold(let id):
            if preferences.showsIsland && panel.isVisible {
                connections[id] = connection
            } else {
                // No island to answer on: the agent asks in its own window.
                _ = store.resolve(id, with: .passThrough)
                connection.reply(nil)
            }
        }
        // Requests the event closed (the turn stopped, the session ended).
        for id in before.subtracting(store.requests.map(\.id)) { connections.removeValue(forKey: id)?.reply(nil) }
        react(to: signals)
        refresh()
    }

    // Everything that reads a session's folders or the desktop app's files
    // runs here, never on the main thread: a folder on a hung mount (network,
    // iCloud, FUSE) can block a read for minutes. One serial queue, so a stuck
    // read holds one thread and the island simply stops learning branches.
    private let lookups = DispatchQueue(label: "dewdesk.island.lookups", qos: .utility)
    private var branches: [String: (Date, String)] = [:]
    private var branchesInFlight: Set<String> = []
    private var titlesInFlight: Set<String> = []

    /// Applies the cached branch now and refreshes it in the background at most every 30 seconds.
    private func lookUpBranch(_ cwd: String, for key: String) {
        if let cached = branches[cwd] {
            store.annotate(key, branch: cached.1)
            if Date().timeIntervalSince(cached.0) < 30 { return }
        }
        guard !branchesInFlight.contains(cwd) else { return }
        branchesInFlight.insert(cwd)
        lookups.async { [weak self] in
            let value = IslandGit.branch(at: cwd) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                self.branchesInFlight.remove(cwd)
                self.branches[cwd] = (Date(), value)
                self.store.annotate(cwd: cwd, branch: value)
                self.refresh()
            }
        }
    }

    private func claudeInfo(for event: IslandEvent) -> ClaudeSessionDirectory.Info {
        let key = event.sessionKey
        if let known = claudeInfo[key], known.hostSessionID != nil || known.isSDK { return known }
        // Claude Code's own small record in ~/.claude decides SDK runs before the event is shown.
        var info = claudeDirectory.registry(agentPID: event.agentPID, cliSessionID: event.sessionID)
        if let title = claudeInfo[key]?.title, info.title == nil { info.title = title }
        claudeInfo[key] = info
        if let host = info.hostSessionID, !titlesInFlight.contains(key) {
            titlesInFlight.insert(key)
            let directory = claudeDirectory
            lookups.async { [weak self] in
                let title = directory.desktopTitle(hostSessionID: host)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.titlesInFlight.remove(key)
                    guard let title else { return }
                    self.claudeInfo[key]?.title = title
                    self.store.annotate(key, title: title)
                    self.refresh()
                }
            }
        }
        return info
    }

    private func react(to signals: [IslandSignal]) {
        for signal in signals {
            switch signal {
            case .attention:
                play("Ping")
                onAttention?()
                if !store.requests.isEmpty { expand() }
            case .completed(let key):
                let session = store.session(key)
                if !isFrontmost(session) { play("Glass") }
                showFlash("✓ " + IslandText.line(session?.displayTitle ?? "完成", 18))
            case .failed:
                play("Basso")
            }
        }
    }

    private func isFrontmost(_ session: IslandSession?) -> Bool {
        guard let bundle = session?.termBundle else { return false }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle
    }

    private func play(_ name: String) {
        guard preferences.playsSounds else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    func decide(_ id: UUID, _ decision: IslandDecision) {
        let answer = store.resolve(id, with: decision)
        connections.removeValue(forKey: id)?.reply(answer)
        for covered in store.coveredByAlways { connections.removeValue(forKey: covered)?.reply(IslandAnswers.allow()) }
        if store.requests.isEmpty && !hovering && !pinnedOpen { collapse() }
        refresh()
    }

    private func tick() {
        // A hook that went away was answered in the agent itself, or timed out.
        for (id, connection) in connections where connection.isClosed || !connection.peerIsAlive {
            connections[id] = nil
            connection.reply(nil)
            store.cancel(id)
        }
        let now = Date()
        if now.timeIntervalSince(lastPrune) > 15 {
            lastPrune = now
            store.prune(now: now) { pid in kill(pid, 0) == 0 || errno == EPERM }
        }
        if store.requests.isEmpty && panel.model.expanded && !hovering && !pinnedOpen { collapse() }
        refresh()
    }

    private func refresh() {
        let model = panel.model
        let sessions = store.orderedSessions
        let requests = store.requests
        if model.sessions != sessions { model.sessions = sessions }
        if model.requests.map(\.id) != requests.map(\.id) { model.requests = requests }
        model.now = Date()
        model.hooksMissing = !hooksInstalled
        if model.soundsOn != preferences.playsSounds { model.soundsOn = preferences.playsSounds }
        if panel.isVisible { panel.relayout() }
        refreshMenus()
    }

    // MARK: Panel

    /// Set by 收起: the pointer is still over the bar, so wait until it leaves
    /// before hovering may open the island again.
    private var collapsedByUser = false

    private func hoverChanged(_ inside: Bool) {
        hovering = inside
        hoverWork?.cancel()
        if !inside { collapsedByUser = false }
        if inside && collapsedByUser { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if inside { self.expand() }
            else if self.store.requests.isEmpty && !self.pinnedOpen { self.collapse() }
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (inside ? 0.2 : 0.45), execute: work)
    }

    func expand() {
        guard preferences.showsIsland, !panel.model.expanded else { return }
        panel.model.expanded = true
        panel.relayout()
        watchOutsideClicks(true)
    }

    /// A click anywhere outside the open island folds it back into the bar.
    /// A pending request stays there (the orange count) until it is answered.
    private func watchOutsideClicks(_ on: Bool) {
        if let monitor = outsideClicks { NSEvent.removeMonitor(monitor); outsideClicks = nil }
        guard on else { return }
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.panel.model.expanded else { return }
            self.hoverWork?.cancel()
            self.collapse()
        }
    }

    func collapse() {
        pinnedOpen = false
        watchOutsideClicks(false)
        guard panel.model.expanded else { return }
        panel.model.expanded = false
        panel.relayout()
    }

    /// Opens the island from the menu or a shortcut and keeps it open until dismissed.
    @objc func toggleOpen() {
        if panel.model.expanded { collapse(); return }
        if !panel.isVisible { panel.show(on: nil) }
        pinnedOpen = true
        expand()
    }

    private func showFlash(_ text: String) {
        flashWork?.cancel()
        panel.model.flash = text
        let work = DispatchWorkItem { [weak self] in self?.panel.model.flash = nil }
        flashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    // MARK: Jump back

    func open(_ session: IslandSession) {
        collapse()
        if session.source == .claude, let host = session.hostSessionID,
           let url = URL(string: "claude://code/continue?session=\(host)"), openURL(url) { return }
        if session.source == .codex, session.termBundle == "com.openai.codex",
           let url = URL(string: "codex://threads/\(session.sessionID)"), openURL(url) { return }
        if let bundle = session.termBundle ?? Self.bundle(forTermProgram: session.termProgram) {
            if bundle == "com.googlecode.iterm2", let guid = session.itermSession, Self.isSafe(guid) {
                runScript("""
                tell application id "com.googlecode.iterm2"
                  activate
                  repeat with w in windows
                    repeat with t in tabs of w
                      repeat with s in sessions of t
                        if unique id of s is "\(guid)" then
                          select w
                          select t
                          select s
                          return
                        end if
                      end repeat
                    end repeat
                  end repeat
                end tell
                """)
                return
            }
            if bundle == "com.apple.Terminal", let tty = session.tty, Self.isSafe(tty) {
                runScript("""
                tell application id "com.apple.Terminal"
                  activate
                  repeat with w in windows
                    repeat with t in tabs of w
                      if tty of t is "\(tty)" then
                        set selected of t to true
                        set index of w to 1
                        return
                      end if
                    end repeat
                  end repeat
                end tell
                """)
                return
            }
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first {
                app.activate()
                return
            }
        }
        NSSound.beep()
    }

    static func bundle(forTermProgram program: String?) -> String? { IslandText.terminalBundle(forProgram: program) }

    private static func isSafe(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-/_.".unicodeScalars.contains($0) }
    }

    private func runScript(_ source: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&error)
        }
    }

    // MARK: Hooks

    private func refreshBridgeCopy() {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(IslandHooks.bridgeName)")
        guard FileManager.default.isExecutableFile(atPath: bundled.path) else { return }
        let manager = FileManager.default
        if let current = try? Data(contentsOf: bridgeURL), let fresh = try? Data(contentsOf: bundled), current == fresh { return }
        do {
            try manager.createDirectory(at: bridgeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temporary = bridgeURL.deletingLastPathComponent().appendingPathComponent(".bridge-\(UUID().uuidString)")
            try manager.copyItem(at: bundled, to: temporary)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temporary.path)
            if manager.fileExists(atPath: bridgeURL.path) {
                _ = try manager.replaceItemAt(bridgeURL, withItemAt: temporary)
            } else {
                try manager.moveItem(at: temporary, to: bridgeURL)
            }
        } catch {
            NSLog("DewDesk island: could not install the bridge: \(error.localizedDescription)")
        }
    }

    struct HookReport: Equatable {
        var claude = IslandHooks.Status()
        var codex = IslandHooks.Status()
        var codexPresent = false
    }

    func hookReport() -> HookReport {
        var report = HookReport()
        report.claude = IslandHooks.status(of: Self.readJSON(Self.claudeSettingsURL) ?? [:], bridge: bridgeURL.path, source: .claude)
        report.codexPresent = FileManager.default.fileExists(atPath: Self.codexHooksURL.deletingLastPathComponent().path)
        report.codex = IslandHooks.status(of: Self.readJSON(Self.codexHooksURL) ?? [:], bridge: bridgeURL.path, source: .codex)
        return report
    }

    private var cachedHooksInstalled: (Date, Bool)?
    var hooksInstalled: Bool {
        if let cached = cachedHooksInstalled, Date().timeIntervalSince(cached.0) < 10 { return cached.1 }
        let value = hookReport().claude.dewdesk
        cachedHooksInstalled = (Date(), value)
        return value
    }

    /// Installs DewDesk's hooks for Claude Code and Codex, takes CodeIsland's
    /// out (it answered the same requests), and quits CodeIsland so it cannot
    /// put them back. Every file is backed up first.
    func installHooks(confirm: Bool) {
        refreshBridgeCopy()
        guard FileManager.default.isExecutableFile(atPath: bridgeURL.path) else {
            alert("找不到 dewdesk-bridge", "请用 scripts/build.sh 重新构建 DewDesk 后再试。")
            return
        }
        let codeIslandRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.codeisland.app").isEmpty
        let report = hookReport()
        if confirm {
            var lines = ["会在 ~/.claude/settings.json 和 ~/.codex/hooks.json 里加入 DewDesk 的 hooks，修改前先备份；其他 hooks 保持不变。"]
            if report.claude.codeIsland || report.codex.codeIsland {
                lines.append("同时移除 CodeIsland 的 hooks：两边都等审批会让同一个请求要点两次。")
            }
            if codeIslandRunning { lines.append("CodeIsland 正在运行，会被退出（它启动时会把自己的 hooks 写回去，请把它从登录项里去掉）。") }
            lines.append("Codex 会提示有新 hook 需要确认：在 Codex 里运行 /hooks 信任一次即可。")
            let alert = NSAlert()
            alert.messageText = "让 DewDesk 接管 Claude Code / Codex 的刘海岛？"
            alert.informativeText = lines.joined(separator: "\n\n")
            alert.addButton(withTitle: "接入")
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if codeIslandRunning {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.codeisland.app").forEach { $0.terminate() }
        }
        var problems: [String] = []
        for (url, source) in [(Self.claudeSettingsURL, IslandSource.claude), (Self.codexHooksURL, .codex)] {
            if source == .codex && !report.codexPresent { continue }
            do {
                try edit(url) { settings in
                    let cleaned = IslandHooks.removing(from: settings, where: IslandHooks.isCodeIsland).settings
                    return IslandHooks.installing(into: cleaned, bridge: bridgeURL.path, source: source)
                }
            } catch {
                problems.append("\(url.path)：\(error.localizedDescription)")
            }
        }
        cachedHooksInstalled = nil
        refresh()
        if !problems.isEmpty { alert("有文件没能修改", problems.joined(separator: "\n")) }
        else if confirm { alert("已接入", "新开的 Claude Code / Codex 会话会出现在刘海岛上；已经开着的会话下一次调用 hook 时就会接上。备份在 \(backupDirectory.path)。") }
    }

    func removeHooks() {
        var problems: [String] = []
        for url in [Self.claudeSettingsURL, Self.codexHooksURL] where FileManager.default.fileExists(atPath: url.path) {
            do { try edit(url) { IslandHooks.removing(from: $0, where: IslandHooks.isDewDesk).settings } }
            catch { problems.append("\(url.path)：\(error.localizedDescription)") }
        }
        cachedHooksInstalled = nil
        refresh()
        if !problems.isEmpty { alert("有文件没能修改", problems.joined(separator: "\n")) }
    }

    var backupDirectory: URL { directory.appendingPathComponent("backups", isDirectory: true) }

    private func edit(_ url: URL, _ change: ([String: Any]) -> [String: Any]) throws {
        let manager = FileManager.default
        var settings: [String: Any] = [:]
        if manager.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            if !data.isEmpty {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw NSError(domain: "DewDeskIsland", code: 2, userInfo: [NSLocalizedDescriptionKey: "不是 JSON 对象，未修改"])
                }
                settings = object
            }
            try manager.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let name = url.deletingLastPathComponent().lastPathComponent.replacingOccurrences(of: ".", with: "")
            try data.write(to: backupDirectory.appendingPathComponent("\(name)-\(url.lastPathComponent)-\(stamp)"))
        }
        let updated = change(settings)
        let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    static func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func alert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: Preferences and menu

    private func savePreferences() {
        store.autoApprove = Set(preferences.autoApprove)
        try? preferences.save(to: preferencesURL)
        refresh()
    }

    func makeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "刘海岛", action: nil, keyEquivalent: "")
        item.submenu = NSMenu(title: "刘海岛")
        menuItems.append(item)
        rebuild(item.submenu!)
        return item
    }

    private func refreshMenus() {
        for item in menuItems { if let menu = item.submenu { rebuild(menu) } }
    }

    private var menuSignatures: [ObjectIdentifier: String] = [:]
    private func rebuild(_ menu: NSMenu) {
        let report = hookReportCached()
        let signature = "\(preferences)\(report)\(store.runningCount)\(store.attentionCount)\(serverError ?? "")"
        if menuSignatures[ObjectIdentifier(menu)] == signature { return }
        menuSignatures[ObjectIdentifier(menu)] = signature
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, state: Bool? = nil, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled && action != nil
            if let state { item.state = state ? .on : .off }
        }
        if let serverError { add("⚠️ 刘海岛没能启动：\(serverError)", nil) }
        let claude = report.claude.dewdesk ? "Claude Code ✓" : "Claude Code 未接入"
        let codex = !report.codexPresent ? "" : (report.codex.dewdesk ? " · Codex ✓" : " · Codex 未接入")
        add(claude + codex, nil)
        if report.claude.codeIsland || report.codex.codeIsland { add("CodeIsland 的 hooks 还在", nil) }
        add("\(store.runningCount) 个工作中 · \(store.attentionCount) 个等你", nil)
        menu.addItem(.separator())
        add("展开刘海岛", #selector(toggleOpen))
        add("显示刘海岛", #selector(toggleShown), state: preferences.showsIsland)
        add("提示音", #selector(toggleSounds), state: preferences.playsSounds)
        add("自动批准的工具…", #selector(editAutoApprove))
        menu.addItem(.separator())
        add(report.claude.dewdesk && !(report.claude.codeIsland || report.codex.codeIsland) && !report.claude.staleDewDesk
            ? "重新接入 Claude Code / Codex…" : "接入 Claude Code / Codex（替换 CodeIsland）…", #selector(installFromMenu))
        add("移除 DewDesk 的 hooks", #selector(removeFromMenu), enabled: report.claude.dewdesk || report.codex.dewdesk || report.claude.staleDewDesk)
        add("打开备份文件夹", #selector(openBackups))
    }

    private var reportCache: (Date, HookReport)?
    private func hookReportCached() -> HookReport {
        if let cache = reportCache, Date().timeIntervalSince(cache.0) < 10 { return cache.1 }
        let report = hookReport()
        reportCache = (Date(), report)
        return report
    }

    @objc private func toggleShown() {
        preferences.showsIsland.toggle()
        if preferences.showsIsland { panel.show(on: nil) }
        else {
            panel.hide()
            // Nobody can answer here now: give pending requests back to the agents.
            for request in store.requests { decide(request.id, .passThrough) }
        }
        savePreferences()
    }

    @objc func toggleSounds() {
        preferences.playsSounds.toggle()
        savePreferences()
    }

    @objc func editAutoApprove() {
        let alert = NSAlert()
        alert.messageText = "自动批准的工具"
        alert.informativeText = "这些工具的权限请求不弹卡片，直接允许。用逗号分隔工具名，例如 TodoWrite, EnterPlanMode。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.stringValue = preferences.autoApprove.joined(separator: ", ")
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        preferences.autoApprove = field.stringValue.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        savePreferences()
    }

    @objc private func installFromMenu() { reportCache = nil; installHooks(confirm: true); reportCache = nil; refresh() }
    @objc private func removeFromMenu() { removeHooks(); reportCache = nil; refresh() }
    @objc private func openBackups() {
        try? FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(backupDirectory)
    }
}
