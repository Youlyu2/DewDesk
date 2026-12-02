import AppKit

private final class WorkbenchButton: NSButton {
    var handler: (() -> Void)?
    convenience init(_ title: String, identifier: String, handler: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.identifier = NSUserInterfaceItemIdentifier(identifier)
        self.handler = handler
        bezelStyle = .rounded
        controlSize = .small
        font = .systemFont(ofSize: 11, weight: .medium)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        target = self
        action = #selector(invoke)
    }
    @objc private func invoke() { handler?() }
}

private final class WorkbenchRows: NSStackView {
    override var isFlipped: Bool { true }
}

/// Every git project the person's Claude conversations work in, grouped by
/// repository. Fetching is additive; the only thing that moves a working copy
/// is a fast-forward of a clean branch, and only when the person asks.
final class ProjectSyncPanelController: NSWindowController {
    var onSync: (() -> Void)?
    var onFastForward: ((ProjectCheckout) -> Void)?
    var onFastForwardAll: (() -> Void)?
    var onReveal: ((ProjectCheckout) -> Void)?

    private let headline = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let rows = WorkbenchRows()
    private var syncButton: NSButton!
    private var forwardAllButton: NSButton!
    private var rendered: [ProjectRepository]?
    private var renderedBusy: Bool?

    private static let ink = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
    private static let muted = NSColor(srgbRed: 0.533, green: 0.533, blue: 0.533, alpha: 1)
    private static let blue = NSColor(srgbRed: 0.055, green: 0.545, blue: 0.878, alpha: 1)
    private static let red = NSColor(srgbRed: 0.969, green: 0.298, blue: 0.192, alpha: 1)

    init() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 680, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "仓库"
        window.contentMinSize = NSSize(width: 560, height: 360)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = NSColor(srgbRed: 0.949, green: 0.973, blue: 0.992, alpha: 1)
        window.center()
        buildInterface(in: window)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    static func activityText(_ activity: ProjectSyncController.Activity) -> String? {
        switch activity {
        case .idle: return nil
        case .scanning: return "正在查看各个项目…"
        case .fetching(let done, let total): return "正在拉取 \(done)/\(total)…"
        case .fastForwarding(let name): return "正在快进 \(name)…"
        }
    }

    static func fetched(_ date: Date?, now: Date) -> String {
        guard let date else { return "还没拉取过" }
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 90 { return "刚刚拉取" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前拉取" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前拉取" }
        return "\(Int(seconds / 86_400)) 天前拉取"
    }

    func update(repositories: [ProjectRepository], headline text: String, activity: ProjectSyncController.Activity,
                message: String?, now: Date = Date()) {
        headline.stringValue = text
        let busy = activity != .idle
        status.stringValue = Self.activityText(activity) ?? message ?? ""
        let ready = repositories.flatMap(\.checkouts).filter(\.canFastForward).count
        syncButton.isEnabled = !busy
        forwardAllButton.title = "全部快进（\(ready)）"
        forwardAllButton.isEnabled = !busy && ready > 0
        forwardAllButton.isHidden = ready == 0
        guard rendered != repositories || renderedBusy != busy else { return }
        rendered = repositories; renderedBusy = busy
        for view in rows.arrangedSubviews { rows.removeArrangedSubview(view); view.removeFromSuperview() }
        for repository in repositories { add(repository, busy: busy, now: now) }
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, identifier: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.identifier = NSUserInterfaceItemIdentifier(identifier)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    private func add(_ repository: ProjectRepository, busy: Bool, now: Date) {
        let title = label("\(repository.name) · \(repository.checkouts.count) 个工作区 · \(Self.fetched(repository.fetchedAt, now: now))",
                          size: 12, weight: .semibold, color: Self.ink, identifier: "project-repository:\(repository.name)")
        rows.addArrangedSubview(title)
        rows.setCustomSpacing(4, after: title)
        if let error = repository.fetchError {
            let failed = label("上次拉取失败：\(error)", size: 11, color: Self.red, identifier: "project-error:\(repository.name)")
            failed.toolTip = error
            rows.addArrangedSubview(failed)
            rows.setCustomSpacing(4, after: failed)
        }
        let attention = repository.attention
        for checkout in attention {
            let name = label(checkout.name, size: 12, weight: .medium, color: Self.ink, identifier: "project-name:\(checkout.path)")
            name.toolTip = checkout.path
            let detail = label("\(checkout.branchLabel) · \(checkout.summary)", size: 11,
                               color: checkout.behind > 0 ? Self.blue : Self.muted, identifier: "project-summary:\(checkout.path)")
            detail.toolTip = "\(checkout.branchLabel)\n\(checkout.summary)"
            detail.setContentHuggingPriority(.init(1), for: .horizontal)
            let line = NSStackView(views: [name, detail])
            line.orientation = .horizontal
            line.alignment = .firstBaseline
            line.spacing = 10
            if checkout.canFastForward {
                let forward = WorkbenchButton("快进 \(checkout.behind)", identifier: "project-forward:\(checkout.path)") { [weak self] in
                    self?.onFastForward?(checkout)
                }
                forward.isEnabled = !busy
                forward.toolTip = "把这个干净的分支移到 \(checkout.upstream ?? "上游")；有本地提交或未提交改动时不会出现这个按钮"
                line.addArrangedSubview(forward)
            }
            let reveal = WorkbenchButton("目录", identifier: "project-reveal:\(checkout.path)") { [weak self] in self?.onReveal?(checkout) }
            reveal.toolTip = checkout.path
            line.addArrangedSubview(reveal)
            line.translatesAutoresizingMaskIntoConstraints = false
            rows.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            rows.setCustomSpacing(4, after: line)
        }
        let level = repository.checkouts.count - attention.count
        if level > 0 {
            let rest = label(attention.isEmpty ? "全部与远端一致" : "另有 \(level) 个与远端一致", size: 11, color: Self.muted,
                             identifier: "project-level:\(repository.name)")
            rows.addArrangedSubview(rest)
        }
        if let last = rows.arrangedSubviews.last { rows.setCustomSpacing(16, after: last) }
    }

    private func buildInterface(in window: NSWindow) {
        let root = NSView()
        window.contentView = root
        headline.font = .systemFont(ofSize: 15, weight: .semibold)
        headline.textColor = Self.ink
        headline.lineBreakMode = .byTruncatingTail
        headline.identifier = NSUserInterfaceItemIdentifier("project-headline")
        headline.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headline.setContentHuggingPriority(.init(1), for: .horizontal)
        status.font = .systemFont(ofSize: 11)
        status.textColor = Self.muted
        status.lineBreakMode = .byTruncatingTail
        status.identifier = NSUserInterfaceItemIdentifier("project-status")
        syncButton = WorkbenchButton("同步全部", identifier: "project-sync") { [weak self] in self?.onSync?() }
        syncButton.toolTip = "从远端拉取每个仓库的新提交。不合并、不改动任何文件"
        forwardAllButton = WorkbenchButton("全部快进（0）", identifier: "project-forward-all") { [weak self] in self?.onFastForwardAll?() }
        forwardAllButton.toolTip = "只移动没有本地提交、也没有未提交改动的分支"
        let top = NSStackView(views: [headline, forwardAllButton, syncButton])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 8
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 6
        rows.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = rows
        let footnote = NSTextField(wrappingLabelWithString:
            "仓库来自最近 30 天 Claude 会话工作的文件夹。「同步全部」只拉取，不动你的文件；「快进」只对没有本地提交、没有未提交改动的分支生效，其余情况留给你自己处理。")
        footnote.font = .systemFont(ofSize: 11)
        footnote.textColor = Self.muted
        for view in [top, status, scroll, footnote] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            top.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            status.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            status.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            status.heightAnchor.constraint(equalToConstant: 15),
            scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: footnote.topAnchor, constant: -12),
            footnote.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footnote.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footnote.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            rows.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            rows.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor, constant: -10)
        ])
    }
}

/// Projects and development machines as submenus of the menu bar icon and
/// the main menu. Opening a submenu refreshes what it shows.
final class WorkbenchMenus: NSObject, NSMenuDelegate {
    static let maximumProjectRows = 8
    let projects: ProjectSyncController
    let machines: DevMachineMonitor
    var onShowProjects: (() -> Void)?
    var onEditMachines: (() -> Void)?
    private var projectRoots: [NSMenuItem] = []
    private var machineRoots: [NSMenuItem] = []

    init(projects: ProjectSyncController, machines: DevMachineMonitor) {
        self.projects = projects
        self.machines = machines
    }

    static func projectTitle(behind: Int) -> String { behind > 0 ? "仓库（\(behind) 个落后）" : "仓库" }
    static func machineTitle(attention: String?) -> String { attention.map { "开发机（\($0)）" } ?? "开发机" }

    func makeProjectItem() -> NSMenuItem { make("仓库", into: &projectRoots) }
    func makeMachineItem() -> NSMenuItem { make("开发机", into: &machineRoots) }

    private func make(_ title: String, into roots: inout [NSMenuItem]) -> NSMenuItem {
        let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        menu.delegate = self
        root.submenu = menu
        roots.append(root)
        return root
    }

    func refresh() {
        let projectTitle = Self.projectTitle(behind: projects.behindCount)
        for root in projectRoots {
            if root.title != projectTitle { root.title = projectTitle }
            if let menu = root.submenu { populateProjects(menu) }
        }
        let machineTitle = Self.machineTitle(attention: machines.attention)
        for root in machineRoots {
            if root.title != machineTitle { root.title = machineTitle }
            if let menu = root.submenu { populateMachines(menu) }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if projectRoots.contains(where: { $0.submenu === menu }) {
            // A look at the menu is a reason to read the folders again, but not every time.
            projects.refresh(maximumAge: 120)
            populateProjects(menu)
        } else { populateMachines(menu) }
    }

    private func info(_ title: String, in menu: NSMenu, tip: String? = nil) {
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.toolTip = tip
    }

    func populateProjects(_ menu: NSMenu) {
        menu.removeAllItems()
        info(ProjectSyncPanelController.activityText(projects.activity) ?? projects.headline, in: menu)
        if let message = projects.message, !projects.isBusy { info(message, in: menu) }
        menu.addItem(.separator())
        let sync = menu.addItem(withTitle: "同步全部（只拉取，不动文件）", action: #selector(syncAll), keyEquivalent: "")
        sync.target = self
        sync.isEnabled = !projects.isBusy
        let ready = projects.repositories.flatMap(\.checkouts).filter(\.canFastForward).count
        if ready > 0 {
            let forward = menu.addItem(withTitle: "快进 \(ready) 个干净的分支", action: #selector(fastForwardAll), keyEquivalent: "")
            forward.target = self
            forward.isEnabled = !projects.isBusy
        }
        let attention = projects.repositories.flatMap { repository in repository.attention.map { (repository, $0) } }
        if !attention.isEmpty { menu.addItem(.separator()) }
        for (repository, checkout) in attention.prefix(Self.maximumProjectRows) {
            let prefix = checkout.name == repository.name ? "" : "\(repository.name) / "
            info("\(prefix)\(checkout.name) · \(checkout.summary)", in: menu, tip: "\(checkout.branchLabel)\n\(checkout.path)")
        }
        if attention.count > Self.maximumProjectRows { info("还有 \(attention.count - Self.maximumProjectRows) 个，见清单", in: menu) }
        menu.addItem(.separator())
        let panel = menu.addItem(withTitle: "打开仓库清单…", action: #selector(showProjects), keyEquivalent: "4")
        panel.target = self
    }

    func populateMachines(_ menu: NSMenu, now: Date = Date()) {
        menu.removeAllItems()
        if let error = machines.configError { info(error, in: menu) }
        if machines.machines.isEmpty, machines.configError == nil { info("还没有添加开发机", in: menu) }
        for machine in machines.machines {
            let health = machines.health[machine.ssh]
            let dot = health.map { $0.level == .ok ? "🟢" : $0.level == .idle ? "🟡" : "🔴" } ?? "⚪️"
            info("\(dot) \(machine.name) · \(health?.summary ?? (machines.isChecking ? "正在检查…" : "还没检查"))", in: menu, tip: machine.ssh)
            if let health {
                let details = [health.details(at: now), health.warning(at: now)].compactMap { $0 }.filter { !$0.isEmpty }
                if !details.isEmpty { info("     " + details.joined(separator: " · "), in: menu) }
            }
            let keep = menu.addItem(withTitle: "     没有会话时自动拉起一个（tmux + 远程控制）", action: #selector(toggleKeepAlive(_:)), keyEquivalent: "")
            keep.target = self
            keep.representedObject = machine.ssh
            keep.state = machine.keepAlive == true ? .on : .off
            keep.toolTip = "开启后，检查发现这台机器上没有 Claude 会话时，会在 tmux 会话 \(DevMachineMonitor.keeperSession) 里启动 claude --remote-control。默认关闭。"
        }
        menu.addItem(.separator())
        let check = menu.addItem(withTitle: machines.isChecking ? "正在检查…" : "立即检查", action: #selector(checkMachines), keyEquivalent: "")
        check.target = self
        check.isEnabled = !machines.isChecking && !machines.machines.isEmpty
        let edit = menu.addItem(withTitle: "编辑开发机列表…", action: #selector(editMachines), keyEquivalent: "")
        edit.target = self
    }

    @objc private func syncAll() { projects.syncAll() }
    @objc private func fastForwardAll() { projects.fastForwardAll() }
    @objc private func showProjects() { onShowProjects?() }
    @objc private func checkMachines() { machines.checkNow() }
    @objc private func editMachines() { onEditMachines?() }
    @objc private func toggleKeepAlive(_ sender: NSMenuItem) {
        guard let ssh = sender.representedObject as? String else { return }
        do {
            try machines.setKeepAlive(sender.state != .on, for: ssh)
            machines.checkNow()
        } catch { NSSound.beep() }
    }
}
