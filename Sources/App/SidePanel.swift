import AppKit

/// Where a docked panel hides, like the classic QQ main window: drag it to
/// the left, right or top edge of a screen and it slides out of sight,
/// leaving a thin strip; touch the strip and it slides back.
struct EdgeDock: Equatable {
    enum Edge: String, Codable, Equatable { case left, right, top }
    static let snapDistance: CGFloat = 12
    static let strip: CGFloat = 4
    var edge: Edge
    var screen: CGRect

    /// The edge a frame was dropped against, if any. Bottom never docks:
    /// the Dock lives there and a hidden panel would be unreachable.
    static func edge(for frame: CGRect, in screen: CGRect) -> Edge? {
        if abs(frame.minX - screen.minX) <= snapDistance || frame.minX < screen.minX { return .left }
        if abs(frame.maxX - screen.maxX) <= snapDistance || frame.maxX > screen.maxX { return .right }
        if abs(frame.maxY - screen.maxY) <= snapDistance || frame.maxY > screen.maxY { return .top }
        return nil
    }

    /// Flush against the edge and inside the screen otherwise.
    func shown(_ frame: CGRect) -> CGRect {
        var next = frame
        next.size.height = min(next.height, screen.height)
        next.size.width = min(next.width, screen.width)
        next.origin.y = min(max(next.minY, screen.minY), screen.maxY - next.height)
        next.origin.x = min(max(next.minX, screen.minX), screen.maxX - next.width)
        switch edge {
        case .left: next.origin.x = screen.minX
        case .right: next.origin.x = screen.maxX - next.width
        case .top: next.origin.y = screen.maxY - next.height
        }
        return next
    }

    /// Out of the screen except for a strip the mouse can still find.
    func hidden(_ frame: CGRect) -> CGRect {
        var next = shown(frame)
        switch edge {
        case .left: next.origin.x = screen.minX - next.width + Self.strip
        case .right: next.origin.x = screen.maxX - Self.strip
        case .top: next.origin.y = screen.maxY - Self.strip
        }
        return next
    }

    /// The visible strip of a hidden panel, widened a little so it is easy to hit.
    func trigger(for frame: CGRect) -> CGRect {
        let strip = hidden(frame).intersection(screen)
        switch edge {
        case .left: return CGRect(x: screen.minX, y: strip.minY, width: Self.strip + 2, height: strip.height)
        case .right: return CGRect(x: screen.maxX - Self.strip - 2, y: strip.minY, width: Self.strip + 2, height: strip.height)
        case .top: return CGRect(x: strip.minX, y: screen.maxY - Self.strip - 2, width: strip.width, height: Self.strip + 2)
        }
    }
}

/// When a docked panel slides away and back. Pure, so it can be tested
/// without a mouse: `step` is called a few times a second.
struct EdgeDockBehaviour {
    enum State: Equatable { case free, shown, hidden }
    static let hideDelay: TimeInterval = 0.6
    var state: State = .free
    private var outsideSince: Date?

    /// Returns the new state when it changes.
    mutating func step(mouse: CGPoint, frame: CGRect, dock: EdgeDock?, dragging: Bool, pinned: Bool,
                       at now: Date) -> State? {
        guard let dock else {
            outsideSince = nil
            return transition(to: .free)
        }
        switch state {
        case .free:
            return transition(to: .shown)
        case .shown:
            let inside = frame.insetBy(dx: -6, dy: -6).contains(mouse)
            if inside || dragging || pinned { outsideSince = nil; return nil }
            let since = outsideSince ?? now
            outsideSince = since
            guard now.timeIntervalSince(since) >= Self.hideDelay else { return nil }
            outsideSince = nil
            return transition(to: .hidden)
        case .hidden:
            return dock.trigger(for: frame).contains(mouse) ? transition(to: .shown) : nil
        }
    }

    /// The window was put somewhere by other means (dragged, restored): start over.
    mutating func reset() { state = .free; outsideSince = nil }

    private mutating func transition(to next: State) -> State? {
        guard next != state else { return nil }
        state = next
        return next
    }
}

/// What a person can do with a project or one of its lines.
enum ProjectAction: Equatable {
    case open(URL)
    case start(noteID: String, project: String)
    case newCoordinator(project: String)
    case setCoordinator(project: String, session: String)
    case file(entryID: String, isNote: Bool, project: String?)
    case done(noteID: String)
    case add(text: String, project: String?)
    /// Hand a not-yet-started task to 自主工作 under this project.
    case delegate(noteID: String, project: String)
    /// Move this project's Dewdesk-only conversations into its Claude sidebar group.
    case syncSidebar(project: String)
    /// pause / resume / retry / accept on a 自主工作 task.
    case pilot(task: String, action: String)
    case pilotDecide(task: String, confirmation: String, approve: Bool)
    case pilotBoard
}

/// The panel's pages, like the icon row under QQ's search box.
enum SidePanelTab: String, CaseIterable, Equatable {
    case messages, projects, repos, machines, more
    var title: String {
        switch self {
        case .messages: return "消息"
        case .projects: return "项目"
        case .repos: return "仓库"
        case .machines: return "开发机"
        case .more: return "更多"
        }
    }
    var symbol: String {
        switch self {
        case .messages: return "bubble.left.and.bubble.right.fill"
        case .projects: return "square.grid.2x2.fill"
        case .repos: return "arrow.triangle.branch"
        case .machines: return "server.rack"
        case .more: return "ellipsis.circle.fill"
        }
    }
}

/// One entry on the 更多 page: a setting that opens its own menu, or an action.
struct SideMoreItem {
    var id: String
    var title: String
    var subtitle: String?
    var symbol: String
    var menu: NSMenu?
    var action: (() -> Void)?
}

/// What the panel lists, in the order a person looks for it.
struct SidePanelContent: Equatable {
    struct Row: Equatable {
        enum Opens: Equatable {
            /// The conversation in Claude.
            case conversation(URL)
            /// The 自主工作 board, where that task's own dialog lives.
            case autopilot
            /// A task not started yet: the project board.
            case task
        }
        var id: String
        var title: String
        var subtitle: String?
        var status: String
        var tone: Tone
        var depth: Int
        var opens: Opens
        var since: Date = .distantPast
        /// Where it came from, for its right-click menu.
        var entry: ProjectEntry? = nil
        var project: String = Project.unfiledID
        var isCoordinator = false
        /// Drawn in the avatar instead of the title's first letter.
        var symbol: String? = nil
    }
    enum Tone: Equatable { case attention, running, waiting, todo, quiet }
    struct Group: Equatable {
        var id: String
        var title: String
        /// Like a QQ group header: what needs you over everything in it.
        var count: String
        var rows: [Row]
        var attention: Bool
        /// Nil for 等你回复, which spans projects.
        var project: Project? = nil
    }
    var groups: [Group]
    var waitingCount: Int
    /// The 消息 page: what waits for you, what is running, what finished unread.
    var messages: [Group] = []

    static func tone(_ entry: ProjectEntry) -> Tone {
        if entry.needsYou { return .attention }
        if entry.isRunning { return .running }
        if entry.status == .waiting(.finished) { return .waiting }
        if entry.isNote { return .todo }
        if case .autopilot = entry.status { return .waiting }
        return .quiet
    }

    static func row(_ entry: ProjectEntry, project: Project?, owner: String = Project.unfiledID) -> Row {
        var subtitle = entry.detail
        if let project, subtitle == nil { subtitle = project.name }
        if entry.onlyInDewdesk { subtitle = "◌ 侧边栏未同步" + (subtitle.map { " · \($0)" } ?? "") }
        // A 自主工作 task's link is its report file; clicking the row opens its dialog instead.
        let opens: Row.Opens = entry.isAutopilot ? .autopilot : entry.isNote ? .task
            : entry.link.map(Row.Opens.conversation) ?? .task
        return Row(id: entry.id, title: entry.title, subtitle: subtitle, status: entry.statusLabel,
                   tone: tone(entry), depth: min(2, entry.depth), opens: opens, since: entry.since,
                   entry: entry, project: owner)
    }

    static func build(projects: [Project], now: Date = Date()) -> SidePanelContent {
        var groups: [Group] = []
        // 等你回复 first, across every project, like QQ's recent contacts. As on
        // the menu bar badge, a question left for days stays in its project only.
        let waiting = projects.flatMap { project in
            ([project.coordinator].compactMap { $0 } + project.entries)
                .filter { $0.needsYou && ($0.isAutopilot || $0.status == .waiting(.approval)
                    || now.timeIntervalSince($0.since) <= ReplyItem.currentWindow) }
                .map { ($0, project) }
        }.sorted { $0.0.since > $1.0.since }
        if !waiting.isEmpty {
            groups.append(Group(id: "waiting", title: "等你回复", count: "\(waiting.count)",
                                rows: waiting.map { item -> Row in
                                    var row = row(item.0, project: item.1, owner: item.1.id)
                                    row.depth = 0
                                    row.subtitle = item.1.name + (item.0.detail.map { " · \($0)" } ?? "")
                                    row.isCoordinator = item.0.id == item.1.coordinator?.id
                                    return row
                                },
                                attention: true))
        }
        // 我记的: every task the person typed themself, whichever project it is in.
        // Lark todos (lark-…) and 自主工作's own notes (auto-…) are not theirs.
        let mine = projects.flatMap { project in
            project.entries.filter { entry in
                guard let note = entry.noteID else { return false }
                return !note.hasPrefix("lark-") && !note.hasPrefix("auto-") && !note.hasPrefix("project-")
            }.map { ($0, project) }
        }.sorted { a, b in
            if a.0.isNote != b.0.isNote { return a.0.isNote }
            return a.0.since > b.0.since
        }
        if !mine.isEmpty {
            groups.append(Group(id: "mine", title: "我记的", count: "\(mine.count)",
                                rows: mine.map { item -> Row in
                                    var row = row(item.0, project: item.1, owner: item.1.id)
                                    row.depth = 0
                                    row.subtitle = item.1.isUnfiled ? "未归类" : item.1.name
                                    return row
                                },
                                attention: false))
        }
        for project in projects {
            let all = [project.coordinator].compactMap { $0 } + project.entries
            // Empty projects still show (folded), so a task can be added to them.
            guard !all.isEmpty || !project.isUnfiled else { continue }
            var rows: [Row] = []
            if let coordinator = project.coordinator {
                var top = row(coordinator, project: nil, owner: project.id)
                top.status = "统筹 · " + top.status
                top.isCoordinator = true
                rows.append(top)
            }
            rows += project.entries.map { row($0, project: nil, owner: project.id) }
            let active = all.filter { $0.needsYou || $0.isRunning || $0.isNote }.count
            groups.append(Group(id: project.id.isEmpty ? "unfiled" : project.id, title: project.name,
                                count: "\(active)/\(all.count)", rows: rows, attention: project.needsYou > 0, project: project))
        }
        // 消息: running conversations and finished turns nobody has read yet, across projects.
        func across(_ keep: (ProjectEntry) -> Bool) -> [Row] {
            projects.flatMap { project in
                ([project.coordinator].compactMap { $0 } + project.entries).filter(keep).map { entry -> Row in
                    var item = row(entry, project: project, owner: project.id)
                    item.depth = 0
                    item.subtitle = project.name + (entry.detail.map { " · \($0)" } ?? "")
                    item.isCoordinator = entry.id == project.coordinator?.id
                    return item
                }
            }.sorted { $0.since > $1.since }
        }
        // 消息 opens with what waits on you, then the things you wrote down yourself.
        var messages = groups.filter { $0.id == "waiting" || $0.id == "mine" }
        let running = across(\.isRunning)
        if !running.isEmpty { messages.append(Group(id: "running", title: "在跑", count: "\(running.count)", rows: running, attention: false)) }
        let unread = across { $0.status == .waiting(.finished) && now.timeIntervalSince($0.since) <= ReplyItem.currentWindow }
        if !unread.isEmpty { messages.append(Group(id: "unread", title: "做完待看", count: "\(unread.count)", rows: unread, attention: false)) }
        var content = SidePanelContent(groups: groups, waitingCount: waiting.count)
        content.messages = messages
        return content
    }
}

private final class SidePanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class RowButton: NSButton {
    var handler: (() -> Void)?
    @objc func invoke() { handler?() }
}

/// A tall, narrow window in the spirit of the classic QQ main panel: an
/// avatar and status on top, collapsible groups below, and it tucks itself
/// away against a screen edge.
final class SidePanelController: NSWindowController {
    var onOpen: ((URL) -> Void)?
    var onShowReplies: (() -> Void)?
    var onShowAutopilot: (() -> Void)?
    var onShowMain: (() -> Void)?
    var onFrameChange: ((CGRect, EdgeDock.Edge?) -> Void)?
    /// Everything that used to live in the project window.
    var onAction: ((ProjectAction) -> Void)?
    var onFullscreen: (() -> Void)?
    /// 仓库 page.
    var onSyncRepositories: (() -> Void)?
    var onFastForwardAll: (() -> Void)?
    var onFastForward: ((ProjectCheckout) -> Void)?
    var onRevealCheckout: ((ProjectCheckout) -> Void)?
    /// 开发机 page.
    var onCheckMachines: (() -> Void)?
    var onToggleKeepAlive: ((String) -> Void)?
    var onEditMachines: (() -> Void)?
    /// 更多 page: rebuilt each time it is shown, so the menus are current.
    var moreItems: (() -> [SideMoreItem])?
    private(set) var tab: SidePanelTab = .messages
    private var tabButtons: [SidePanelTab: NSButton] = [:]
    private var tabBadges: [SidePanelTab: NSTextField] = [:]
    private(set) var repositories: [ProjectRepository] = []
    private var repoStatus = ""
    private var repoBusy = false
    private(set) var machines: [DevMachine] = []
    private var machineHealth: [String: DevMachineHealth] = [:]
    private var machinesChecking = false
    private var machineNote: String?
    /// The 工位 scene, small, at the top of 消息.
    let sceneView = WorkplaceSceneView(frame: CGRect(x: 0, y: 0, width: 290, height: 163))
    private var sceneBanner: NSView?
    private(set) var projects: [Project] = []
    /// Where the next typed task goes; nil lets Dewdesk guess the project.
    private(set) var addTarget: String?

    private(set) var content = SidePanelContent(groups: [], waitingCount: 0)
    private(set) var collapsed: Set<String> = []
    private var expandedByHand: Set<String> = []
    private let list = FlippedList()
    private let status = NSTextField(labelWithString: "")
    private let search = NSSearchField()
    private let input = NSTextField()
    private let message = NSTextField(labelWithString: "")
    private var messageToken = UUID()
    private let flashLayer = CALayer()
    private var behaviour = EdgeDockBehaviour()
    private var dock: EdgeDock?
    private var timer: Timer?
    private var lastWaiting: Set<String> = []
    private var flashing = false
    private var moving = false
    private var suppressMoveTracking = false
    private var mouseDown = false

    private final class FlippedList: NSStackView { override var isFlipped: Bool { true } }

    static let defaultSize = NSSize(width: 290, height: 680)
    init() {
        let panel = SidePanelWindow(contentRect: CGRect(origin: .zero, size: Self.defaultSize),
                                    styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.minSize = NSSize(width: 240, height: 360)
        panel.maxSize = NSSize(width: 420, height: 4000)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .aqua)
        super.init(window: panel)
        build(in: panel)
        NotificationCenter.default.addObserver(self, selector: #selector(windowMoved), name: NSWindow.didMoveNotification, object: panel)
        NotificationCenter.default.addObserver(self, selector: #selector(windowMoved), name: NSWindow.didEndLiveResizeNotification, object: panel)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { timer?.invalidate(); NotificationCenter.default.removeObserver(self) }

    var isOpen: Bool { window?.isVisible == true }
    var dockState: EdgeDockBehaviour.State { behaviour.state }
    var dockedEdge: EdgeDock.Edge? { dock?.edge }

    func show(frame saved: CGRect?) {
        guard let window else { return }
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let initial = saved.flatMap { candidate in
            NSScreen.screens.contains { $0.visibleFrame.intersects(candidate) } ? candidate : nil
        // First time: near the right edge but not on it, so it is seen before it learns to hide.
        } ?? CGRect(x: screen.maxX - Self.defaultSize.width - 40, y: screen.maxY - Self.defaultSize.height - 20,
                    width: Self.defaultSize.width, height: min(Self.defaultSize.height, screen.height - 40))
        suppressMoveTracking = true
        window.setFrame(initial, display: true)
        suppressMoveTracking = false
        window.orderFrontRegardless()
        updateDock()
        if timer == nil {
            let next = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(next, forMode: .common)
            timer = next
        }
    }

    /// Moves the panel against an edge as if the person had dragged it there.
    /// Used by `scripts/diagnose-side-panel.sh`.
    func moveToEdge(_ edge: EdgeDock.Edge) {
        guard let window, let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var frame = window.frame
        switch edge {
        case .left: frame.origin.x = screen.minX
        case .right: frame.origin.x = screen.maxX - frame.width
        case .top: frame.origin.y = screen.maxY - frame.height + 1
        }
        window.setFrame(frame, display: true)
        windowMoved()
    }

    func hide() {
        timer?.invalidate(); timer = nil
        window?.orderOut(nil)
    }

    // MARK: Content

    func update(projects: [Project], now: Date = Date()) {
        self.projects = projects
        if let addTarget, !projects.contains(where: { $0.id == addTarget }) { setAddTarget(nil) }
        let next = SidePanelContent.build(projects: projects, now: now)
        let waiting = Set(next.groups.first { $0.id == "waiting" }?.rows.map(\.id) ?? [])
        // A conversation newly waiting while the panel is tucked away makes the strip flash.
        if !waiting.subtracting(lastWaiting).isEmpty, behaviour.state == .hidden { setFlashing(true) }
        lastWaiting = waiting
        guard next != content else { return }
        content = next
        render()
    }

    func select(_ next: SidePanelTab) {
        tab = next
        for (tab, button) in tabButtons {
            button.contentTintColor = tab == next ? QQ.brand : QQ.tabIdle
            (button as? QQTabButton)?.selected = tab == next
        }
        render()
    }

    func update(repositories next: [ProjectRepository], status: String, busy: Bool) {
        let changed = next != repositories || status != repoStatus || busy != repoBusy
        repositories = next; repoStatus = status; repoBusy = busy
        if changed && tab == .repos { render() }
        updateBadges()
    }

    func update(machines next: [DevMachine], health: [String: DevMachineHealth], checking: Bool, note: String?) {
        let changed = next != machines || health != machineHealth || checking != machinesChecking || note != machineNote
        machines = next; machineHealth = health; machinesChecking = checking; machineNote = note
        if changed && tab == .machines { render() }
        updateBadges()
    }

    func updateScene(_ snapshot: SceneSnapshot) {
        sceneView.snapshot = snapshot
    }

    private func updateBadges() {
        let counts: [SidePanelTab: Int] = [
            .messages: content.waitingCount,
            .projects: projects.reduce(0) { $0 + $1.todo },
            .repos: repositories.reduce(0) { $0 + $1.behind },
            .machines: machineHealth.values.filter { $0.level == .down }.count
        ]
        for (tab, badge) in tabBadges {
            let count = counts[tab] ?? 0
            badge.stringValue = count > 99 ? "99+" : "\(count)"
            badge.isHidden = count == 0
        }
    }

    func toggle(_ group: String) {
        if collapsed.contains(group) { collapsed.remove(group); expandedByHand.insert(group) }
        else { collapsed.insert(group); expandedByHand.remove(group) }
        render()
    }

    private struct Line {
        var id: String
        var row: SidePanelContent.Row
        var tap: () -> Void
        var menu: NSMenu?
    }
    private struct Section {
        var id: String
        var title: String
        var count: String
        var attention: Bool
        var menu: NSMenu?
        var lines: [Line]
    }

    private func render() {
        // Groups with nothing going on start folded, like empty QQ groups.
        for group in content.groups where !expandedByHand.contains(group.id) {
            let busy = group.rows.contains { $0.tone != .quiet }
            if !busy { collapsed.insert(group.id) }
        }
        status.stringValue = content.waitingCount > 0 ? "\(content.waitingCount) 个会话等你回复" : "暂时没有要你回的"
        updateBadges()
        for view in list.arrangedSubviews { list.removeArrangedSubview(view); view.removeFromSuperview() }
        let query = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        for accessory in accessories() {
            list.addArrangedSubview(accessory)
            accessory.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        let sections = sections(for: tab)
        if sections.allSatisfy({ $0.lines.isEmpty }) && query.isEmpty, let empty = emptyText(for: tab) {
            let label = NSTextField(wrappingLabelWithString: empty)
            label.font = .systemFont(ofSize: 12)
            label.textColor = QQ.subtitle
            label.alignment = .center
            label.identifier = NSUserInterfaceItemIdentifier("side-empty")
            let wrap = NSView()
            label.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(label)
            NSLayoutConstraint.activate([
                label.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 28), label.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -28),
                label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 20), label.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -20)
            ])
            list.addArrangedSubview(wrap)
            wrap.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        for section in sections {
            let lines = query.isEmpty ? section.lines : section.lines.filter {
                $0.row.title.lowercased().contains(query) || ($0.row.subtitle?.lowercased().contains(query) ?? false)
            }
            guard query.isEmpty || !lines.isEmpty else { continue }
            // While searching every matching group is open.
            let folded = query.isEmpty && collapsed.contains(section.id)
            if !section.title.isEmpty {
                let header = QQHeaderRow(title: section.title, count: section.count, folded: folded, attention: section.attention)
                header.identifier = NSUserInterfaceItemIdentifier("side-group:\(section.id)")
                header.handler = { [weak self] in self?.toggle(section.id) }
                header.menu = section.menu
                list.addArrangedSubview(header)
                header.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            }
            guard !folded else { continue }
            for line in lines {
                let view = QQContactRow(row: line.row, now: Date())
                view.identifier = NSUserInterfaceItemIdentifier("side-row:\(section.id):\(line.id)")
                view.menu = line.menu
                view.handler = line.tap
                list.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            }
        }
    }

    private func emptyText(for tab: SidePanelTab) -> String? {
        switch tab {
        case .messages: return "没有在等你、也没有在跑的会话。"
        case .projects: return "在 Claude 侧边栏里建分组，项目就会出现在这里。"
        case .repos: return repoBusy ? nil : "还没看过仓库，点上面的「同步全部」。"
        case .machines: return "还没有添加开发机。点上面的「编辑列表」。"
        case .more: return nil
        }
    }

    private func projectLine(_ row: SidePanelContent.Row, in group: String) -> Line {
        let rowMenu = menu(for: row)
        var line = Line(id: row.id, row: row, tap: {}, menu: rowMenu)
        line.tap = { [weak self] in
            switch row.opens {
            case .conversation(let url): self?.onOpen?(url)
            case .autopilot: self?.onShowAutopilot?()
            // A task has no conversation yet: a click offers what can be done with it.
            case .task: self?.popUp(rowMenu, for: "side-row:\(group):\(row.id)")
            }
        }
        return line
    }

    private func popUp(_ menu: NSMenu, for identifier: String) {
        func find(_ view: NSView) -> NSView? {
            if view.identifier?.rawValue == identifier { return view }
            for child in view.subviews { if let match = find(child) { return match } }
            return nil
        }
        guard let view = find(list) else { return }
        menu.popUp(positioning: nil, at: CGPoint(x: 40, y: view.bounds.height - 6), in: view)
    }

    private func sections(for tab: SidePanelTab) -> [Section] {
        switch tab {
        case .messages:
            return content.messages.map { group in
                Section(id: group.id, title: group.title, count: group.count, attention: group.attention, menu: nil,
                        lines: group.rows.map { projectLine($0, in: group.id) })
            }
        case .projects:
            return content.groups.filter { $0.id != "waiting" && $0.id != "mine" }.map { group in
                Section(id: group.id, title: group.title, count: group.count, attention: group.attention, menu: menu(for: group),
                        lines: group.rows.map { projectLine($0, in: group.id) })
            }
        case .repos:
            return repositories.map { repository in
                let attention = repository.attention
                let level = repository.checkouts.count - attention.count
                var lines = attention.map { checkout -> Line in
                    let tone: SidePanelContent.Tone = checkout.canFastForward ? .todo : checkout.upstreamGone ? .attention
                        : checkout.changes > 0 || checkout.ahead > 0 ? .waiting : .quiet
                    let row = SidePanelContent.Row(id: checkout.path, title: checkout.name, subtitle: checkout.branchLabel,
                                                   status: checkout.summary, tone: tone, depth: 0, opens: .task,
                                                   symbol: "arrow.triangle.branch")
                    let menu = NSMenu()
                    menu.autoenablesItems = false
                    if checkout.canFastForward {
                        menu.addItem(ActionItem("快进 \(checkout.behind) 个提交") { [weak self] in self?.onFastForward?(checkout) })
                    }
                    menu.addItem(ActionItem("在访达中显示") { [weak self] in self?.onRevealCheckout?(checkout) })
                    var line = Line(id: checkout.path, row: row, tap: {}, menu: menu)
                    line.tap = { [weak self] in self?.popUp(menu, for: "side-row:repo-\(repository.name):\(checkout.path)") }
                    return line
                }
                if level > 0 {
                    let row = SidePanelContent.Row(id: "\(repository.id)#level", title: attention.isEmpty ? "全部与远端一致" : "另有 \(level) 个与远端一致",
                                                   subtitle: nil, status: "\(level) 个工作区", tone: .quiet, depth: 0, opens: .task, symbol: "checkmark")
                    lines.append(Line(id: row.id, row: row, tap: {}, menu: nil))
                }
                let fetched = ProjectSyncPanelController.fetched(repository.fetchedAt, now: Date())
                return Section(id: "repo-\(repository.name)", title: repository.name,
                               count: repository.fetchError == nil ? fetched : "拉取失败", attention: repository.fetchError != nil,
                               menu: nil, lines: lines)
            }
        case .machines:
            return [Section(id: "machines", title: "", count: "", attention: false, menu: nil, lines: machines.map { machine in
                let health = machineHealth[machine.ssh]
                let tone: SidePanelContent.Tone = health.map { $0.level == .ok ? .running : $0.level == .idle ? .todo : .attention } ?? .quiet
                let details = [health?.details(), health?.warning()].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                let row = SidePanelContent.Row(id: machine.ssh, title: machine.name, subtitle: details.isEmpty ? machine.ssh : details,
                                               status: health?.summary ?? (machinesChecking ? "正在检查…" : "还没检查"),
                                               tone: tone, depth: 0, opens: .task, symbol: "server.rack")
                let menu = NSMenu()
                menu.autoenablesItems = false
                menu.addItem(ActionItem("立即检查") { [weak self] in self?.onCheckMachines?() })
                let keep = ActionItem("没有会话时自动拉起一个") { [weak self] in self?.onToggleKeepAlive?(machine.ssh) }
                keep.state = machine.keepAlive == true ? .on : .off
                menu.addItem(keep)
                var line = Line(id: machine.ssh, row: row, tap: {}, menu: menu)
                line.tap = { [weak self] in self?.popUp(menu, for: "side-row:machines:\(machine.ssh)") }
                return line
            })]
        case .more:
            return [Section(id: "more", title: "", count: "", attention: false, menu: nil, lines: (moreItems?() ?? []).map { item in
                let row = SidePanelContent.Row(id: item.id, title: item.title, subtitle: nil, status: item.subtitle ?? "",
                                               tone: .waiting, depth: 0, opens: .task, symbol: item.symbol)
                var line = Line(id: item.id, row: row, tap: {}, menu: item.menu)
                line.tap = { [weak self] in
                    if let action = item.action { action() }
                    else if let menu = item.menu { self?.popUp(menu, for: "side-row:more:\(item.id)") }
                }
                return line
            })]
        }
    }

    /// What sits above a page's list: the room on 消息, the buttons on 仓库 and 开发机.
    private func accessories() -> [NSView] {
        switch tab {
        case .messages:
            return [banner()]
        case .repos:
            let ready = repositories.flatMap(\.checkouts).filter(\.canFastForward).count
            let sync: () -> Void = { [weak self] in self?.onSyncRepositories?() }
            let forward: () -> Void = { [weak self] in self?.onFastForwardAll?() }
            var buttons: [(String, String, Bool, () -> Void)] = [("同步全部", "side-repo-sync", !repoBusy, sync)]
            if ready > 0 { buttons.append(("全部快进（\(ready)）", "side-repo-forward-all", !repoBusy, forward)) }
            return [QQActionBar(note: repoStatus, buttons: buttons)]
        case .machines:
            return [QQActionBar(note: machineNote ?? "每 15 分钟只读检查一次。右键一台机器可以设置自动拉起。",
                                buttons: [("立即检查", "side-machines-check", !machinesChecking && !machines.isEmpty, { [weak self] () -> Void in self?.onCheckMachines?() }),
                                          ("编辑列表", "side-machines-edit", true, { [weak self] () -> Void in self?.onEditMachines?() })])]
        case .projects, .more:
            return []
        }
    }

    private func banner() -> NSView {
        if let sceneBanner { return sceneBanner }
        let wrap = NSView()
        wrap.identifier = NSUserInterfaceItemIdentifier("side-scene")
        sceneView.translatesAutoresizingMaskIntoConstraints = false
        sceneView.wantsLayer = true
        sceneView.layer?.cornerRadius = 6
        sceneView.layer?.masksToBounds = true
        // Small and in a side window: a few frames a second is plenty.
        sceneView.maximumFramesPerSecond = 8
        let open = RowButton(title: "", target: nil, action: nil)
        open.attributedTitle = NSAttributedString(string: " 打开工位 ↗ ", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white])
        open.isBordered = false
        open.wantsLayer = true
        open.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        open.layer?.cornerRadius = 9
        open.identifier = NSUserInterfaceItemIdentifier("side-scene-open")
        open.handler = { [weak self] in self?.onShowMain?() }
        open.target = open
        open.action = #selector(RowButton.invoke)
        for view in [sceneView, open] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; wrap.addSubview(view) }
        NSLayoutConstraint.activate([
            sceneView.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 8),
            sceneView.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 10),
            sceneView.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -10),
            sceneView.heightAnchor.constraint(equalTo: sceneView.widthAnchor, multiplier: 941.0 / 1672.0),
            sceneView.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -4),
            open.topAnchor.constraint(equalTo: sceneView.topAnchor, constant: 6),
            open.trailingAnchor.constraint(equalTo: sceneView.trailingAnchor, constant: -6),
            open.heightAnchor.constraint(equalToConstant: 18)
        ])
        sceneBanner = wrap
        return wrap
    }

    // MARK: Chrome (QQ's classic main panel: blue header, white list, round avatars)

    private func build(in panel: NSPanel) {
        let root = QQPanelBackground()
        panel.contentView = root
        let header = QQGradientView()

        let avatar = NSImageView()
        if let url = Bundle.main.url(forResource: "VirtualWorkplace", withExtension: "icns") { avatar.image = NSImage(contentsOf: url) }
        else { avatar.image = NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil) }
        avatar.imageScaling = .scaleProportionallyUpOrDown
        avatar.wantsLayer = true
        avatar.layer?.cornerRadius = 25
        avatar.layer?.masksToBounds = true
        avatar.layer?.borderWidth = 2
        avatar.layer?.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
        let name = NSTextField(labelWithString: "Dewdesk")
        name.font = .systemFont(ofSize: 16, weight: .semibold)
        name.textColor = .white
        let online = NSView()
        online.wantsLayer = true
        online.layer?.backgroundColor = QQ.online.cgColor
        online.layer?.cornerRadius = 4
        online.layer?.borderWidth = 1.5
        online.layer?.borderColor = NSColor.white.cgColor
        status.font = .systemFont(ofSize: 12)
        status.textColor = NSColor.white.withAlphaComponent(0.92)
        status.identifier = NSUserInterfaceItemIdentifier("side-status")
        status.lineBreakMode = .byTruncatingTail
        let close = RowButton(title: "", target: nil, action: nil)
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "收起竖排面板")
        close.isBordered = false
        close.contentTintColor = .white
        close.handler = { [weak self] in self?.hide(); self?.onFrameChange?(self?.window?.frame ?? .zero, nil) }
        close.target = close
        close.action = #selector(RowButton.invoke)
        close.toolTip = "关掉竖排面板（菜单里可以再打开）"

        search.placeholderString = "搜索：会话、项目"
        search.font = .systemFont(ofSize: 12)
        search.focusRingType = .none
        search.sendsSearchStringImmediately = true
        search.identifier = NSUserInterfaceItemIdentifier("side-search")
        search.target = self
        search.action = #selector(searchChanged)

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 0
        list.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = true
        scroll.backgroundColor = .white
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list

        func tool(_ symbol: String, _ tip: String, _ id: String, _ action: @escaping () -> Void) -> NSButton {
            let button = RowButton(title: "", target: nil, action: nil)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
            button.isBordered = false
            button.contentTintColor = QQ.toolIcon
            button.toolTip = tip
            button.identifier = NSUserInterfaceItemIdentifier(id)
            button.handler = action
            button.target = button
            button.action = #selector(RowButton.invoke)
            return button
        }
        input.placeholderString = "＋ 记一件事，回车添加（自动猜方向）"
        input.font = .systemFont(ofSize: 12)
        input.bezelStyle = .roundedBezel
        input.focusRingType = .none
        input.identifier = NSUserInterfaceItemIdentifier("side-input")
        input.target = self
        input.action = #selector(submitInput)
        message.font = .systemFont(ofSize: 11)
        message.lineBreakMode = .byTruncatingTail
        message.isHidden = true
        message.identifier = NSUserInterfaceItemIdentifier("side-message")
        let addBar = NSView()
        addBar.wantsLayer = true
        addBar.layer?.backgroundColor = NSColor.white.cgColor
        let footer = NSView()
        footer.wantsLayer = true
        footer.layer?.backgroundColor = QQ.footer.cgColor
        let tools = NSStackView(views: [
            tool("plus.circle", "记一件事", "side-tool-add") { [weak self] in self?.focusInput(project: nil) },
            tool("arrow.up.left.and.arrow.down.right", "沉浸全屏", "side-tool-fullscreen") { [weak self] in self?.onFullscreen?() },
            tool("sparkles", "自主工作", "side-tool-autopilot") { [weak self] in self?.onShowAutopilot?() },
            tool("desktopcomputer", "打开工位", "side-tool-main") { [weak self] in self?.onShowMain?() }
        ])
        tools.distribution = .equalSpacing

        for view in [input, message] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addBar.addSubview(view)
        }
        let tabs = NSStackView()
        tabs.orientation = .horizontal
        tabs.distribution = .fillEqually
        tabs.spacing = 0
        tabs.wantsLayer = true
        tabs.layer?.backgroundColor = NSColor.white.cgColor
        for page in SidePanelTab.allCases {
            let button = QQTabButton(title: page.title, symbol: page.symbol)
            button.identifier = NSUserInterfaceItemIdentifier("side-tab-\(page.rawValue)")
            button.contentTintColor = page == tab ? QQ.brand : QQ.tabIdle
            button.selected = page == tab
            button.handler = { [weak self] in self?.select(page) }
            tabs.addArrangedSubview(button)
            tabButtons[page] = button
            let badge = NSTextField(labelWithString: "")
            badge.font = .systemFont(ofSize: 9, weight: .bold)
            badge.textColor = .white
            badge.alignment = .center
            badge.wantsLayer = true
            badge.drawsBackground = true
            badge.backgroundColor = QQ.unread
            badge.layer?.cornerRadius = 6.5
            badge.layer?.masksToBounds = true
            badge.isHidden = true
            badge.identifier = NSUserInterfaceItemIdentifier("side-tab-badge-\(page.rawValue)")
            badge.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: button.centerXAnchor, constant: 5),
                badge.topAnchor.constraint(equalTo: button.topAnchor, constant: 3),
                badge.heightAnchor.constraint(equalToConstant: 13),
                badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 13)
            ])
            tabBadges[page] = badge
        }
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = QQ.line.cgColor
        for view in [header, tabs, divider, scroll, addBar, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        for view in [avatar, online, name, status, close, search] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        tools.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(tools)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            avatar.topAnchor.constraint(equalTo: header.topAnchor, constant: 26),
            avatar.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            avatar.widthAnchor.constraint(equalToConstant: 50), avatar.heightAnchor.constraint(equalToConstant: 50),
            online.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 1),
            online.bottomAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 1),
            online.widthAnchor.constraint(equalToConstant: 12), online.heightAnchor.constraint(equalToConstant: 12),
            name.topAnchor.constraint(equalTo: avatar.topAnchor, constant: 5),
            name.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 11),
            name.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -12),
            status.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 3),
            status.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            close.topAnchor.constraint(equalTo: header.topAnchor, constant: 6),
            close.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            search.topAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 14),
            search.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
            search.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -10),
            tabs.topAnchor.constraint(equalTo: header.bottomAnchor),
            tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabs.heightAnchor.constraint(equalToConstant: 44),
            divider.topAnchor.constraint(equalTo: tabs.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: addBar.topAnchor),
            addBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            addBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            addBar.bottomAnchor.constraint(equalTo: footer.topAnchor),
            message.topAnchor.constraint(equalTo: addBar.topAnchor, constant: 4),
            message.leadingAnchor.constraint(equalTo: addBar.leadingAnchor, constant: 12),
            message.trailingAnchor.constraint(equalTo: addBar.trailingAnchor, constant: -12),
            input.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 3),
            input.leadingAnchor.constraint(equalTo: addBar.leadingAnchor, constant: 10),
            input.trailingAnchor.constraint(equalTo: addBar.trailingAnchor, constant: -10),
            input.bottomAnchor.constraint(equalTo: addBar.bottomAnchor, constant: -8),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 38),
            tools.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 26),
            tools.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -26),
            tools.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            list.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            list.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])
        flashLayer.backgroundColor = QQ.unread.cgColor
        flashLayer.opacity = 0
        root.layer?.addSublayer(flashLayer)
    }

    @objc private func searchChanged() { render() }

    // MARK: Menus (right-click, as on QQ)

    private final class ActionItem: NSMenuItem {
        var run: (() -> Void)?
        convenience init(_ title: String, _ run: @escaping () -> Void) {
            self.init(title: title, action: #selector(fire), keyEquivalent: "")
            self.run = run
            target = self
        }
        @objc private func fire() { run?() }
    }

    private func fileMenu(_ entryID: String, isNote: Bool, current: String) -> NSMenuItem {
        let root = NSMenuItem(title: "归到…", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for project in projects where !project.isUnfiled && project.id != current {
            menu.addItem(ActionItem(project.name) { [weak self] in
                self?.onAction?(.file(entryID: entryID, isNote: isNote, project: project.id))
            })
        }
        if isNote && current != Project.unfiledID {
            menu.addItem(.separator())
            menu.addItem(ActionItem("移出项目") { [weak self] in self?.onAction?(.file(entryID: entryID, isNote: true, project: nil)) })
        }
        root.submenu = menu
        return root
    }

    func menu(for row: SidePanelContent.Row) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        guard let entry = row.entry else { return menu }
        let project = projects.first { $0.id == row.project }
        let filed = !(project?.isUnfiled ?? true)
        if entry.isNote {
            if filed {
                menu.addItem(ActionItem("在 Claude 里开始") { [weak self] in self?.onAction?(.start(noteID: entry.id, project: row.project)) })
                if !entry.handedToAutopilot {
                    menu.addItem(ActionItem("交给自主工作") { [weak self] in self?.onAction?(.delegate(noteID: entry.id, project: row.project)) })
                }
            } else {
                let hint = NSMenuItem(title: "先归到一个项目，才能开始", action: nil, keyEquivalent: "")
                hint.isEnabled = false
                menu.addItem(hint)
            }
            if let link = entry.link { menu.addItem(ActionItem("打开原链接") { [weak self] in self?.onAction?(.open(link)) }) }
            menu.addItem(.separator())
            if let suggestion = entry.suggestion, let target = projects.first(where: { $0.id == suggestion }) {
                menu.addItem(ActionItem("归到「\(target.name)」") { [weak self] in
                    self?.onAction?(.file(entryID: entry.id, isNote: true, project: target.id))
                })
            }
            menu.addItem(fileMenu(entry.id, isNote: true, current: row.project))
            menu.addItem(.separator())
            menu.addItem(ActionItem("完成") { [weak self] in self?.onAction?(.done(noteID: entry.id)) })
        } else if let pilot = entry.pilot {
            menu.addItem(ActionItem("打开自主工作") { [weak self] in self?.onAction?(.pilotBoard) })
            if let confirmation = pilot.confirmation {
                menu.addItem(.separator())
                let what = NSMenuItem(title: "要运行：\(String((pilot.confirmationText ?? "").prefix(60)))", action: nil, keyEquivalent: "")
                what.isEnabled = false
                menu.addItem(what)
                menu.addItem(ActionItem("允许") { [weak self] in self?.onAction?(.pilotDecide(task: pilot.task, confirmation: confirmation, approve: true)) })
                menu.addItem(ActionItem("拒绝") { [weak self] in self?.onAction?(.pilotDecide(task: pilot.task, confirmation: confirmation, approve: false)) })
            }
            menu.addItem(.separator())
            if pilot.status == "review" { menu.addItem(ActionItem("验收") { [weak self] in self?.onAction?(.pilot(task: pilot.task, action: "accept")) }) }
            if pilot.canPause { menu.addItem(ActionItem("暂停") { [weak self] in self?.onAction?(.pilot(task: pilot.task, action: "pause")) }) }
            else if pilot.canResume {
                let title = pilot.status == "review" ? "再改一轮" : pilot.status == "failed" ? "重试" : "继续"
                let action = pilot.status == "failed" ? "retry" : "resume"
                menu.addItem(ActionItem(title) { [weak self] in self?.onAction?(.pilot(task: pilot.task, action: action)) })
            }
            if let link = entry.link { menu.addItem(ActionItem("看汇报") { [weak self] in self?.onAction?(.open(link)) }) }
        } else {
            if let link = entry.link { menu.addItem(ActionItem("在 Claude 里打开") { [weak self] in self?.onAction?(.open(link)) }) }
            // A started task: it is still the person's, so it can be filed and finished.
            if let noteID = entry.noteID {
                menu.addItem(.separator())
                menu.addItem(fileMenu(noteID, isNote: true, current: row.project))
                menu.addItem(.separator())
                menu.addItem(ActionItem("完成") { [weak self] in self?.onAction?(.done(noteID: noteID)) })
                return menu
            }
            if filed && !row.isCoordinator && entry.depth == 0 {
                menu.addItem(ActionItem("设为「\(project?.name ?? "")」的统筹") { [weak self] in
                    self?.onAction?(.setCoordinator(project: row.project, session: entry.id))
                })
            }
            // Conversations already in a Claude group are moved in Claude itself.
            if !filed || entry.onlyInDewdesk {
                menu.addItem(.separator())
                if let suggestion = entry.suggestion, let target = projects.first(where: { $0.id == suggestion }) {
                    menu.addItem(ActionItem("归到「\(target.name)」") { [weak self] in
                        self?.onAction?(.file(entryID: entry.id, isNote: false, project: target.id))
                    })
                }
                menu.addItem(fileMenu(entry.id, isNote: false, current: row.project))
            }
        }
        return menu
    }

    func menu(for group: SidePanelContent.Group) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ActionItem(collapsed.contains(group.id) ? "展开" : "收起") { [weak self] in self?.toggle(group.id) })
        guard let project = group.project else { return menu }
        menu.addItem(.separator())
        menu.addItem(ActionItem(project.isUnfiled ? "记一件事（自动猜方向）" : "在这里加一件事") { [weak self] in
            self?.focusInput(project: project.isUnfiled ? nil : project.id)
        })
        if !project.isUnfiled {
            if let coordinator = project.coordinator, let link = coordinator.link {
                menu.addItem(ActionItem("打开统筹会话") { [weak self] in self?.onAction?(.open(link)) })
            } else {
                menu.addItem(ActionItem("新建统筹会话") { [weak self] in self?.onAction?(.newCoordinator(project: project.id)) })
            }
            if !project.unsynced.isEmpty {
                menu.addItem(ActionItem("同步 \(project.unsynced.count) 个会话到 Claude 侧边栏") { [weak self] in
                    self?.onAction?(.syncSidebar(project: project.id))
                })
            }
        }
        return menu
    }

    // MARK: Adding a task

    func focusInput(project: String?) {
        setAddTarget(project)
        reveal()
        // Only an open panel comes forward; opening it is the owner's call.
        if window?.isVisible == true { window?.makeKey() }
        window?.makeFirstResponder(input)
    }

    private func setAddTarget(_ project: String?) {
        addTarget = project
        let name = project.flatMap { id in projects.first { $0.id == id }?.name }
        input.placeholderString = name.map { "＋ 加到「\($0)」，回车添加" } ?? "＋ 记一件事，回车添加（自动猜方向）"
    }

    @objc private func submitInput() {
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onAction?(.add(text: text, project: addTarget))
        input.stringValue = ""
        setAddTarget(nil)
    }

    /// A short line above the input: what just happened.
    func say(_ text: String, error: Bool = false) {
        message.stringValue = text
        message.textColor = error ? QQ.unread : QQ.toolIcon
        message.isHidden = text.isEmpty
        let token = UUID(); messageToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.messageToken == token else { return }
            self.message.isHidden = true
        }
    }

    /// Slides a tucked-away panel back out.
    func reveal() {
        guard let window, behaviour.state == .hidden, let dock else { return }
        behaviour.reset()
        _ = behaviour.step(mouse: NSEvent.mouseLocation, frame: window.frame, dock: dock, dragging: false, pinned: true, at: Date())
        suppressMoveTracking = true
        window.setFrame(dock.shown(window.frame), display: true)
        suppressMoveTracking = false
        setFlashing(false)
    }

    // MARK: Docking

    @objc private func windowMoved() {
        guard !suppressMoveTracking, let frame = window?.frame else { return }
        // Moved while tucked away means it is on screen again.
        if behaviour.state == .hidden { behaviour.reset() }
        updateDock()
        // Remember where it shows, never the tucked-away position.
        onFrameChange?(dock.map { $0.shown(window?.frame ?? frame) } ?? window?.frame ?? frame, dock?.edge)
    }

    private func updateDock() {
        guard let frame = window?.frame,
              let screen = NSScreen.screens.max(by: { $0.visibleFrame.intersection(frame).area < $1.visibleFrame.intersection(frame).area }) else { return }
        // A visible frame excludes the menu bar, which is where a top-docked panel belongs.
        let edgeArea = screen.frame.maxY > screen.visibleFrame.maxY
            ? CGRect(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY, width: screen.visibleFrame.width,
                     height: screen.frame.maxY - screen.visibleFrame.minY)
            : screen.visibleFrame
        if let edge = EdgeDock.edge(for: frame, in: edgeArea) {
            dock = EdgeDock(edge: edge, screen: edgeArea)
            if behaviour.state != .hidden {
                let snapped = dock!.shown(frame)
                if snapped != frame { suppressMoveTracking = true; window?.setFrame(snapped, display: true); suppressMoveTracking = false }
            }
        } else { dock = nil }
    }

    private func tick() {
        guard let window, window.isVisible else { return }
        mouseDown = NSEvent.pressedMouseButtons & 1 == 1
        let pinned = window.isKeyWindow && window.firstResponder is NSTextView
        guard let next = behaviour.step(mouse: NSEvent.mouseLocation, frame: window.frame, dock: dock,
                                        dragging: mouseDown && window.frame.contains(NSEvent.mouseLocation), pinned: pinned, at: Date()),
              let dock else { return }
        let target = next == .hidden ? dock.hidden(window.frame) : dock.shown(window.frame)
        if next == .shown { setFlashing(false) }
        suppressMoveTracking = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            window.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            self?.suppressMoveTracking = false
            self?.layoutFlash()
        })
    }

    /// The strip that stays on screen pulses blue while something new waits.
    private func setFlashing(_ on: Bool) {
        guard on != flashing else { return }
        flashing = on
        layoutFlash()
        flashLayer.removeAllAnimations()
        guard on else { flashLayer.opacity = 0; return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.15; pulse.toValue = 1
        pulse.duration = 0.45; pulse.autoreverses = true; pulse.repeatCount = .infinity
        flashLayer.add(pulse, forKey: "pulse")
    }

    private func layoutFlash() {
        guard let bounds = window?.contentView?.bounds, let edge = dock?.edge else { return }
        let strip = EdgeDock.strip + 2
        switch edge {
        case .left: flashLayer.frame = CGRect(x: bounds.maxX - strip, y: 0, width: strip, height: bounds.height)
        case .right: flashLayer.frame = CGRect(x: 0, y: 0, width: strip, height: bounds.height)
        case .top: flashLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: strip)
        }
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

/// The classic QQ palette: QQ blue header, white list, pale blue hover.
enum QQ {
    static func rgb(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
    static let brand = rgb(0x12B7F5)
    static let tabIdle = rgb(0x9AA7B4)
    static let line = rgb(0xDDE8F2)
    static let headerTop = rgb(0x0B8FF0)
    static let headerBottom = rgb(0x3DB8F8)
    static let border = rgb(0x1A8FDB)
    static let groupText = rgb(0x333333)
    static let groupCount = rgb(0x999999)
    static let title = rgb(0x1A1A1A)
    static let subtitle = rgb(0x999999)
    static let time = rgb(0xB2B2B2)
    static let hover = rgb(0xE5F3FD)
    static let footer = rgb(0xF2F8FD)
    static let toolIcon = rgb(0x3B8ED9)
    static let online = rgb(0x3CC04F)
    static let unread = rgb(0xF74C31)
    static let busy = rgb(0xFFA200)
    static let away = rgb(0xC4C4C4)
    /// Soft avatar colours, picked by name so a conversation keeps its colour.
    static let avatars = [0x5BA7F7, 0xFF8A65, 0x4DB6AC, 0x9575CD, 0xF06292, 0xFFB74D, 0x7986CB, 0x81C784].map { rgb($0) }

    static func badge(_ tone: SidePanelContent.Tone) -> NSColor {
        switch tone {
        case .attention: return unread
        case .running: return online
        case .todo: return busy
        case .waiting: return rgb(0x5BA7F7)
        case .quiet: return away
        }
    }

    static func avatarColor(for title: String) -> NSColor {
        let sum = title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7FFFFFFF }
        return avatars[sum % avatars.count]
    }

    static func age(_ date: Date, now: Date) -> String {
        guard date > .distantPast else { return "" }
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60))分钟" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))小时" }
        return "\(Int(seconds / 86_400))天"
    }
}

private final class QQPanelBackground: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = QQ.border.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class QQGradientView: NSView {
    override var isOpaque: Bool { true }
    // An opaque view does not move its window by default; the blue header is
    // where the panel is picked up, as on QQ.
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func draw(_ dirtyRect: NSRect) {
        NSGradient(starting: QQ.headerBottom, ending: QQ.headerTop)?.draw(in: bounds, angle: 90)
        // A faint cloud band, as on the classic skin.
        NSColor.white.withAlphaComponent(0.10).setFill()
        NSBezierPath(ovalIn: CGRect(x: bounds.width * 0.45, y: bounds.height * 0.55, width: bounds.width * 0.8, height: bounds.height)).fill()
    }
}

/// A clickable row that lights up pale blue under the mouse, like QQ's list.
class QQHoverButton: NSButton {
    var handler: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    private var area: NSTrackingArea?
    var hoverColor: NSColor = QQ.hover

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(invoke)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { handler?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(next)
        area = next
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func draw(_ dirtyRect: NSRect) {
        (hovering ? hoverColor : NSColor.white).setFill()
        bounds.fill()
    }
}

/// One icon-over-label tab, underlined in QQ blue when selected.
final class QQTabButton: QQHoverButton {
    var selected = false { didSet { needsDisplay = true; label.textColor = selected ? QQ.brand : QQ.tabIdle } }
    override var contentTintColor: NSColor? { didSet { icon.contentTintColor = contentTintColor } }
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    init(title: String, symbol: String) {
        super.init()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        label.stringValue = title
        label.font = .systemFont(ofSize: 10)
        label.textColor = QQ.tabIdle
        for view in [icon, label] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            label.centerXAnchor.constraint(equalTo: centerXAnchor), label.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 2)
        ])
        toolTip = title
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard selected else { return }
        QQ.brand.setFill()
        CGRect(x: bounds.midX - 12, y: 0, width: 24, height: 2).fill()
    }
}

/// A note and a row of small blue buttons above a page's list.
private final class QQActionBar: NSView {
    init(note: String, buttons: [(String, String, Bool, () -> Void)]) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = QQ.footer.cgColor
        let text = NSTextField(wrappingLabelWithString: note)
        text.font = .systemFont(ofSize: 11)
        text.textColor = QQ.subtitle
        text.maximumNumberOfLines = 2
        text.identifier = NSUserInterfaceItemIdentifier("side-action-note")
        let row = NSStackView()
        row.spacing = 8
        for (title, id, enabled, action) in buttons {
            let button = QQHoverButton()
            button.hoverColor = QQ.hover
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: enabled ? QQ.brand : QQ.tabIdle])
            button.identifier = NSUserInterfaceItemIdentifier(id)
            button.isEnabled = enabled
            button.handler = action
            button.wantsLayer = true
            button.layer?.cornerRadius = 4
            button.layer?.borderWidth = 1
            button.layer?.borderColor = (enabled ? QQ.brand : QQ.line).cgColor
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: CGFloat(title.count) * 12 + 20).isActive = true
            row.addArrangedSubview(button)
        }
        for view in [text, row] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: text.bottomAnchor, constant: 6),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class QQHeaderRow: QQHoverButton {
    init(title: String, count: String, folded: Bool, attention: Bool) {
        super.init()
        let arrow = NSImageView(image: NSImage(systemSymbolName: folded ? "chevron.right" : "chevron.down", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))!)
        arrow.contentTintColor = QQ.groupCount
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 13)
        name.textColor = QQ.groupText
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let number = NSTextField(labelWithString: count)
        number.font = .systemFont(ofSize: 12)
        number.textColor = attention ? QQ.unread : QQ.groupCount
        for view in [arrow, name, number] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            arrow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            arrow.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrow.widthAnchor.constraint(equalToConstant: 10),
            name.leadingAnchor.constraint(equalTo: arrow.trailingAnchor, constant: 7),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            number.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 6),
            number.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            number.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        toolTip = "\(title)  \(count)"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class QQContactRow: QQHoverButton {
    init(row: SidePanelContent.Row, now: Date) {
        super.init()
        let indent = CGFloat(row.depth) * 16
        let avatar = NSView()
        avatar.wantsLayer = true
        avatar.layer?.backgroundColor = (row.tone == .quiet ? QQ.away : QQ.avatarColor(for: row.title)).cgColor
        avatar.layer?.cornerRadius = 19
        let initial = NSTextField(labelWithString: row.symbol == nil ? String(row.title.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased() : "")
        initial.font = .systemFont(ofSize: 16, weight: .semibold)
        initial.textColor = .white
        initial.alignment = .center
        if let symbol = row.symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold)) {
            let glyph = NSImageView(image: image)
            glyph.contentTintColor = .white
            glyph.translatesAutoresizingMaskIntoConstraints = false
            avatar.addSubview(glyph)
            NSLayoutConstraint.activate([glyph.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
                                         glyph.centerYAnchor.constraint(equalTo: avatar.centerYAnchor)])
        }
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.backgroundColor = QQ.badge(row.tone).cgColor
        badge.layer?.cornerRadius = 5.5
        badge.layer?.borderWidth = 1.5
        badge.layer?.borderColor = NSColor.white.cgColor
        let title = NSTextField(labelWithString: row.title)
        title.font = .systemFont(ofSize: 13.5)
        title.textColor = row.tone == .quiet ? QQ.subtitle : QQ.title
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let subtitle = NSTextField(labelWithString: row.subtitle.map { "[\(row.status)] \($0)" } ?? "[\(row.status)]")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = QQ.subtitle
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let time = NSTextField(labelWithString: QQ.age(row.since, now: now))
        time.font = .systemFont(ofSize: 11)
        time.textColor = QQ.time
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        // QQ's unread bubble: a red dot on the right for anything waiting on you.
        let unread = NSView()
        unread.wantsLayer = true
        unread.layer?.backgroundColor = QQ.unread.cgColor
        unread.layer?.cornerRadius = 4.5
        unread.isHidden = row.tone != .attention
        for view in [avatar, initial, badge, title, subtitle, time, unread] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 54),
            avatar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12 + indent),
            avatar.centerYAnchor.constraint(equalTo: centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: 38), avatar.heightAnchor.constraint(equalToConstant: 38),
            initial.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
            initial.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            badge.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 1),
            badge.bottomAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 1),
            badge.widthAnchor.constraint(equalToConstant: 11), badge.heightAnchor.constraint(equalToConstant: 11),
            title.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 10),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            title.trailingAnchor.constraint(lessThanOrEqualTo: time.leadingAnchor, constant: -6),
            time.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            time.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: row.tone == .attention ? -28 : -12),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            unread.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            unread.centerYAnchor.constraint(equalTo: subtitle.centerYAnchor),
            unread.widthAnchor.constraint(equalToConstant: 9), unread.heightAnchor.constraint(equalToConstant: 9)
        ])
        toolTip = [row.title, row.subtitle, row.status].compactMap { $0 }.joined(separator: "\n")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
