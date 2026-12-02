import AppKit

private enum AppPalette {
    // The side panel's QQ palette: pale blue page, white cards, QQ blue accents.
    static let paper = NSColor(srgbRed: 0.918, green: 0.957, blue: 0.992, alpha: 1)
    static let panel = NSColor.white
    static let ink = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
    static let secondary = NSColor(srgbRed: 0.533, green: 0.533, blue: 0.533, alpha: 1)
    static let green = NSColor(srgbRed: 0.055, green: 0.545, blue: 0.878, alpha: 1)
    static let waiting = NSColor(srgbRed: 1.0, green: 0.54, blue: 0.0, alpha: 1)
    static let line = NSColor(srgbRed: 0.867, green: 0.910, blue: 0.949, alpha: 1)
}

final class ActionButton: NSButton {
    var actionHandler: (() -> Void)?
    convenience init(_ title: String, symbol: String? = nil, action: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        bezelStyle = .rounded
        font = .systemFont(ofSize: 12, weight: .medium)
        if let symbol = symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: title); imagePosition = .imageLeading }
        target = self
        self.action = #selector(invoke)
        actionHandler = action
    }
    @objc private func invoke() { actionHandler?() }
}

final class TaskStatusPopup: NSPopUpButton {
    var actionHandler: ((Int) -> Void)?
    override init(frame buttonFrame: NSRect, pullsDown flag: Bool) {
        super.init(frame: buttonFrame, pullsDown: flag)
        target = self
        action = #selector(changed)
        controlSize = .small
        font = .systemFont(ofSize: 11)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func changed() { actionHandler?(indexOfSelectedItem) }
}

final class TaskListStack: NSStackView {
    override var isFlipped: Bool { true }
}

final class WorkplaceAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let store: StateStore
    private let stateURL: URL
    private let worldStore: WorldSettingsStore
    private var notesInbox: PendingNoteInbox?
    private let notesPanel = PendingNotesPanelController()
    private let quickNoteHotKey = QuickNoteHotKey()
    private var notesError: String?
    private var notesButton: ActionButton?
    private var notesMenuItems: [NSMenuItem] = []
    /// Projects (Claude sidebar groups) replace the flat to-do list.
    /// The QQ-style tall panel that tucks itself away at a screen edge.
    private let sidePanel = SidePanelController()
    private var sidePanelMenuItems: [NSMenuItem] = []
    private let projectObserver = ProjectBoardObserver()
    private var projectSnapshot: ProjectBoardObserver.Snapshot?
    private var projectOverlay = ProjectBoardOverlay()
    private var projects: [Project] = []
    private var projectOverlayURL: URL { stateURL.deletingLastPathComponent().appendingPathComponent("project-board.json") }
    private let replyObserver = ClaudeReplyObserver()
    private let replyPanel = ReplyQueuePanelController()
    private let replyMenus = ReplyQueueMenus()
    /// Everything the scan found, ranked; nil while there is no list to show.
    private var replyItems: [ReplyItem]?
    private lazy var replyDismissals = ReplyDismissals(url: stateURL.deletingLastPathComponent()
        .appendingPathComponent("reply-dismissed.json"))
    private var replyButton: ActionButton?
    /// How a conversation link leaves the app; replaced by `checkInteraction`.
    private var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// False only in `checkInteraction`, which records panels instead of showing them.
    private var presentsWindows = true
    private var presented: [String] = []
    private let whatsNewPanel = WhatsNewPanelController()
    /// The menu bar's pointer to the update notes; hidden once they were opened.
    private var whatsNewMenuItem: NSMenuItem?
    private var replyGreeter = ReplyGreeter()
    private let projectPanel = ProjectSyncPanelController()
    private lazy var projectSync: ProjectSyncController = {
        let folder = stateURL.deletingLastPathComponent()
        let sessions = ClaudeReplyScanner { [:] }
        return ProjectSyncController(roots: {
            ProjectRoots.resolve(override: folder.appendingPathComponent("projects.json"), sessions: sessions)
        })
    }()
    private lazy var devMachines = DevMachineMonitor(configURL: stateURL.deletingLastPathComponent()
        .appendingPathComponent("machines.json"))
    private lazy var workbenchMenus = WorkbenchMenus(projects: projectSync, machines: devMachines)
    private lazy var autopilot = AutopilotController(directory: stateURL.deletingLastPathComponent()
        .appendingPathComponent("Autopilot", isDirectory: true))
    private lazy var autopilotMenus = AutopilotMenus(controller: autopilot)
    private let autopilotPanel = AutopilotPanelController()
    private var world = SceneWorld()
    private var worldSettingsError: String?
    private let sceneSettings = ScreenSceneSettingsController()
    private var displaySettingsObserver: NSObjectProtocol?
    private let launchDemo: Bool
    private let launchWallpaper: Bool
    private let launchHidden: Bool
    private let presentation = ScenePresentationController()
    private var simulator: TaskSimulator!
    private var codexSource: CodexLiveTaskSource?
    private var claudeSource: CodexLiveTaskSource?
    private var liveOrigin: WorkplaceTaskOrigin = .codex
    private var liveSource: CodexLiveTaskSource? { liveOrigin == .claude ? claudeSource : codexSource }
    private var liveAgent: String { liveOrigin.agentName }
    private var usesLiveSource = true
    private var sourcePicker: NSSegmentedControl!
    private var sourceHint: NSTextField!
    private var sourceFootnote: NSTextField!
    private var sourceMenuTitle: NSMenuItem?
    private var window: NSWindow!
    private var scene: WorkplaceSceneView!
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var modePicker: NSSegmentedControl!
    private var taskList: NSStackView!
    private var taskCount: NSTextField!
    private var activityLabel: NSTextField!
    private var syncLabel: NSTextField!
    private var demoButton: ActionButton!
    private var demoProgress: NSProgressIndicator!
    private var addButton: ActionButton!
    private var sceneContainer: NSView!
    private var sidebarContainer: NSView!
    private var taskScrollView: NSScrollView!
    private var previousTasks: [WorkplaceTask] = []
    private var previousSourceConnected: Bool?
    private var hasBuiltTasks = false
    private var lastWriteError: String?
    private var wallpaperButton: ActionButton!
    private var wallpaperMenuItems: [NSMenuItem] = []
    private var screenSaverInstallButton: ActionButton?
    private var isInstallingScreenSaver = false
    private var currentAction: SceneAction?
    private let ambientMotion = AmbientEmployeeMotion()
    private var ambientActionsEnabled = false
    private var actionButtons: [EmployeeAction: ActionButton] = [:]
    private var walkMenuItem: NSMenuItem?
    private var actionStatusLabel: NSTextField!
    private var stopActionButton: ActionButton!
    private var agentControl: AgentControlInbox?
    /// 刘海岛: approvals, questions and session status for Claude Code / Codex.
    private var island: IslandController?
    private var controlModePicker: NSSegmentedControl?
    private var gestureButtons: [NSButton] = []

    init(stateURL: URL?, launchDemo: Bool, launchWallpaper: Bool = false, launchHidden: Bool = false) {
        self.launchHidden = launchHidden
        self.stateURL = stateURL ?? StateStore.defaultURL
        store = StateStore(url: self.stateURL)
        worldStore = WorldSettingsStore(url: self.stateURL.deletingLastPathComponent().appendingPathComponent("world-settings.json"))
        self.launchDemo = launchDemo
        self.launchWallpaper = launchWallpaper
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let restored = (try? store.read()) ?? .empty()
        agentControl = AgentControlInbox(directory: stateURL.deletingLastPathComponent(),
            mode: restored.employeeControlMode ?? .automatic, timeline: restored.agentTimeline)
        notesInbox = PendingNoteInbox(store: PendingNoteStore(url: stateURL.deletingLastPathComponent()
            .appendingPathComponent("pending-notes.json")), fallback: restored.pendingNotes ?? [])
        notesError = notesInbox?.loadError
        notesPanel.onAdd = { [weak self] text in self?.addPendingNote(text) }
        notesPanel.onRemove = { [weak self] id in self?.removePendingNote(id) }
        notesPanel.onUndo = { [weak self] in self?.undoPendingNoteRemoval() }
        notesPanel.onPriority = { [weak self] id, level in self?.setPendingNotePriority(id, level) }
        projectOverlay = ProjectBoardOverlay.load(from: projectOverlayURL)
        sidePanel.onAction = { [weak self] action in self?.handleProject(action) }
        sidePanel.onOpen = { [weak self] url in if self?.openURL(url) != true { NSSound.beep() } }
        sidePanel.onShowReplies = { [weak self] in self?.openReplyQueue() }
        sidePanel.onShowAutopilot = { [weak self] in self?.openAutopilot() }
        sidePanel.onShowMain = { [weak self] in self?.openWindow() }
        sidePanel.onFullscreen = { [weak self] in self?.toggleFullScreen() }
        sidePanel.onSyncRepositories = { [weak self] in self?.projectSync.syncAll() }
        sidePanel.onFastForwardAll = { [weak self] in self?.projectSync.fastForwardAll() }
        sidePanel.onFastForward = { [weak self] checkout in self?.projectSync.fastForward(checkout) }
        sidePanel.onRevealCheckout = { checkout in
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: checkout.path, isDirectory: true)])
        }
        sidePanel.onCheckMachines = { [weak self] in self?.devMachines.checkNow() }
        sidePanel.onEditMachines = { [weak self] in self?.editMachines() }
        sidePanel.onToggleKeepAlive = { [weak self] ssh in
            guard let self, let machine = self.devMachines.machines.first(where: { $0.ssh == ssh }) else { return }
            do { try self.devMachines.setKeepAlive(machine.keepAlive != true, for: ssh); self.devMachines.checkNow() }
            catch { NSSound.beep() }
        }
        sidePanel.moreItems = { [weak self] in self?.sideMoreItems() ?? [] }
        // Clicking a monitor in the small room opens that conversation, as in the main window.
        sidePanel.sceneView.canOpenTask = { [weak self] task in self?.chatURL(for: task) != nil }
        sidePanel.sceneView.onOpenTask = { [weak self] task in self?.openChat(for: task) }
        sidePanel.onFrameChange = { [weak self] frame, _ in
            guard let self else { return }
            let open = self.sidePanel.isOpen
            self.updatePresentationPreferences {
                $0.sidePanelVisible = open
                if open { $0.sidePanelFrame = [frame.minX, frame.minY, frame.width, frame.height].map(Double.init) }
            }
            self.refreshSidePanelMenus()
        }
        projectObserver.onUpdate = { [weak self] snapshot in
            self?.projectSnapshot = snapshot
            self?.rebuildProjects()
        }
        wireWorkbench()
        world = (try? worldStore.read()) ?? restored.world ?? SceneWorld()
        establishDisplayDefaults()
        sceneSettings.onChange = { [weak self] value in self?.saveWorld(value) }
        displaySettingsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.establishDisplayDefaults()
            self.sceneSettings.update(snapshot: self.currentSnapshot)
            self.update()
        }
        var simulationSeed = restored
        // A live task must never become an editable, simulated copy after restart.
        if restored.taskOrigin?.isLive == true {
            simulationSeed = .empty()
            simulationSeed.mode = restored.mode
            simulationSeed.preferredPosture = restored.preferredPosture
        }
        simulationSeed.taskOrigin = .simulation
        simulationSeed.sourceMessage = nil
        simulationSeed.totalSessionCount = nil
        simulator = TaskSimulator(snapshot: simulationSeed)
        simulator.tick()
        usesLiveSource = !launchDemo
        liveOrigin = restored.taskOrigin == .claude ? .claude : .codex
        codexSource = CodexLiveTaskSource(snapshot: restored)
        claudeSource = CodexLiveTaskSource(snapshot: restored, observer: ClaudeSessionObserver(), origin: .claude)
        if launchDemo { simulator.setDemoRunning(true) }
        if !launchDemo { island = IslandController(stateDirectory: stateURL.deletingLastPathComponent()) }
        buildMenu()
        buildWindow()
        buildStatusItem()
        quickNoteHotKey.start { [weak self] in self?.openPendingNotes() }
        notesPanel.setQuickCaptureShortcutAvailable(quickNoteHotKey.isRegistered)
        presentation.onExitImmersive = { [weak self] in self?.openWindow() }
        presentation.canOpenTask = { [weak self] task in self?.chatURL(for: task) != nil }
        presentation.onOpenTask = { [weak self] task in self?.openChat(for: task) }
        presentation.onOpenReplies = { [weak self] in self?.openReplyQueue() }
        presentation.onWallpaperChanged = { [weak self] enabled in self?.refreshWallpaperControls(enabled: enabled) }
        ambientActionsEnabled = true
        agentControl?.onChange = { [weak self] in
            guard let self else { return }
            self.currentAction = nil
            self.update()
        }
        for source in [codexSource, claudeSource] {
            source?.onChange = { [weak self, weak source] in
                guard let self = self, self.usesLiveSource, source === self.liveSource else { return }
                self.update()
            }
        }
        update()
        if usesLiveSource { liveSource?.start() }
        syncReplyWatching()
        if !launchDemo { projectObserver.start() }
        if !launchDemo, presentationPreferences().sidePanelVisible != false { showSidePanel() }
        // The simulator's demo launch stays offline: no remote checks.
        if !launchDemo { devMachines.start(); autopilot.start() }
        island?.onAttention = { [weak self] in
            guard let self, self.currentAction == nil, self.agentControl?.mode != .agent else { return }
            self.playAction(.wave)
        }
        island?.start()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.agentControl?.poll(at: Date())
            // Notes may be added/removed by a local agent (e.g. the Lark watcher).
            if let inbox = self.notesInbox, inbox.reloadIfChanged() || inbox.loadError != nil {
                self.notesError = inbox.loadError
                // A task added or filed by another writer moves its project's visitor too.
                self.rebuildProjects()
            }
            if self.usesLiveSource { self.liveSource?.tick(at: Date()) }
            else { self.simulator.tick() }
            self.update()
        }
        RunLoop.main.add(timer!, forMode: .common)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(openWindow), name: Notification.Name("local.virtualworkplace.openWindow"), object: stateURL.path)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(peekMenu), name: Notification.Name("local.virtualworkplace.peekMenu"), object: stateURL.path, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(dockSidePanelForCheck), name: Notification.Name("local.virtualworkplace.dockSidePanel"), object: stateURL.path, suspensionBehavior: .deliverImmediately)
        // --hidden starts in the menu bar only and leaves the frontmost app alone.
        if !launchHidden { openWindow() }
        // The desktop-background choice survives restarts: an explicit
        // --wallpaper launch turns it on and is remembered like a toggle.
        if launchWallpaper { saveWallpaperPreference(true) }
        if launchWallpaper || wallpaperPreference() { presentation.setWallpaperEnabled(true) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Activation or a Dock reopen must not put the main room in front of
        // a quick capture that has already brought its editor on screen.
        if notesPanel.window?.isVisible == true { openPendingNotes() }
        else { openWindow() }
        return false
    }
    func applicationWillTerminate(_ notification: Notification) {
        quickNoteHotKey.stop()
        if let displaySettingsObserver { NotificationCenter.default.removeObserver(displaySettingsObserver) }
        sceneSettings.close()
        notesPanel.close()
        replyPanel.close()
        projectPanel.close()
        autopilotPanel.close()
        autopilot.stop()
        island?.stop()
        devMachines.stop()
        replyObserver.stop()
        projectObserver.stop()
        sidePanel.hide()
        timer?.invalidate()
        scene?.stopAnimating()
        presentation.closeAll()
        currentAction = nil
        liveSource?.stop()
        simulator?.markOffline()
        if simulator != nil {
            var final = currentSnapshot
            final.isOnline = false
            final.demoRunning = false
            final.updatedAt = Date()
            try? store.write(final)
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    private func buildMenu() {
        let mainMenu = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu()
        applicationMenu.addItem(withTitle: "关于 Dewdesk", action: #selector(showAbout), keyEquivalent: "").target = self
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "隐藏 Dewdesk", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h").target = NSApp
        applicationMenu.addItem(withTitle: "退出 Dewdesk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        applicationItem.submenu = applicationMenu
        mainMenu.addItem(applicationItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "显示")
        viewMenu.addItem(withTitle: "打开工位", action: #selector(openWindow), keyEquivalent: "1").target = self
        let inboxItem = viewMenu.addItem(withTitle: "门外待办", action: #selector(openPendingNotes), keyEquivalent: "2")
        inboxItem.target = self
        notesMenuItems.append(inboxItem)
        viewMenu.addItem(replyMenus.makeItem())
        let sideItem = viewMenu.addItem(withTitle: "竖排面板", action: #selector(toggleSidePanel), keyEquivalent: "5")
        sideItem.target = self
        sidePanelMenuItems.append(sideItem)
        viewMenu.addItem(workbenchMenus.makeProjectItem())
        viewMenu.addItem(workbenchMenus.makeMachineItem())
        viewMenu.addItem(autopilotMenus.makeItem())
        let captureItem = viewMenu.addItem(withTitle: "快速记录待办", action: #selector(openPendingNotes), keyEquivalent: "n")
        captureItem.keyEquivalentModifierMask = [.control, .option, .command]
        captureItem.target = self
        viewMenu.addItem(withTitle: "进入全屏", action: #selector(toggleFullScreen), keyEquivalent: "f").target = self
        viewMenu.addItem(withTitle: "屏幕场景与环境…", action: #selector(openSceneSettings), keyEquivalent: ",").target = self
        let wallpaperItem = viewMenu.addItem(withTitle: "设为桌面背景", action: #selector(toggleWallpaper), keyEquivalent: "")
        wallpaperItem.target = self
        wallpaperMenuItems.append(wallpaperItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(companionMenus.makeLarkItem())
        viewMenu.addItem(companionMenus.makeSleepItem())
        if let island { viewMenu.addItem(island.makeMenuItem()) }
        viewMenu.addItem(.separator())
        let walk = viewMenu.addItem(withTitle: "溜达一圈", action: #selector(takeWalk), keyEquivalent: "")
        walk.target = self
        walkMenuItem = walk
        viewMenu.addItem(withTitle: "安装系统屏保…", action: #selector(installScreenSaver), keyEquivalent: "").target = self
        viewMenu.addItem(withTitle: "打开壁纸与屏保设置", action: #selector(openScreenSaverSettings), keyEquivalent: "").target = self
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: WhatsNew.menuTitle, action: #selector(openWhatsNew), keyEquivalent: "").target = self
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)
        NSApp.mainMenu = mainMenu
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = "Dewdesk"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = AppPalette.paper
        window.appearance = NSAppearance(named: .aqua)
        window.minSize = NSSize(width: 960, height: 640)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = AppPalette.paper.cgColor
        window.contentView = root

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 10
        let title = label("Dewdesk", size: 24, weight: .semibold)
        let version = label("DEWDESK  0.11.0", size: 10, weight: .semibold, color: AppPalette.secondary)
        let titleGroup = NSStackView(views: [title, version])
        titleGroup.orientation = .vertical
        titleGroup.alignment = .leading
        titleGroup.spacing = 3
        header.addArrangedSubview(titleGroup)
        header.addArrangedSubview(spacer())
        syncLabel = label("● 本地同步", size: 11, weight: .medium, color: AppPalette.green)
        header.addArrangedSubview(syncLabel)
        let inboxButton = ActionButton("门外待办", symbol: "text.bubble") { [weak self] in self?.openPendingNotes() }
        inboxButton.toolTip = "写一条 note，来一位门外等候的访客"
        notesButton = inboxButton
        header.addArrangedSubview(inboxButton)
        let repliesButton = ActionButton("待回复", symbol: "bubble.left.and.bubble.right") { [weak self] in self?.openReplyQueue() }
        repliesButton.toolTip = "停下来等你回复的 Claude 会话"
        replyButton = repliesButton
        header.addArrangedSubview(repliesButton)
        wallpaperButton = ActionButton("桌面背景", symbol: "desktopcomputer") { [weak self] in self?.toggleWallpaper() }
        header.addArrangedSubview(wallpaperButton)
        header.addArrangedSubview(ActionButton("屏幕场景", symbol: "display.2") { [weak self] in self?.openSceneSettings() })
        let installButton = ActionButton("安装屏保", symbol: "sparkles.tv") { [weak self] in self?.installScreenSaver() }
        installButton.toolTip = "安装或更新系统屏保，然后在系统设置中选择 VirtualWorkplace"
        screenSaverInstallButton = installButton
        header.addArrangedSubview(installButton)
        header.addArrangedSubview(ActionButton("全屏", symbol: "arrow.up.left.and.arrow.down.right") { [weak self] in self?.toggleFullScreen() })

        scene = WorkplaceSceneView(frame: .zero)
        scene.canOpenTask = { [weak self] task in self?.chatURL(for: task) != nil }
        scene.onOpenTask = { [weak self] task in self?.openChat(for: task) }
        scene.onOpenReplies = { [weak self] in self?.openReplyQueue() }
        scene.wantsLayer = true
        scene.layer?.cornerRadius = 18
        scene.layer?.masksToBounds = true
        scene.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let sceneWrap = NSView()
        sceneContainer = sceneWrap
        sceneWrap.wantsLayer = true
        sceneWrap.layer?.backgroundColor = AppPalette.panel.cgColor
        sceneWrap.layer?.cornerRadius = 18
        scene.translatesAutoresizingMaskIntoConstraints = false
        sceneWrap.addSubview(scene)
        NSLayoutConstraint.activate([
            scene.leadingAnchor.constraint(equalTo: sceneWrap.leadingAnchor),
            scene.trailingAnchor.constraint(equalTo: sceneWrap.trailingAnchor),
            scene.topAnchor.constraint(equalTo: sceneWrap.topAnchor),
            scene.bottomAnchor.constraint(equalTo: sceneWrap.bottomAnchor)
        ])

        let sidebar = NSStackView()
        sidebarContainer = sidebar
        sidebar.orientation = .vertical
        sidebar.alignment = .leading
        sidebar.spacing = 12
        sidebar.edgeInsets = NSEdgeInsets(top: 20, left: 18, bottom: 18, right: 18)
        sidebar.wantsLayer = true
        sidebar.layer?.backgroundColor = AppPalette.panel.cgColor
        sidebar.layer?.cornerRadius = 18
        sidebar.widthAnchor.constraint(equalToConstant: 250).isActive = true
        let sideTitle = label("正在发生", size: 17, weight: .semibold)
        sidebar.addArrangedSubview(sideTitle)
        let sourceGroup = NSStackView()
        sourceGroup.orientation = .vertical
        sourceGroup.alignment = .leading
        sourceGroup.spacing = 6
        sourcePicker = NSSegmentedControl(labels: ["Codex", "Claude", "模拟"], trackingMode: .selectOne, target: self, action: #selector(sourceChanged))
        sourcePicker.segmentStyle = .rounded
        sourcePicker.setWidth(70, forSegment: 0)
        sourcePicker.setWidth(70, forSegment: 1)
        sourcePicker.setWidth(62, forSegment: 2)
        sourcePicker.setAccessibilityLabel("任务来源")
        sourceGroup.addArrangedSubview(sourcePicker)
        sourceHint = label("基础三屏，随任务扩展。", size: 11, color: AppPalette.secondary)
        sourceHint.maximumNumberOfLines = 2
        sourceHint.widthAnchor.constraint(equalToConstant: 212).isActive = true
        sourceGroup.addArrangedSubview(sourceHint)
        sidebar.addArrangedSubview(sourceGroup)
        let separator = NSBox()
        separator.boxType = .separator
        separator.widthAnchor.constraint(equalToConstant: 210).isActive = true
        sidebar.addArrangedSubview(separator)
        let countRow = NSStackView()
        countRow.orientation = .horizontal
        taskCount = label("会话  0 / 6", size: 11, weight: .medium, color: AppPalette.secondary)
        countRow.addArrangedSubview(taskCount)
        countRow.addArrangedSubview(spacer())
        addButton = ActionButton("添加", symbol: "plus") { [weak self] in self?.mutate { $0.addTask() } }
        addButton.controlSize = .small
        countRow.addArrangedSubview(addButton)
        countRow.widthAnchor.constraint(equalToConstant: 212).isActive = true
        sidebar.addArrangedSubview(countRow)
        taskList = TaskListStack()
        taskList.orientation = .vertical
        taskList.alignment = .leading
        taskList.spacing = 12
        let taskScroll = NSScrollView()
        taskScrollView = taskScroll
        taskScroll.drawsBackground = false
        taskScroll.hasVerticalScroller = true
        taskScroll.autohidesScrollers = true
        taskScroll.borderType = .noBorder
        taskScroll.documentView = taskList
        taskScroll.widthAnchor.constraint(equalToConstant: 214).isActive = true
        taskScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        taskScroll.setContentHuggingPriority(.init(1), for: .vertical)
        taskList.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            taskList.leadingAnchor.constraint(equalTo: taskScroll.contentView.leadingAnchor),
            taskList.topAnchor.constraint(equalTo: taskScroll.contentView.topAnchor),
            taskList.widthAnchor.constraint(equalTo: taskScroll.contentView.widthAnchor)
        ])
        sidebar.addArrangedSubview(taskScroll)
        let actions = NSStackView()
        actions.orientation = .vertical
        actions.alignment = .leading
        actions.spacing = 5
        let control = NSSegmentedControl(labels: ["自动演出", "Agent 接管"], trackingMode: .selectOne,
            target: self, action: #selector(controlModeChanged(_:)))
        control.segmentStyle = .rounded
        control.setAccessibilityLabel("人物控制模式")
        control.identifier = NSUserInterfaceItemIdentifier("employee-control-mode")
        control.toolTip = "Agent 通过本地接口控制关节和表情；任务状态照常同步"
        control.widthAnchor.constraint(equalToConstant: 212).isActive = true
        actions.addArrangedSubview(control)
        controlModePicker = control
        // The coffee / stretch / wave / cat buttons were removed: the character
        // plays these on its own and waves when a conversation needs you.
        let actionStatus = NSStackView()
        actionStatus.orientation = .horizontal
        actionStatus.alignment = .centerY
        actionStatus.spacing = 6
        actionStatus.widthAnchor.constraint(equalToConstant: 212).isActive = true
        actionStatus.heightAnchor.constraint(equalToConstant: 18).isActive = true
        actionStatusLabel = label("自动模式下偶尔起身溜达", size: 10, color: AppPalette.secondary)
        actionStatusLabel.lineBreakMode = .byTruncatingTail
        actionStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        actionStatus.addArrangedSubview(actionStatusLabel)
        actionStatus.addArrangedSubview(spacer())
        stopActionButton = ActionButton("结束") { [weak self] in self?.finishAction() }
        stopActionButton.bezelStyle = .inline
        stopActionButton.isBordered = false
        stopActionButton.controlSize = .small
        stopActionButton.font = .systemFont(ofSize: 10)
        stopActionButton.setAccessibilityLabel("结束动作")
        stopActionButton.widthAnchor.constraint(equalToConstant: 34).isActive = true
        actionStatus.addArrangedSubview(stopActionButton)
        actions.addArrangedSubview(actionStatus)
        sidebar.addArrangedSubview(actions)
        activityLabel = label("准备开工", size: 12, weight: .medium, color: AppPalette.green)
        sidebar.addArrangedSubview(activityLabel)
        sourceFootnote = label("本机与开发机 · 只读同步\n关闭窗口后，菜单栏继续运行", size: 10, color: AppPalette.secondary)
        sourceFootnote.maximumNumberOfLines = 2
        sidebar.addArrangedSubview(sourceFootnote)

        let content = NSStackView(views: [sceneWrap, sidebar])
        content.orientation = .horizontal
        content.alignment = .height
        content.spacing = 14

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 14
        modePicker = NSSegmentedControl(labels: ["自动", "坐着打工", "摸鱼", "站着打工"], trackingMode: .selectOne, target: self, action: #selector(modeChanged))
        modePicker.segmentStyle = .rounded
        modePicker.controlSize = .large
        modePicker.font = .systemFont(ofSize: 12, weight: .medium)
        for index in 0..<4 { modePicker.setWidth(index == 0 ? 58 : 90, forSegment: index) }
        footer.addArrangedSubview(modePicker)
        footer.addArrangedSubview(spacer())
        demoProgress = NSProgressIndicator()
        demoProgress.style = .bar
        demoProgress.isIndeterminate = false
        demoProgress.minValue = 0
        demoProgress.maxValue = 1
        demoProgress.widthAnchor.constraint(equalToConstant: 90).isActive = true
        demoProgress.isHidden = true
        footer.addArrangedSubview(demoProgress)
        demoButton = ActionButton("播放一分钟演示", symbol: "play.fill") { [weak self] in
            self?.toggleDemo()
        }
        footer.addArrangedSubview(demoButton)

        for view in [header, content, footer] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 42),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 26),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            header.heightAnchor.constraint(equalToConstant: 56),
            content.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 18),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            content.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -16),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 26),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            footer.heightAnchor.constraint(equalToConstant: 42)
        ])
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "Dewdesk")
        let menu = NSMenu()
        sourceMenuTitle = menu.addItem(withTitle: "Dewdesk · Codex 实时", action: nil, keyEquivalent: "")
        let news = menu.addItem(withTitle: "🆕 \(WhatsNew.menuTitle)", action: #selector(openWhatsNew), keyEquivalent: "")
        news.target = self
        news.isHidden = (presentationPreferences().whatsNewSeen ?? 0) >= WhatsNew.revision
        whatsNewMenuItem = news
        menu.addItem(.separator())
        let open = menu.addItem(withTitle: "打开工位", action: #selector(openWindow), keyEquivalent: "")
        open.target = self
        let inboxItem = menu.addItem(withTitle: "门外待办", action: #selector(openPendingNotes), keyEquivalent: "")
        inboxItem.keyEquivalent = "n"
        inboxItem.keyEquivalentModifierMask = [.control, .option, .command]
        inboxItem.target = self
        notesMenuItems.append(inboxItem)
        menu.addItem(replyMenus.makeItem())
        let sideItem = menu.addItem(withTitle: "竖排面板", action: #selector(toggleSidePanel), keyEquivalent: "")
        sideItem.target = self
        sidePanelMenuItems.append(sideItem)
        menu.addItem(workbenchMenus.makeProjectItem())
        menu.addItem(workbenchMenus.makeMachineItem())
        menu.addItem(autopilotMenus.makeItem())
        let demo = menu.addItem(withTitle: "播放 / 停止演示", action: #selector(toggleDemo), keyEquivalent: "")
        demo.target = self
        menu.addItem(withTitle: "使用 Codex 实时任务", action: #selector(useLiveTasks), keyEquivalent: "").target = self
        menu.addItem(withTitle: "使用 Claude 实时任务", action: #selector(useClaudeTasks), keyEquivalent: "").target = self
        menu.addItem(withTitle: "屏幕场景与环境…", action: #selector(openSceneSettings), keyEquivalent: "").target = self
        let settings = menu.addItem(withTitle: "壁纸与屏保设置", action: #selector(openScreenSaverSettings), keyEquivalent: "")
        settings.target = self
        let immersive = menu.addItem(withTitle: "进入沉浸全屏", action: #selector(toggleFullScreen), keyEquivalent: "")
        immersive.target = self
        let wallpaper = menu.addItem(withTitle: "设为桌面背景", action: #selector(toggleWallpaper), keyEquivalent: "")
        wallpaper.target = self
        wallpaperMenuItems.append(wallpaper)
        menu.addItem(.separator())
        menu.addItem(companionMenus.makeLarkItem())
        menu.addItem(companionMenus.makeSleepItem())
        if let island { menu.addItem(island.makeMenuItem()) }
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 Dewdesk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        statusItem.menu = menu
    }

    private var currentSnapshot: SceneSnapshot {
        var snapshot = usesLiveSource ? (liveSource?.snapshot ?? .empty()) : simulator.snapshot
        snapshot.action = currentAction.flatMap { $0.isActive(at: Date()) ? $0 : nil }
        snapshot.world = world
        // One visitor per project once projects are known; the plain list before that.
        snapshot.pendingNotes = projects.isEmpty ? (notesInbox?.notes ?? []) : ProjectBoard.visitors(projects)
        snapshot.replyQueue = watchesReplies && replyItems != nil
            ? Array(visibleReplies.prefix(ReplyItem.maximumItems)) : nil
        snapshot.employeeControlMode = agentControl?.mode
        snapshot.agentTimeline = agentControl?.timeline
        return snapshot
    }

    private func showSidePanel() {
        let saved = presentationPreferences().sidePanelFrame.flatMap { values -> CGRect? in
            guard values.count == 4, values.allSatisfy(\.isFinite) else { return nil }
            return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        sidePanel.show(frame: saved)
        sidePanel.update(projects: projects)
        updatePresentationPreferences { $0.sidePanelVisible = true }
        refreshSidePanelMenus()
    }

    @objc private func toggleSidePanel() {
        if sidePanel.isOpen {
            sidePanel.hide()
            updatePresentationPreferences { $0.sidePanelVisible = false }
            refreshSidePanelMenus()
        } else { showSidePanel() }
    }

    private func refreshSidePanelMenus() {
        for item in sidePanelMenuItems { item.state = sidePanel.isOpen ? .on : .off }
    }

    /// Every to-do entry point (button, menus, the quick-capture shortcut)
    /// now opens the side panel, with its new-task field ready.
    @objc private func openPendingNotes() {
        rebuildProjects()
        guard presentsWindows else { presented.append("project-board"); return }
        if !sidePanel.isOpen { showSidePanel() }
        NSApp.activate(ignoringOtherApps: true)
        sidePanel.focusInput(project: nil)
    }

    /// Recomputes the projects from the last Claude reading, today's tasks and
    /// the 自主工作 board, and retires tasks whose conversation has started.
    private func rebuildProjects(at now: Date = Date()) {
        guard let snapshot = projectSnapshot else { return }
        let groups = snapshot.groups ?? ClaudeSidebarGroups()
        let claimed = projectOverlay.claimStarts(records: snapshot.records, filed: Set(groups.assignments.keys), now: now)
        if ProjectBoard.pruneSynced(&projectOverlay, groups: groups) { try? projectOverlay.save(to: projectOverlayURL) }
        if !claimed.isEmpty {
            try? projectOverlay.save(to: projectOverlayURL)
            // The task stays the person's; it now follows the conversation working on it.
            for match in claimed { if let note = match.start.note { try? notesInbox?.setSession(id: note, to: match.session) } }
        }
        syncAutopilotMarks()
        let pilot = autopilot.board.tasks.map {
            ProjectAutopilotTask(id: $0.id, title: $0.title, status: $0.status, statusLabel: $0.statusLabel,
                                 project: $0.project, parentSession: $0.parentSession, summary: $0.summary, report: $0.report,
                                 pendingConfirmation: $0.pending.first.map { ($0.id, $0.summary) })
        }
        var next = ProjectBoard.build(groups: groups, overlay: projectOverlay, records: snapshot.records, live: snapshot.live,
                                      replies: snapshot.replies, notes: notesInbox?.notes ?? [], autopilot: pilot, now: now)
        // A task that clearly belongs somewhere is filed there, once.
        let filing = ProjectBoard.autoFiling(next, overlay: projectOverlay)
        if !filing.isEmpty {
            for (note, project) in filing { try? notesInbox?.setProject(id: note, to: project) }
            projectOverlay.autoFiled = (projectOverlay.autoFiled ?? []) + filing.map(\.0)
            try? projectOverlay.save(to: projectOverlayURL)
            next = ProjectBoard.build(groups: groups, overlay: projectOverlay, records: snapshot.records, live: snapshot.live,
                                      replies: snapshot.replies, notes: notesInbox?.notes ?? [], autopilot: pilot, now: now)
        }
        sidePanel.update(projects: next)
        offerTodosToAutopilot(next)
        guard next != projects || !claimed.isEmpty else { return }
        projects = next
        update()
    }

    /// A task carries the 自主工作 mark exactly while an open task on its board
    /// stands for it: set when the board takes it, cleared when that task is
    /// accepted, removed or given back.
    private func syncAutopilotMarks() {
        guard let inbox = notesInbox else { return }
        let change = AutopilotIntake.markers(notes: inbox.notes.map { ($0.id, $0.session) }, board: autopilot.board)
        for id in change.mark { try? inbox.setSession(id: id, to: AutopilotIntake.marker) }
        for id in change.clear { try? inbox.setSession(id: id, to: nil) }
    }

    /// With 自动接手待办 on, the tasks filed under a project whose folder is a
    /// repository go to the 自主工作 board by themselves, best first. The
    /// controller only acts when there is room and something it has not seen.
    private func offerTodosToAutopilot(_ projects: [Project]) {
        guard autopilot.board.enabled, autopilot.board.autoIntake, let notes = notesInbox?.notes, !notes.isEmpty else { return }
        let starting = Set(projectOverlay.starts.compactMap(\.note))
        let filed = Dictionary(projects.filter { !$0.isUnfiled }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let todos = PendingNote.ranked(notes).compactMap { note -> AutopilotIntake.Todo? in
            guard let id = note.project, let project = filed[id], !starting.contains(note.id) else { return nil }
            return AutopilotIntake.Todo(id: note.id, text: note.text, priority: note.priorityLevel, project: id,
                                        folder: project.folder, parentSession: project.coordinator?.id, session: note.session)
        }
        autopilot.intake(todos, checkouts: projectSync.repositories.flatMap(\.checkouts).map(\.path))
    }

    private func handleProject(_ action: ProjectAction) {
        let project = { (id: String) in self.projects.first { $0.id == id } }
        do {
            switch action {
            case .open(let url):
                // A 自主工作 report is a Markdown file: read it in a viewer, not whatever IDE owns .md.
                if url.isFileURL, url.pathExtension.lowercased() == "md", presentsWindows,
                   let viewer = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
                    NSWorkspace.shared.open([url], withApplicationAt: viewer, configuration: NSWorkspace.OpenConfiguration())
                } else if !openURL(url) { NSSound.beep() }
            case .start(let noteID, let projectID):
                guard let target = project(projectID), let note = notesInbox?.notes.first(where: { $0.id == noteID }),
                      let link = ProjectBoard.startLink(task: note.text, project: target) else { NSSound.beep(); return }
                projectOverlay.starts.append(.init(note: noteID, project: projectID, folder: target.folder, at: Date()))
                try projectOverlay.save(to: projectOverlayURL)
                _ = openURL(link)
                sidePanel.say("已在 Claude 里打开新会话、填好了任务；按发送后这条待办会跟着那个会话走，做完了你自己点「完成」才会收起。")
            case .newCoordinator(let projectID):
                guard let target = project(projectID), let link = ProjectBoard.coordinatorLink(for: target) else { NSSound.beep(); return }
                projectOverlay.starts.append(.init(note: nil, project: projectID, folder: target.folder, at: Date(), coordinator: true))
                try projectOverlay.save(to: projectOverlayURL)
                _ = openURL(link)
                sidePanel.say("已在 Claude 里打开统筹会话的草稿；发送后它会成为「\(target.name)」的统筹。")
            case .setCoordinator(let projectID, let session):
                projectOverlay.coordinators[projectID] = session
                try projectOverlay.save(to: projectOverlayURL)
            case .file(let entryID, let isNote, let projectID):
                if isNote {
                    try notesInbox?.setProject(id: entryID, to: projectID)
                    projectOverlay.autoFiled = (projectOverlay.autoFiled ?? []) + [entryID]
                    try projectOverlay.save(to: projectOverlayURL)
                }
                else if let projectID { projectOverlay.sessionProjects[entryID] = projectID; try projectOverlay.save(to: projectOverlayURL) }
                if !isNote, let projectID {
                    // Keep the Claude sidebar in step: hand the move to Claude straight away.
                    rebuildProjects()
                    if let target = project(projectID), let link = ProjectBoard.sidebarSyncLink(for: target, sessions: target.unsynced) {
                        _ = openURL(link)
                        sidePanel.say("已归到「\(target.name)」。Claude 里打开了一个同步会话，按发送就会把侧边栏也改过来。")
                    }
                }
            case .done(let noteID):
                try notesInbox?.remove(id: noteID)
            case .add(let text, let projectID):
                try notesInbox?.add(text, project: projectID)
                if projectID == nil, let note = notesInbox?.notes.last {
                    // rebuildProjects files it where its words fit best, if one project clearly does.
                    rebuildProjects()
                    if let filed = notesInbox?.notes.first(where: { $0.id == note.id })?.project {
                        sidePanel.say("已加到「\(project(filed)?.name ?? "")」，不对可以点「归到…」改。")
                    }
                }
            case .pilot(let taskID, let action):
                guard let task = autopilot.board.tasks.first(where: { $0.id == taskID }) else { return }
                autopilot.act(action, on: task)
            case .pilotDecide(let taskID, let confirmationID, let approve):
                guard let task = autopilot.board.tasks.first(where: { $0.id == taskID }),
                      let confirmation = task.confirmations.first(where: { $0.id == confirmationID }) else { return }
                autopilot.decide(confirmation, of: task, approve: approve)
            case .pilotBoard:
                openAutopilot()
            case .syncSidebar(let projectID):
                guard let target = project(projectID),
                      let link = ProjectBoard.sidebarSyncLink(for: target, sessions: target.unsynced) else { return }
                _ = openURL(link)
                sidePanel.say("Claude 里打开了一个同步会话，按发送后侧边栏会跟上，几秒内这里的提示会消失。")
            case .delegate(let noteID, let projectID):
                guard let target = project(projectID), let note = notesInbox?.notes.first(where: { $0.id == noteID }) else { return }
                let repositories = projectSync.repositories.flatMap(\.checkouts).map(\.path)
                guard let folder = target.folder, let repository = repositories.first(where: { $0 == folder || $0.hasPrefix(folder + "/") })
                        ?? (FileManager.default.fileExists(atPath: folder + "/.git") ? folder : nil) else {
                    sidePanel.say("这个方向的工作目录不是 git 仓库，没法自动交给自主工作；请在「自主工作」面板里选仓库添加。", error: true)
                    openAutopilot(); return
                }
                let lines = note.text.split(separator: "\n", maxSplits: 1).map(String.init)
                autopilot.addTask(title: String((lines.first ?? note.text).prefix(120)), repository: repository,
                                  detail: lines.count > 1 ? lines[1] : "", project: projectID, parentSession: target.coordinator?.id,
                                  sourceNote: noteID)
                // Your task stays on the list, marked as handed over.
                try notesInbox?.setSession(id: noteID, to: "autopilot")
                sidePanel.say("已交给自主工作（仓库 \(URL(fileURLWithPath: repository).lastPathComponent)），挂在「\(target.name)」下面。")
            }
        } catch {
            sidePanel.say(error.localizedDescription, error: true)
        }
        rebuildProjects()
        update()
    }

    private func addPendingNote(_ text: String) {
        guard let notesInbox else { return }
        do {
            try notesInbox.add(text)
            notesError = nil
            notesPanel.didAddNote()
        } catch { notesError = error.localizedDescription }
        update()
    }

    /// The reply list follows the Claude source: with Codex or the simulator
    /// selected, Claude's conversations are not read at all.
    private var watchesReplies: Bool { usesLiveSource && liveOrigin == .claude }

    private var visibleReplies: [ReplyItem] {
        guard watchesReplies else { return [] }
        return (replyItems ?? []).filter { !replyDismissals.hides($0) }
    }

    private var replyUnavailable: String? {
        if !watchesReplies { return "切到「Claude 实时任务」后，这里列出等你回复的会话" }
        return replyItems == nil ? "没有找到 Claude 桌面版的会话记录" : nil
    }

    private func syncReplyWatching() {
        if watchesReplies { replyObserver.start() }
        else { replyObserver.stop(); replyItems = nil; replyGreeter.reset() }
    }

    /// Connects the reply list, the projects and the development machines to
    /// their panels and menus. Shared by a normal launch and `checkInteraction`.
    private func wireWorkbench() {
        replyPanel.onOpen = { [weak self] item in self?.openReply(item) }
        replyPanel.onDismiss = { [weak self] item in self?.dismissReply(item) }
        replyPanel.onRestore = { [weak self] in self?.restoreDismissedReplies() }
        replyMenus.items = { [weak self] in self?.visibleReplies ?? [] }
        replyMenus.unavailable = { [weak self] in self?.replyUnavailable }
        replyMenus.onOpen = { [weak self] item in self?.openReply(item) }
        replyMenus.onShowPanel = { [weak self] in self?.openReplyQueue() }
        replyObserver.onUpdate = { [weak self] items in
            guard let self, self.watchesReplies else { return }
            self.replyItems = items
            if let items { self.replyDismissals.prune(to: items) }
            self.greetNewReplies()
            self.update()
        }
        projectSync.onChange = { [weak self] in self?.refreshWorkbench() }
        devMachines.onChange = { [weak self] in self?.refreshWorkbench() }
        projectPanel.onSync = { [weak self] in self?.projectSync.syncAll() }
        projectPanel.onFastForward = { [weak self] checkout in self?.projectSync.fastForward(checkout) }
        projectPanel.onFastForwardAll = { [weak self] in self?.projectSync.fastForwardAll() }
        projectPanel.onReveal = { checkout in
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: checkout.path, isDirectory: true)])
        }
        workbenchMenus.onShowProjects = { [weak self] in self?.openProjects() }
        workbenchMenus.onEditMachines = { [weak self] in self?.editMachines() }
        autopilot.onChange = { [weak self] in self?.refreshAutopilot() }
        autopilotMenus.onShowBoard = { [weak self] in self?.openAutopilot() }
        autopilotMenus.onOpenReports = { [weak self] in
            guard let self else { return }
            try? FileManager.default.createDirectory(at: self.autopilot.reportsURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(self.autopilot.reportsURL)
        }
        autopilotPanel.repositories = { [weak self] in
            self?.projectSync.repositories.flatMap(\.checkouts).map(\.path) ?? []
        }
        autopilotPanel.onToggle = { [weak self] in self?.autopilot.setEnabled($0) }
        autopilotPanel.onThreshold = { [weak self] in self?.autopilot.setThreshold($0) }
        autopilotPanel.onAutoIntake = { [weak self] in self?.autopilot.setAutoIntake($0) }
        autopilotPanel.onAdd = { [weak self] in self?.autopilot.addTask(title: $0, repository: $1, detail: $2) }
        autopilotPanel.onAction = { [weak self] in self?.autopilot.act($0, on: $1) }
        autopilotPanel.onNote = { [weak self] in self?.autopilot.note($0, on: $1) }
        autopilotPanel.onDecide = { [weak self] in self?.autopilot.decide($0, of: $1, approve: $2) }
        autopilotPanel.onOpen = { NSWorkspace.shared.open($0) }
    }

    private func refreshAutopilot() {
        autopilotMenus.refresh()
        autopilotPanel.update(board: autopilot.board, message: autopilot.message)
        rebuildProjects()
    }

    @objc private func openAutopilot() {
        projectSync.refresh(maximumAge: 300)
        autopilot.refresh()
        refreshAutopilot()
        if presentsWindows { autopilotPanel.show() } else { presented.append("autopilot") }
    }

    /// The character waves when a conversation newly starts waiting for an
    /// answer. Conversations already waiting at launch, finished turns and
    /// ignored ones do not count, and neither does anything under Agent control.
    private func greetNewReplies(at now: Date = Date()) {
        guard replyItems != nil else { replyGreeter.reset(); return }
        let busy = currentAction != nil || agentControl?.mode == .agent
        if replyGreeter.shouldGreet(visibleReplies, busy: busy, at: now) { playAction(.wave) }
    }

    private func refreshWorkbench() {
        workbenchMenus.refresh()
        let activity = ProjectSyncPanelController.activityText(projectSync.activity)
        sidePanel.update(repositories: projectSync.repositories,
                         status: [activity ?? projectSync.message, projectSync.headline].compactMap { $0 }.joined(separator: "\n"),
                         busy: projectSync.isBusy)
        sidePanel.update(machines: devMachines.machines, health: devMachines.health, checking: devMachines.isChecking,
                         note: devMachines.configError)
        projectPanel.update(repositories: projectSync.repositories, headline: projectSync.headline,
                            activity: projectSync.activity, message: projectSync.message)
    }

    /// Diagnostic for `scripts/diagnose-side-panel.sh`: docks the side panel at the right edge.
    @objc private func dockSidePanelForCheck() {
        if !sidePanel.isOpen { showSidePanel() }
        sidePanel.moveToEdge(.right)
    }

    /// Diagnostic for `scripts/diagnose-menu.sh`: drops the menu bar menu open
    /// for a moment so that it can be photographed, then closes it again.
    @objc private func peekMenu() {
        guard let button = statusItem?.button, let menu = statusItem.menu else { return }
        let closer = Timer(timeInterval: 2.5, repeats: false) { _ in menu.cancelTracking() }
        RunLoop.main.add(closer, forMode: .common)
        button.performClick(nil)
    }

    /// Opening the notes once retires the menu bar's pointer to them, and the
    /// character says hello.
    @objc private func openWhatsNew() {
        if presentsWindows { whatsNewPanel.show() } else { presented.append("whats-new") }
        updatePresentationPreferences { $0.whatsNewSeen = WhatsNew.revision }
        whatsNewMenuItem?.isHidden = true
        if currentAction == nil { playAction(.wave) }
    }

    /// 仓库 lives on the side panel now.
    @objc private func openProjects() {
        projectSync.refresh(maximumAge: 60)
        refreshWorkbench()
        guard presentsWindows else { presented.append("projects"); return }
        openSidePanel(on: .repos)
    }

    private func openSidePanel(on tab: SidePanelTab) {
        if !sidePanel.isOpen { showSidePanel() }
        sidePanel.reveal()
        sidePanel.select(tab)
        NSApp.activate(ignoringOtherApps: true)
        sidePanel.window?.makeKeyAndOrderFront(nil)
    }

    /// Menus built once and reused, so opening 更多 again does not pile up copies.
    private var sideMenus: [String: NSMenu] = [:]
    private func sideMenu(_ key: String, _ make: () -> NSMenuItem?) -> NSMenu? {
        if let menu = sideMenus[key] { return menu }
        let menu = make()?.submenu
        sideMenus[key] = menu
        return menu
    }

    /// Everything that used to need the main window or the menu bar, on the 更多 page.
    private func sideMoreItems() -> [SideMoreItem] {
        let source = NSMenu()
        for (title, selector, on) in [("Codex 实时任务", #selector(useLiveTasks), usesLiveSource && liveOrigin == .codex),
                                      ("Claude 实时任务", #selector(useClaudeTasks), usesLiveSource && liveOrigin == .claude),
                                      ("模拟演示", #selector(toggleDemo), !usesLiveSource)] {
            let item = source.addItem(withTitle: title, action: selector, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
        }
        let sourceName = usesLiveSource ? (liveOrigin == .claude ? "Claude 实时" : "Codex 实时") : "模拟演示"
        var items = [
            SideMoreItem(id: "source", title: "工位显示哪些会话", subtitle: sourceName, symbol: "rectangle.3.group", menu: source),
            SideMoreItem(id: "lark", title: "飞书待办监听", subtitle: "开关、判断模型、每日上限", symbol: "paperplane.fill",
                         menu: sideMenu("lark") { companionMenus.makeLarkItem() }),
            SideMoreItem(id: "sleep", title: "电脑休眠", subtitle: "插电保持唤醒、用电池闲置后睡眠", symbol: "moon.fill",
                         menu: sideMenu("sleep") { companionMenus.makeSleepItem() }),
            SideMoreItem(id: "autopilot", title: "自主工作", subtitle: autopilot.board.menuTitle, symbol: "sparkles",
                         menu: sideMenu("autopilot") { autopilotMenus.makeItem() })
        ]
        if let island, let menu = sideMenu("island", { island.makeMenuItem() }) {
            items.append(SideMoreItem(id: "island", title: "刘海岛", subtitle: "审批和会话浮在刘海下面", symbol: "capsule.fill", menu: menu))
        }
        items += [
            SideMoreItem(id: "scene", title: "屏幕场景与环境…", subtitle: "天气、昼夜、每块屏幕的背景", symbol: "cloud.sun.fill",
                         action: { [weak self] in self?.openSceneSettings() }),
            SideMoreItem(id: "wallpaper", title: "桌面背景", subtitle: wallpaperPreference() ? "已开启" : "已关闭", symbol: "photo.fill",
                         action: { [weak self] in self?.toggleWallpaper(); self?.sidePanel.select(.more) }),
            SideMoreItem(id: "saver", title: "安装系统屏保…", subtitle: "锁屏时也能看到工位", symbol: "tv.fill",
                         action: { [weak self] in self?.installScreenSaver() }),
            SideMoreItem(id: "fullscreen", title: "沉浸全屏", subtitle: "Esc 返回", symbol: "arrow.up.left.and.arrow.down.right",
                         action: { [weak self] in self?.toggleFullScreen() }),
            SideMoreItem(id: "main", title: "打开工位主窗口", subtitle: "大场景、人物控制", symbol: "desktopcomputer",
                         action: { [weak self] in self?.openWindow() }),
            SideMoreItem(id: "news", title: WhatsNew.menuTitle.replacingOccurrences(of: "…", with: ""), subtitle: nil, symbol: "sparkle",
                         action: { [weak self] in self?.openWhatsNew() }),
            SideMoreItem(id: "quit", title: "退出 Dewdesk", subtitle: nil, symbol: "power", action: { NSApp.terminate(nil) })
        ]
        return items
    }

    private func editMachines() {
        do { try devMachines.ensureConfigFile() } catch { NSSound.beep(); return }
        if !NSWorkspace.shared.open(devMachines.configURL) {
            NSWorkspace.shared.activateFileViewerSelecting([devMachines.configURL])
        }
    }

    /// 待回复 lives on the side panel's 消息 page now.
    @objc private func openReplyQueue() {
        refreshReplyControls()
        guard presentsWindows else { presented.append("replies"); return }
        openSidePanel(on: .messages)
    }

    private func openReply(_ item: ReplyItem) {
        guard let url = item.link, openURL(url) else { NSSound.beep(); return }
    }

    private func dismissReply(_ item: ReplyItem) {
        do { try replyDismissals.dismiss(item) } catch { NSSound.beep() }
        update()
    }

    private func restoreDismissedReplies() {
        do { try replyDismissals.restoreAll() } catch { NSSound.beep() }
        update()
    }

    private func refreshReplyControls() {
        let visible = visibleReplies
        let waiting = ReplyQueueMenus.waiting(in: visible)
        replyButton?.title = "待回复 \(waiting)"
        replyButton?.toolTip = replyUnavailable ?? ReplyQueuePanelController.summary(for: visible)
        replyMenus.refreshTitles()
        // The menu bar icon carries the number of conversations waiting.
        let badge = waiting > 0 ? " \(waiting)" : ""
        if let button = statusItem?.button, button.title != badge {
            button.title = badge
            button.imagePosition = waiting > 0 ? .imageLeading : .imageOnly
        }
        let hidden = (replyItems ?? []).filter { replyDismissals.hides($0) }.count
        replyPanel.update(items: visible, unavailable: replyUnavailable, hidden: watchesReplies ? hidden : 0)
    }

    /// Only live sessions have a conversation to open; simulated tasks do not.
    private func chatURL(for task: WorkplaceTask) -> URL? {
        usesLiveSource ? liveSource?.chatLink(for: task.id) : nil
    }

    private func openChat(for task: WorkplaceTask) {
        guard let url = chatURL(for: task), openURL(url) else { NSSound.beep(); return }
    }

    private func removePendingNote(_ id: String) {
        guard let notesInbox else { return }
        do { try notesInbox.remove(id: id); notesError = nil }
        catch { notesError = error.localizedDescription }
        update()
    }

    private func setPendingNotePriority(_ id: String, _ level: Int) {
        guard let notesInbox else { return }
        do { try notesInbox.setPriority(id: id, to: level); notesError = nil }
        catch { notesError = error.localizedDescription }
        update()
    }

    private func undoPendingNoteRemoval() {
        guard let notesInbox else { return }
        do { try notesInbox.undoRemoval(); notesError = nil }
        catch { notesError = error.localizedDescription }
        update()
    }

    /// Save defaults once for each physical display. Focus, unplugging and later
    /// changes to the menu-bar screen must not silently replace a user's choices.
    private func establishDisplayDefaults() {
        world = worldWithDisplayDefaults(world)
        do { try worldStore.write(world); worldSettingsError = nil; sceneSettings.clearSaveError() }
        catch {
            worldSettingsError = error.localizedDescription
            sceneSettings.showSaveError(error.localizedDescription)
        }
    }

    private func worldWithDisplayDefaults(_ value: SceneWorld) -> SceneWorld {
        let displays = DisplaySceneRouting.descriptors()
        let connected = Set(displays.map(\.id))
        var next = value
        for context in SceneDisplayContext.allCases {
            var choices = next.displayScenes(for: context)
            for display in displays where choices[display.id] == nil {
                if choices.count >= 32,
                   let unused = choices.keys.sorted().first(where: { !connected.contains($0) }) {
                    choices.removeValue(forKey: unused)
                }
                guard choices.count < 32 else { continue }
                choices[display.id] = DisplaySceneRouting.background(for: display, among: displays,
                                                                    world: value, context: context)
            }
            next.setDisplayScenes(choices, for: context)
        }
        return next
    }

    private func saveWorld(_ value: SceneWorld) {
        let next = worldWithDisplayDefaults(value)
        do {
            try worldStore.write(next)
            world = next
            worldSettingsError = nil
            sceneSettings.clearSaveError()
            sceneSettings.update(snapshot: currentSnapshot)
            update()
        } catch {
            worldSettingsError = error.localizedDescription
            sceneSettings.update(snapshot: currentSnapshot)
            sceneSettings.showSaveError(error.localizedDescription)
        }
    }

    @objc private func openSceneSettings() {
        sceneSettings.show(snapshot: currentSnapshot)
        if let worldSettingsError { sceneSettings.showSaveError(worldSettingsError) }
    }

    private func update(persist: Bool = true) {
        if let action = currentAction, !action.isActive(at: Date()) { currentAction = nil }
        if ambientActionsEnabled, persist, agentControl?.mode != .agent {
            let now = Date()
            if let action = ambientMotion.poll(snapshot: currentSnapshot, currentAction: currentAction,
                                               reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                                               at: now) { currentAction = action }
        }
        let snapshot = currentSnapshot
        scene.snapshot = snapshot
        presentation.update(snapshot)
        sidePanel.updateScene(snapshot)
        sceneSettings.update(snapshot: snapshot)
        // Recent conversations waiting for you plus tasks not started, as on the side panel.
        let pendingCount = projects.isEmpty ? (snapshot.pendingNotes?.count ?? 0)
            : SidePanelContent.build(projects: projects).waitingCount + projects.reduce(0) { $0 + $1.todo }
        let theme = world.theme
        let underwater = theme == .underwater
        let notesTitle = "项目"
        notesButton?.title = "\(notesTitle) \(pendingCount)" + (notesError == nil ? "" : " !")
        notesButton?.toolTip = notesError ?? (quickNoteHotKey.isRegistered
            ? "\(QuickNoteHotKey.displayShortcut) 快速记录 · ⌘↩ 添加访客"
            : "全局快捷键被占用或无法注册；请用 ⌘2 打开待办，⌘↩ 添加")
        for item in notesMenuItems { item.title = "\(notesTitle)（\(pendingCount)）" }
        notesPanel.update(snapshot: snapshot, error: notesError, canUndo: notesInbox?.canUndo ?? false)
        refreshReplyControls()
        let modes = modeChoices
        if modePicker.segmentCount != modes.count { modePicker.segmentCount = modes.count }
        for (index, mode) in modes.enumerated() where modePicker.label(forSegment: index) != mode.1 {
            modePicker.setLabel(mode.1, forSegment: index)
            modePicker.setWidth(!underwater && index == 0 ? 58 : 90, forSegment: index)
        }
        modePicker.selectedSegment = modes.firstIndex { $0.0 == snapshot.mode } ?? 0
        for (action, button) in actionButtons {
            let title = theme.title(for: action)
            guard button.title != title else { continue }
            button.title = title
            button.setAccessibilityLabel(title)
            button.toolTip = "播放\(title)动作，结束后恢复原状态"
            if action == .coffee || action == .playWithCat {
                let symbol = underwater ? (action == .coffee ? "bubbles.and.sparkles.fill" : "heart.fill")
                    : (action == .coffee ? "cup.and.saucer.fill" : "cat.fill")
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            }
        }
        walkMenuItem?.title = theme.title(for: EmployeeAction.walk)
        sourcePicker.selectedSegment = usesLiveSource ? (liveOrigin == .claude ? 1 : 0) : 2
        let demoHint = underwater ? "任务会显示在水中的潜水艇上。\n模拟任务仅用于查看效果。"
            : "基础三屏，随任务扩展。\n模拟任务仅用于查看效果。"
        sourceHint.stringValue = usesLiveSource ? (liveSource?.connectionMessage ?? "正在连接 \(liveAgent)…") : demoHint
        sourceHint.toolTip = sourceHint.stringValue
        sourceFootnote.stringValue = usesLiveSource ? "\(liveOrigin == .claude ? "本机 Claude Code" : "本机与开发机") · 只读同步\n关闭窗口后，菜单栏继续运行" : "模拟任务 · 无需联网\n关闭窗口后，菜单栏继续运行"
        sourceMenuTitle?.title = usesLiveSource ? "Dewdesk · \(liveAgent) 实时" : "Dewdesk · 模拟任务"
        if usesLiveSource {
            let total = liveSource?.totalSessionCount ?? snapshot.tasks.count
            taskCount.stringValue = total > snapshot.tasks.count ? "会话  \(snapshot.tasks.count) / \(total) · 显示前六" : "\(liveAgent)  \(total) 个会话"
            taskCount.toolTip = underwater ? "按真实会话同步，最多同时显示六艘任务潜水艇。"
                : "按真实会话同步；最多同时显示六块任务屏。"
        } else {
            taskCount.stringValue = "会话  \(snapshot.tasks.count) / 6"
            taskCount.toolTip = nil
        }
        addButton.isHidden = usesLiveSource
        addButton.isEnabled = !usesLiveSource && snapshot.tasks.count < 6
        demoButton.title = usesLiveSource ? "查看模拟演示" : snapshot.demoRunning ? "停止演示" : "播放一分钟演示"
        demoButton.image = NSImage(systemSymbolName: snapshot.demoRunning ? "stop.fill" : "play.fill", accessibilityDescription: demoButton.title)
        demoProgress.isHidden = usesLiveSource || !snapshot.demoRunning
        demoProgress.doubleValue = usesLiveSource ? 0 : simulator.demoProgress
        let agentOwned = agentControl?.mode == .agent
        controlModePicker?.selectedSegment = agentOwned ? 1 : 0
        gestureButtons.forEach { $0.isEnabled = !agentOwned }
        modePicker.isEnabled = !agentOwned
        actionStatusLabel.stringValue = agentOwned ? "Agent 接管 · 本地关节与表情控制"
            : snapshot.action.map { "正在\(theme.title(for: $0.kind))" }
            ?? (underwater ? "当前状态 · \(modes[modePicker.selectedSegment].1)" : "自动模式下偶尔起身溜达")
        actionStatusLabel.toolTip = agentOwned ? agentControl?.lastError ?? "Agent 可控制关节、朝向与表情；切回自动演出可立即收回控制。" : nil
        actionStatusLabel.textColor = snapshot.action == nil ? AppPalette.secondary : AppPalette.green
        stopActionButton.isHidden = snapshot.action == nil
        switch snapshot.resolvedActivity() {
        case .working: activityLabel.stringValue = "● 分身正在替你打工"; activityLabel.textColor = AppPalette.green
        case .waiting: activityLabel.stringValue = "◷ 等你回来处理一下"; activityLabel.textColor = AppPalette.waiting
        case .resting: activityLabel.stringValue = underwater ? "◌ 正在浅海潜水" : "☕ 现在是摸鱼时间"; activityLabel.textColor = AppPalette.secondary
        case .offline: activityLabel.stringValue = underwater ? "○ 任务同步已暂停" : "○ 工位暂时离线"; activityLabel.textColor = AppPalette.secondary
        }
        if agentOwned {
            activityLabel.stringValue = "● 人物由本地 Agent 控制"
            activityLabel.textColor = AppPalette.green
        }
        modePicker.toolTip = agentOwned ? "切回自动演出后，可继续选择工作姿势。" : nil
        // Progress changes every second; rebuilding controls would dismiss a
        // status menu while the user is choosing an item.
        let connected = usesLiveSource ? liveSource?.isConnected : nil
        let taskControlsChanged = connected != previousSourceConnected || snapshot.tasks.count != previousTasks.count || zip(snapshot.tasks, previousTasks).contains {
            $0.id != $1.id || $0.title != $1.title || $0.status != $1.status || $0.slot != $1.slot
                || $0.hostID != $1.hostID || $0.hostName != $1.hostName
                || $0.executionDetails?.phase != $1.executionDetails?.phase
                || $0.executionDetails?.toolName != $1.executionDetails?.toolName
                || $0.executionDetails?.latestUpdate != $1.executionDetails?.latestUpdate
                || $0.startedAt != $1.startedAt
        }
        if !hasBuiltTasks || taskControlsChanged {
            rebuildTasks(snapshot.tasks)
            previousTasks = snapshot.tasks
            previousSourceConnected = connected
            hasBuiltTasks = true
        }
        syncLabel.stringValue = usesLiveSource ? ((liveSource?.isConnected ?? false) ? "● \(liveAgent) 实时" : "○ \(liveAgent) 未连接") : "● 模拟任务"
        syncLabel.textColor = usesLiveSource && !(liveSource?.isConnected ?? false) ? AppPalette.secondary : AppPalette.green
        syncLabel.toolTip = (usesLiveSource ? "\(liveSource?.connectionMessage ?? "正在连接")\n" : "") + "状态文件：\(stateURL.path)"
        guard persist else { return }
        do {
            try store.write(snapshot)
            lastWriteError = nil
        } catch {
            lastWriteError = error.localizedDescription
            syncLabel.stringValue = "⚠ 同步失败"
            syncLabel.textColor = .systemOrange
            syncLabel.toolTip = error.localizedDescription
        }
    }

    /// Exercises the production view hierarchy without ordering a window on screen,
    /// starting the simulator timer, touching the state file, or creating a status item.
    func renderInterface(output: URL?, size: NSSize, taskCount: Int, mode: EmployeeMode,
                         action: EmployeeAction? = nil, actionTime: TimeInterval = 0,
                         theme: WorkplaceTheme = .cabin, agentPose: AgentPose? = nil) throws -> String {
        world.theme = theme
        usesLiveSource = false
        if let agentPose {
            agentControl = AgentControlInbox(directory: FileManager.default.temporaryDirectory.appendingPathComponent("Agent-Preview-\(UUID().uuidString)"),
                mode: .agent, timeline: AgentTimeline(startedAt: Date(), frames: [AgentKeyframe(time: 0, pose: agentPose)]))
        }
        simulator = TaskSimulator()
        for _ in 0..<min(6, max(0, taskCount)) { simulator.addTask() }
        simulator.setMode(mode)
        if let action {
            currentAction = SceneAction(kind: action, startedAt: Date().addingTimeInterval(-max(0, actionTime)))
        }
        buildWindow()
        window.setContentSize(size)
        update(persist: false)
        guard let root = window.contentView else { throw layoutError("Missing content view") }
        root.layoutSubtreeIfNeeded()
        taskList.layoutSubtreeIfNeeded()
        root.layoutSubtreeIfNeeded()
        let sceneFrame = sceneContainer.convert(sceneContainer.bounds, to: root)
        let sidebarFrame = sidebarContainer.convert(sidebarContainer.bounds, to: root)
        guard sceneFrame.width > 300, sceneFrame.height > 200,
              sidebarFrame.width > 200, sidebarFrame.height > 200 else {
            throw layoutError("Non-positive or collapsed scene/sidebar: \(sceneFrame), \(sidebarFrame)")
        }
        guard !sceneFrame.intersects(sidebarFrame) else { throw layoutError("Scene overlaps sidebar") }
        guard taskScrollView.bounds.height >= 79, taskScrollView.hasVerticalScroller,
              taskList.arrangedSubviews.count == taskCount || taskCount == 0 else {
            throw layoutError("Task list is not scrollable or lost rows")
        }
        if taskList.frame.height > taskScrollView.contentView.bounds.height,
           let last = taskList.arrangedSubviews.last {
            let bottom = taskList.frame.height - taskScrollView.contentView.bounds.height
            taskScrollView.contentView.scroll(to: NSPoint(x: 0, y: bottom))
            let lastFrame = last.convert(last.bounds, to: taskScrollView.contentView)
            guard taskScrollView.contentView.bounds.intersects(lastFrame) else {
                throw layoutError("The final task cannot be reached by scrolling")
            }
            taskScrollView.contentView.scroll(to: .zero)
        }
        for view in [sceneContainer!, sidebarContainer!, modePicker!, demoButton!, notesButton!] {
            let frame = view.convert(view.bounds, to: root)
            guard root.bounds.insetBy(dx: -1, dy: -1).contains(frame) else {
                throw layoutError("A control extends outside content: \(frame), root: \(root.bounds)")
            }
        }
        if let output = output {
            guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else {
                throw layoutError("Cannot allocate interface image")
            }
            root.cacheDisplay(in: root.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                throw layoutError("Cannot encode interface image")
            }
            try data.write(to: output, options: .atomic)
        }
        let report = "PASS \(Int(size.width))×\(Int(size.height)): scene \(Int(sceneFrame.width))×\(Int(sceneFrame.height)), sidebar \(Int(sidebarFrame.width))×\(Int(sidebarFrame.height)), task viewport \(Int(taskScrollView.bounds.height)), document \(Int(taskList.frame.height)), \(taskCount) tasks"
        window.delegate = nil
        window.close()
        return report
    }

    /// Regression host for `--check-interaction`: builds the real menus, window
    /// and panels without showing them and presses their real controls, the way
    /// a person would. Conversation links are captured instead of opened; the
    /// state folder, the project and the machine list are the caller's fixtures.
    func checkInteraction() throws -> String {
        var checks = 0, opened: [URL] = []
        func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
            checks += 1
            if !value() { throw layoutError("Interaction check failed: \(message)") }
        }
        func view<T: NSView>(_ identifier: String, in root: NSView?) -> T? {
            guard let root else { return nil }
            if root.identifier?.rawValue == identifier, let match = root as? T { return match }
            for child in root.subviews { if let match: T = view(identifier, in: child) { return match } }
            return nil
        }
        func item(_ prefix: String, in menu: NSMenu?) -> NSMenuItem? {
            for entry in menu?.items ?? [] {
                if entry.title.hasPrefix(prefix) { return entry }
                if let match = item(prefix, in: entry.submenu) { return match }
            }
            return nil
        }
        func choose(_ prefix: String, in menu: NSMenu?) throws {
            guard let menu, let index = menu.items.firstIndex(where: { $0.title.hasPrefix(prefix) && $0.isEnabled }) else {
                throw layoutError("Interaction check failed: no enabled menu item \"\(prefix)\" in \(menu?.items.map(\.title) ?? [])")
            }
            menu.performActionForItem(at: index)
        }
        /// Confirms that a click at the button's centre would land on this very
        /// button (nothing overlaps or clips it), then presses it. AppKit
        /// buttons decide a real release from the live cursor position, which a
        /// check must not move, so the press itself goes through `performClick`.
        func press(_ button: NSButton?) throws {
            guard let button, let window = button.window else { throw layoutError("Interaction check failed: a button to press is missing") }
            window.contentView?.layoutSubtreeIfNeeded()
            let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            guard window.contentView?.hitTest(center) === button, button.isEnabled, !button.isHiddenOrHasHiddenAncestor else {
                throw layoutError("Interaction check failed: \(button.identifier?.rawValue ?? "button") is not what a click at its centre would hit")
            }
            button.performClick(nil)
        }
        func settle(_ what: String, _ done: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(90)
            repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } while !done() && Date() < deadline
            if !done() { throw layoutError("Interaction check failed: timed out waiting for \(what)") }
        }
        openURL = { opened.append($0); return true }
        presentsWindows = false
        usesLiveSource = true
        liveOrigin = .claude
        simulator = TaskSimulator()
        buildMenu()
        buildWindow()
        buildStatusItem()
        wireWorkbench()

        // The update notes: offered in the menu bar until opened once.
        try expect(whatsNewMenuItem?.isHidden == false, "a fresh install points at the update notes")
        try choose("🆕", in: statusItem.menu)
        try expect(presented == ["whats-new"] && whatsNewMenuItem?.isHidden == true && currentAction?.kind == .wave
                   && presentationPreferences().whatsNewSeen == WhatsNew.revision, "opening them waves once and retires the pointer for good")
        try choose(WhatsNew.menuTitle, in: item("显示", in: NSApp.mainMenu)?.submenu ?? NSApp.mainMenu?.items.last?.submenu)
        try expect(presented == ["whats-new", "whats-new"], "they stay reachable from the main menu")
        presented.removeAll()
        currentAction = nil

        // Reply list: the header button, the menu bar badge, both menus and the panel.
        let now = Date()
        func reply(_ suffix: String, _ kind: ReplyItem.Kind, ago: TimeInterval) -> ReplyItem {
            ReplyItem(id: "local_check-\(suffix)", title: "自检会话 \(suffix)", kind: kind, ask: "要继续吗？",
                      since: now.addingTimeInterval(-ago), turn: "turn-\(suffix)")
        }
        let first = reply("a", .blocked, ago: 3600), second = reply("b", .question, ago: 7200)
        replyItems = ReplyItem.ranked([first, second, reply("c", .finished, ago: 600), reply("d", .blocked, ago: 9 * 86_400)])
        update(persist: false)
        try expect(replyButton?.title == "待回复 2" && statusItem.button?.title == " 2", "the header button and the menu bar badge count current conversations")
        for (name, menu) in [("menu bar", statusItem.menu), ("main", NSApp.mainMenu)] {
            guard let root = item("待回复（2）", in: menu), let submenu = root.submenu else {
                throw layoutError("Interaction check failed: no reply submenu in the \(name) menu")
            }
            replyMenus.menuNeedsUpdate(submenu)
            opened.removeAll()
            try choose("卡住等你 · 自检会话 a", in: submenu)
            try expect(opened == [first.link!], "choosing a conversation in the \(name) menu opens exactly that conversation")
            try choose("打开待回复清单", in: submenu)
        }
        try expect(presented == ["replies", "replies"], "both menus can bring up the list")
        scene.onOpenReplies?()
        try expect(presented.count == 3, "so can the room's reply screen")
        let replyRoot = replyPanel.window?.contentView
        opened.removeAll()
        try press(view("reply-open:\(second.id)", in: replyRoot))
        try expect(opened == [second.link!], "the panel's open button is where a click lands and opens its own conversation")
        try press(view("reply-dismiss:\(first.id)", in: replyRoot))
        try expect(replyButton?.title == "待回复 1" && statusItem.button?.title == " 1"
                   && (view("reply-row:\(first.id)", in: replyRoot) as NSView?) == nil, "ignoring a row removes it everywhere")
        let dismissed = stateURL.deletingLastPathComponent().appendingPathComponent("reply-dismissed.json")
        try expect(FileManager.default.fileExists(atPath: dismissed.path), "and is remembered in the state folder")
        (view("reply-restore", in: replyRoot) as NSButton?)?.performClick(nil)
        try expect(replyButton?.title == "待回复 2" && (view("reply-row:\(first.id)", in: replyRoot) as NSView?) != nil, "restoring brings it back")

        // Projects: scan on opening the menu, fetch from the menu, fast-forward from the panel.
        guard let projectRoot = statusItem.menu?.items.first(where: { $0.title.hasPrefix("仓库") && $0.submenu != nil }),
              let projectMenu = projectRoot.submenu else {
            throw layoutError("Interaction check failed: no project submenu")
        }
        workbenchMenus.menuNeedsUpdate(projectMenu)
        try settle("the first project scan") { !self.projectSync.isBusy && self.projectSync.checkoutCount > 0 }
        try expect(projectSync.behindCount == 0 && projectRoot.title == "仓库", "before a fetch the fixture looks level")
        try choose("同步全部", in: projectMenu)
        try settle("the fetch") { !self.projectSync.isBusy }
        try expect(projectSync.behindCount == 1 && projectRoot.title == "仓库（1 个落后）", "fetching from the menu reveals the commit the remote gained")
        guard let behind = projectSync.repositories.flatMap(\.checkouts).first(where: \.canFastForward) else {
            throw layoutError("Interaction check failed: the fixture checkout cannot fast-forward")
        }
        try choose("打开仓库清单", in: projectMenu)
        try expect(presented.last == "projects", "the project list opens from the menu")
        let projectPanelRoot = projectPanel.window?.contentView
        guard let forward: NSButton = view("project-forward:\(behind.path)", in: projectPanelRoot) else {
            throw layoutError("Interaction check failed: the panel offers no fast-forward for \(behind.name)")
        }
        try press(forward)
        try settle("the fast-forward") { !self.projectSync.isBusy }
        try expect(projectSync.behindCount == 0 && projectSync.message?.contains("已快进") == true && projectRoot.title == "仓库",
                   "pressing the panel's fast-forward button moves the clean branch to its upstream")
        try expect((view("project-forward:\(behind.path)", in: projectPanelRoot) as NSButton?) == nil, "and the button is gone afterwards")

        // Development machines: check now and the keep-alive switch.
        guard let machineRoot = item("开发机", in: statusItem.menu), let machineMenu = machineRoot.submenu else {
            throw layoutError("Interaction check failed: no machine submenu")
        }
        devMachines.reload()
        workbenchMenus.menuNeedsUpdate(machineMenu)
        try choose("立即检查", in: machineMenu)
        try settle("the machine check") { !self.devMachines.isChecking && !self.devMachines.health.isEmpty }
        try expect(machineMenu.items.first?.title.hasPrefix("🔴 自检机器 · 连不上") == true && machineRoot.title == "开发机（1 台有问题）",
                   "a machine that cannot be reached turns red in the menu: \(machineMenu.items.first?.title ?? "-")")
        try choose("     没有会话时自动拉起一个", in: machineMenu)
        try settle("the check after switching keep-alive on") { !self.devMachines.isChecking }
        try expect(devMachines.machines.first?.keepAlive == true && item("     没有会话时自动拉起一个", in: machineMenu)?.state == .on,
                   "the keep-alive switch is saved and shown")
        try choose("     没有会话时自动拉起一个", in: machineMenu)
        try settle("the check after switching keep-alive off") { !self.devMachines.isChecking }
        try expect(devMachines.machines.first?.keepAlive == nil, "and switches off again")
        statusItem.map { NSStatusBar.system.removeStatusItem($0) }
        return "PASS: \(checks) interaction checks through the app's real menus, buttons and panels"
    }

    private func layoutError(_ message: String) -> NSError {
        NSError(domain: "VirtualWorkplace.Layout", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func rebuildTasks(_ tasks: [WorkplaceTask]) {
        let scrollOrigin = taskScrollView.contentView.bounds.origin
        defer {
            taskList.layoutSubtreeIfNeeded()
            taskScrollView.layoutSubtreeIfNeeded()
            let clip = taskScrollView.contentView
            let maxY = max(0, taskList.frame.height - clip.bounds.height)
            clip.scroll(to: NSPoint(x: scrollOrigin.x, y: min(maxY, max(0, scrollOrigin.y))))
            taskScrollView.reflectScrolledClipView(clip)
        }
        for child in taskList.arrangedSubviews { taskList.removeArrangedSubview(child); child.removeFromSuperview() }
        if tasks.isEmpty {
            let emptyText = usesLiveSource ? ((liveSource?.isConnected ?? false) ? "当前没有运行中的会话。\n\(liveAgent) 开始工作后会自动出现。" : "正在等候 \(liveAgent) 状态。\n连接后会自动显示真实任务。") : "工位很安静。\n添加任务，在屏幕上查看进展。"
            let empty = label(emptyText, size: 11, color: AppPalette.secondary)
            empty.maximumNumberOfLines = 3
            empty.widthAnchor.constraint(equalToConstant: 210).isActive = true
            taskList.addArrangedSubview(empty)
            return
        }
        let statuses: [TaskStatus] = [.running, .waiting, .completed, .failed]
        for task in tasks.sorted(by: { $0.slot < $1.slot }) {
            let block = NSStackView()
            block.orientation = .vertical
            block.alignment = .leading
            block.spacing = 4
            let header = NSStackView()
            header.orientation = .horizontal
            header.spacing = 4
            header.widthAnchor.constraint(equalToConstant: 212).isActive = true
            let title = label(String(format: "%02d", task.slot + 1) + "  " + task.title, size: 11, weight: .medium)
            title.lineBreakMode = .byTruncatingTail
            title.toolTip = usesLiveSource ? "\(task.title)\n来源：\(task.sourceLabel)" : task.title
            header.addArrangedSubview(title)
            header.addArrangedSubview(spacer())
            if chatURL(for: task) != nil {
                let open = ActionButton("", symbol: "arrow.up.forward.app") { [weak self] in self?.openChat(for: task) }
                open.bezelStyle = .inline
                open.isBordered = false
                open.toolTip = "在 \(liveAgent) 里打开这个会话；点场景里它的屏幕也一样"
                open.setAccessibilityLabel("打开会话：\(task.title)")
                open.widthAnchor.constraint(equalToConstant: 20).isActive = true
                header.addArrangedSubview(open)
            }
            if !usesLiveSource {
                let close = ActionButton("", symbol: "xmark") { [weak self] in self?.mutate { $0.removeTask(id: task.id) } }
                close.bezelStyle = .inline
                close.isBordered = false
                close.toolTip = "关闭会话；基础屏恢复概览，扩展屏收起"
                close.setAccessibilityLabel("关闭会话：\(task.title)")
                close.widthAnchor.constraint(equalToConstant: 20).isActive = true
                header.addArrangedSubview(close)
            }
            block.addArrangedSubview(header)
            if usesLiveSource {
                let prefixes: [TaskStatus: String] = [.running: "● ", .waiting: "◷ ", .completed: "✓ ", .failed: "! "]
                let connected = liveSource?.isConnected ?? false
                let text = connected ? (prefixes[task.status] ?? "") + task.activityTitle + " · " + task.sourceLabel : "○ 状态未知 · 已断开"
                let color = !connected || task.status == .idle ? AppPalette.secondary : task.status == .waiting ? AppPalette.waiting : task.status == .failed ? NSColor.systemOrange : AppPalette.green
                let status = label(text, size: 11, color: color)
                status.lineBreakMode = .byTruncatingTail
                status.widthAnchor.constraint(equalToConstant: 212).isActive = true
                status.toolTip = "来源：\(task.sourceLabel)\n真实状态由 \(liveAgent) 同步，在 \(liveAgent) 会话中处理。"
                block.addArrangedSubview(status)
                if connected, let details = task.executionDetails {
                    if task.status == .running, details.phase == .tool, let tool = details.toolName {
                        let toolLabel = label("工具 · \(tool)", size: 10, color: AppPalette.green)
                        toolLabel.lineBreakMode = .byTruncatingTail
                        toolLabel.widthAnchor.constraint(equalToConstant: 212).isActive = true
                        toolLabel.toolTip = tool
                        block.addArrangedSubview(toolLabel)
                    }
                    if let latest = details.latestUpdate, !latest.isEmpty {
                        let recent = NSTextField(wrappingLabelWithString: "最近更新：\(latest)")
                        recent.font = .systemFont(ofSize: 10)
                        recent.textColor = AppPalette.secondary
                        recent.maximumNumberOfLines = 2
                        recent.lineBreakMode = .byWordWrapping
                        recent.widthAnchor.constraint(equalToConstant: 212).isActive = true
                        recent.toolTip = latest
                        block.addArrangedSubview(recent)
                    }
                }
                taskList.addArrangedSubview(block)
                continue
            }
            let popup = TaskStatusPopup(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: ["● 工作中", "◷ 等待确认", "✓ 已完成", "! 出错"])
            popup.selectItem(at: statuses.firstIndex(of: task.status) ?? 0)
            popup.widthAnchor.constraint(equalToConstant: 212).isActive = true
            popup.actionHandler = { [weak self] index in
                guard statuses.indices.contains(index) else { return }
                self?.mutate { $0.setTaskStatus(id: task.id, status: statuses[index]) }
            }
            block.addArrangedSubview(popup)
            taskList.addArrangedSubview(block)
        }
    }

    private func mutate(_ action: (TaskSimulator) -> Void) {
        guard !usesLiveSource else { return }
        if simulator.snapshot.demoRunning { simulator.setDemoRunning(false) }
        action(simulator)
        update()
    }

    @objc private func controlModeChanged(_ sender: NSSegmentedControl) {
        guard (0...1).contains(sender.selectedSegment) else { return }
        agentControl?.setMode(sender.selectedSegment == 1 ? .agent : .automatic)
    }

    private func playAction(_ kind: EmployeeAction) {
        guard agentControl?.mode != .agent else { return }
        ambientMotion.postpone(at: Date())
        currentAction = SceneAction(kind: kind, startedAt: Date())
        update()
    }

    @objc private func takeWalk() { playAction(.walk) }

    private func finishAction() {
        ambientMotion.postpone(at: Date())
        currentAction = nil
        update()
    }

    private var modeChoices: [(EmployeeMode, String)] {
        if world.theme == .underwater { return [(.sitting, "漂浮"), (.standing, "巡游"), (.slacking, "划水")] }
        return [(.automatic, "自动"), (.sitting, "坐着打工"), (.slacking, "摸鱼"), (.standing, "站着打工")]
    }

    @objc private func modeChanged() {
        guard agentControl?.mode != .agent else { return }
        let modes = modeChoices
        guard modes.indices.contains(modePicker.selectedSegment) else { return }
        currentAction = nil
        ambientMotion.reset()
        let mode = modes[modePicker.selectedSegment].0
        if usesLiveSource { liveSource?.setMode(mode, at: Date()); update() }
        else { mutate { $0.setMode(mode) } }
    }

    @objc private func sourceChanged() {
        let segment = sourcePicker.selectedSegment
        if segment == 2 { selectSource(live: false) }
        else { selectSource(live: true, origin: segment == 1 ? .claude : .codex) }
    }
    @objc private func useLiveTasks() { selectSource(live: true, origin: .codex) }
    @objc private func useClaudeTasks() { selectSource(live: true, origin: .claude) }

    private func selectSource(live: Bool, origin: WorkplaceTaskOrigin? = nil) {
        let target = origin ?? liveOrigin
        guard live != usesLiveSource || (live && target != liveOrigin) else { return }
        let preferences = currentSnapshot
        simulator.setDemoRunning(false)
        // Only one live observer runs at a time.
        if usesLiveSource { liveSource?.stop() }
        usesLiveSource = live
        liveOrigin = target
        hasBuiltTasks = false
        syncReplyWatching()
        if live {
            if preferences.mode == .automatic {
                liveSource?.setMode(preferences.preferredPosture == .standing ? .standing : .sitting, at: Date())
            }
            liveSource?.setMode(preferences.mode, at: Date())
            liveSource?.start()
        } else {
            if preferences.mode == .automatic {
                simulator.setMode(preferences.preferredPosture == .standing ? .standing : .sitting)
            }
            simulator.setMode(preferences.mode)
            simulator.tick()
        }
        update()
    }

    @objc private func toggleDemo() {
        if usesLiveSource { selectSource(live: false) }
        simulator.setDemoRunning(!simulator.snapshot.demoRunning)
        update()
    }
    @objc private func toggleFullScreen() {
        if presentation.immersiveEnabled { presentation.hideImmersive(returnToControls: true) }
        else {
            presentation.showImmersive(on: window.screen)
            window.orderOut(nil)
            scene.stopAnimating()
        }
    }
    @objc private func toggleWallpaper() {
        presentation.setWallpaperEnabled(!presentation.wallpaperEnabled)
        // Only explicit user choices are saved; quitting (which tears the
        // desktop windows down) must not erase the preference.
        saveWallpaperPreference(presentation.wallpaperEnabled)
    }

    private struct PresentationPreferences: Codable {
        var wallpaperEnabled = false
        var keepAwake: KeepAwake.Mode?
        var batterySleepMinutes: Int?
        /// The revision of the update notes the person has opened.
        var whatsNewSeen: Int?
        /// The tall side panel: shown unless turned off, and where it was left.
        var sidePanelVisible: Bool?
        var sidePanelFrame: [Double]?
        init() {}
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            wallpaperEnabled = try values.decodeIfPresent(Bool.self, forKey: .wallpaperEnabled) ?? false
            // An unknown mode from a newer build falls back to the default instead of losing the file.
            keepAwake = (try? values.decodeIfPresent(String.self, forKey: .keepAwake)).flatMap { $0 }
                .flatMap(KeepAwake.Mode.init(rawValue:))
            batterySleepMinutes = (try? values.decodeIfPresent(Int.self, forKey: .batterySleepMinutes)).flatMap { $0 }
            whatsNewSeen = (try? values.decodeIfPresent(Int.self, forKey: .whatsNewSeen)).flatMap { $0 }
            sidePanelVisible = (try? values.decodeIfPresent(Bool.self, forKey: .sidePanelVisible)).flatMap { $0 }
            sidePanelFrame = (try? values.decodeIfPresent([Double].self, forKey: .sidePanelFrame)).flatMap { $0 }
        }
    }
    private lazy var companionMenus: CompanionMenus = {
        let menus = CompanionMenus(
            stateDirectory: stateURL.deletingLastPathComponent(),
            keepAwakeMode: presentationPreferences().keepAwake ?? .system,
            batterySleepMinutes: presentationPreferences().batterySleepMinutes ?? 0
        ) { [weak self] mode in self?.updatePresentationPreferences { $0.keepAwake = mode } }
        menus.saveBatterySleep = { [weak self] minutes in
            self?.updatePresentationPreferences { $0.batterySleepMinutes = minutes }
        }
        return menus
    }()
    private var presentationPreferencesURL: URL {
        stateURL.deletingLastPathComponent().appendingPathComponent("presentation-settings.json")
    }
    private func presentationPreferences() -> PresentationPreferences {
        guard let data = try? Data(contentsOf: presentationPreferencesURL), data.count <= 4096,
              let prefs = try? JSONDecoder().decode(PresentationPreferences.self, from: data) else {
            return PresentationPreferences()
        }
        return prefs
    }
    private func wallpaperPreference() -> Bool { presentationPreferences().wallpaperEnabled }
    private func saveWallpaperPreference(_ enabled: Bool) {
        updatePresentationPreferences { $0.wallpaperEnabled = enabled }
    }
    private func updatePresentationPreferences(_ change: (inout PresentationPreferences) -> Void) {
        var prefs = presentationPreferences()
        change(&prefs)
        guard let data = try? JSONEncoder().encode(prefs) else { return }
        try? FileManager.default.createDirectory(at: presentationPreferencesURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: presentationPreferencesURL, options: .atomic)
    }
    private func refreshWallpaperControls(enabled: Bool) {
        wallpaperButton?.title = enabled ? "关闭背景" : "桌面背景"
        for item in wallpaperMenuItems {
            item.title = enabled ? "关闭桌面背景" : "设为桌面背景"
            item.state = enabled ? .on : .off
        }
    }
    @objc private func openWindow() {
        presentation.hideImmersive(returnToControls: false)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        scene.startAnimating()
    }
    @objc private func willSleep() { ambientMotion.reset(); scene.stopAnimating(); presentation.stopAnimations() }
    @objc private func didWake() {
        if window.isVisible && !window.isMiniaturized { scene.startAnimating() }
        presentation.resumeAnimations()
        if usesLiveSource { liveSource?.tick(at: Date()) } else { simulator.tick() }
        update()
    }
    func windowWillClose(_ notification: Notification) { scene.stopAnimating() }
    func windowDidMiniaturize(_ notification: Notification) { scene.stopAnimating() }
    func windowDidDeminiaturize(_ notification: Notification) { scene.startAnimating() }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if window.occlusionState.contains(.visible) { scene.startAnimating() } else { scene.stopAnimating() }
    }

    @objc private func installScreenSaver() {
        guard !isInstallingScreenSaver else { return }
        isInstallingScreenSaver = true
        screenSaverInstallButton?.isEnabled = false
        screenSaverInstallButton?.title = "正在安装…"
        // Bundle validation and signature checking run outside the UI thread.
        let installer = ScreenSaverInstaller()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Swift.Result { try installer.install() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isInstallingScreenSaver = false
                self.screenSaverInstallButton?.isEnabled = true
                self.screenSaverInstallButton?.title = "安装屏保"
                let alert = NSAlert()
                switch result {
                case .success(let installed):
                    alert.messageText = installed.replacedExisting ? "屏保已更新" : "屏保已安装"
                    alert.informativeText = "接下来在系统设置的「墙纸」中点击「屏幕保护程序」，在「其他」分类选择 VirtualWorkplace（可能需要点「显示全部」）。\n\n主应用保持运行时，屏保会同步工位和任务。系统可能暂存旧版屏保。若仍显示旧画面，先退出并重开系统设置；仍未更新时，请在方便时重新登录或重启 Mac。"
                    alert.addButton(withTitle: "打开屏保设置")
                    alert.addButton(withTitle: "在 Finder 中显示")
                    alert.addButton(withTitle: "完成")
                    alert.beginSheetModal(for: self.window) { response in
                        if response == .alertFirstButtonReturn { self.openScreenSaverSettings() }
                        else if response == .alertSecondButtonReturn {
                            NSWorkspace.shared.activateFileViewerSelecting([installed.destination])
                        }
                    }
                case .failure(let error):
                    alert.alertStyle = .warning
                    alert.messageText = "屏保安装未完成"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "好")
                    alert.beginSheetModal(for: self.window)
                }
            }
        }
    }

    @objc private func openScreenSaverSettings() {
        // Tahoe removed the standalone ScreenSaver settings extension. Opening
        // its old URL succeeds but lands on General, so use Wallpaper directly.
        for address in ["x-apple.systempreferences:com.apple.Wallpaper-Settings.extension"] {
            if let url = URL(string: address), NSWorkspace.shared.open(url) { return }
        }
        let alert = NSAlert()
        alert.messageText = "请手动打开屏保设置"
        alert.informativeText = "打开「系统设置」→「墙纸」→「屏幕保护程序」，在「其他」分类中选择 VirtualWorkplace。"
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window)
    }

    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = "Dewdesk 0.11.0"
        alert.informativeText = "把任务交给工位里的自己。\n\nCodex、Claude Code 实时任务与模拟演示可切换。\n实时模式只读同步本机与已连接开发机的会话，未知进度不显示百分比。\n支持独立窗口、桌面背景和 macOS 系统屏保。"
        alert.addButton(withTitle: "继续上班")
        alert.runModal()
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = AppPalette.ink) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = false
        return field
    }

    private func spacer(vertical: Bool = false) -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: vertical ? .vertical : .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: vertical ? .vertical : .horizontal)
        return view
    }
}

/// Where the person's projects are. A hand-written `projects.json`
/// (`{"roots": ["/path", …]}`) wins; otherwise the folders that recent Claude
/// desktop conversations work in.
enum ProjectRoots {
    private struct Override: Decodable { var roots: [String] }
    static func resolve(override: URL, sessions: ClaudeReplyScanner, now: Date = Date()) -> [String] {
        if let size = (try? override.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 64 * 1024,
           let data = try? Data(contentsOf: override), let saved = try? JSONDecoder().decode(Override.self, from: data) {
            let roots = saved.roots.filter { $0.hasPrefix("/") }.prefix(32)
            if !roots.isEmpty { return Array(roots) }
        }
        return Array(sessions.workingFolders(at: now).prefix(32))
    }
}
