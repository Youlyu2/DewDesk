import AppKit

private final class ReplyQueueButton: NSButton {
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

private final class ReplyQueueRows: NSStackView {
    override var isFlipped: Bool { true }
}

private final class ReplyQueueCard: NSView {
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1).setFill(); path.fill()
        NSColor(srgbRed: 0.867, green: 0.910, blue: 0.949, alpha: 1).setStroke(); path.stroke()
    }
}

/// Lists the Claude desktop conversations that are waiting for their person.
/// Opening one hands its link to the Claude app; ignoring one only hides it
/// here. The panel never answers, approves or changes a conversation.
final class ReplyQueuePanelController: NSWindowController {
    var onOpen: ((ReplyItem) -> Void)?
    var onDismiss: ((ReplyItem) -> Void)?
    var onRestore: (() -> Void)?

    private let summary = NSTextField(labelWithString: "")
    private let rows = ReplyQueueRows()
    private let footnote = NSTextField(wrappingLabelWithString:
        "「忽略」只在 DewDesk 里隐藏这一轮，不会改动会话；它有新一轮回复后会再出现。")
    private var restoreButton: NSButton!
    private var rendered: [ReplyItem]?
    private var renderedEarlier = 0
    private var renderedUnavailable: String?
    private var hasRendered = false
    private var waitingLabels: [String: (NSTextField, ReplyItem)] = [:]

    private static let ink = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
    private static let muted = NSColor(srgbRed: 0.533, green: 0.533, blue: 0.533, alpha: 1)
    private static func color(for kind: ReplyItem.Kind) -> NSColor {
        switch kind {
        case .approval: return NSColor(srgbRed: 0.70, green: 0.23, blue: 0.18, alpha: 1)
        case .blocked: return NSColor(srgbRed: 0.055, green: 0.545, blue: 0.878, alpha: 1)
        case .question: return NSColor(srgbRed: 0.055, green: 0.545, blue: 0.878, alpha: 1)
        case .finished: return muted
        }
    }

    init() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "待回复"
        window.contentMinSize = NSSize(width: 520, height: 360)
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

    /// One line for buttons, menus and the panel's own heading.
    static func summary(for items: [ReplyItem], at now: Date = Date()) -> String {
        let groups = ReplyItem.grouped(items, at: now)
        if items.isEmpty { return "没有等你回复的会话" }
        return [groups.current.isEmpty ? nil : "\(groups.current.count) 个会话等你回复",
                groups.finished.isEmpty ? nil : "\(groups.finished.count) 个做完待查看",
                groups.earlier.isEmpty ? nil : "\(groups.earlier.count) 个更早停下的"].compactMap { $0 }.joined(separator: " · ")
    }

    /// `unavailable` explains why there is no list at all; `hidden` is how
    /// many items the person has ignored.
    func update(items: [ReplyItem], unavailable: String?, hidden: Int, now: Date = Date()) {
        summary.stringValue = unavailable ?? Self.summary(for: items, at: now)
        restoreButton.title = "恢复已忽略（\(hidden)）"
        restoreButton.isHidden = hidden == 0
        // Sections first, so an item that ages out of "current" moves on its own.
        let groups = ReplyItem.grouped(items, at: now)
        let ordered = groups.current + groups.finished + groups.earlier
        if !hasRendered || rendered != ordered || renderedEarlier != groups.earlier.count || renderedUnavailable != unavailable {
            hasRendered = true; rendered = ordered; renderedEarlier = groups.earlier.count; renderedUnavailable = unavailable
            rebuild(groups, unavailable: unavailable)
        }
        for (label, item) in waitingLabels.values { label.stringValue = item.waited(at: now) }
    }

    private func buildInterface(in window: NSWindow) {
        let root = NSView()
        window.contentView = root
        summary.font = .systemFont(ofSize: 15, weight: .semibold)
        summary.textColor = Self.ink
        summary.identifier = NSUserInterfaceItemIdentifier("reply-summary")
        summary.lineBreakMode = .byTruncatingTail
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 8
        rows.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = rows
        footnote.font = .systemFont(ofSize: 11)
        footnote.textColor = Self.muted
        footnote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footnote.setContentHuggingPriority(.init(1), for: .horizontal)
        restoreButton = ReplyQueueButton("恢复已忽略（0）", identifier: "reply-restore") { [weak self] in self?.onRestore?() }
        restoreButton.isHidden = true
        let footer = NSStackView(views: [footnote, restoreButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 12
        for view in [summary, scroll, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            summary.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            summary.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            summary.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            rows.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            rows.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor, constant: -10)
        ])
    }

    private func rebuild(_ groups: (current: [ReplyItem], finished: [ReplyItem], earlier: [ReplyItem]), unavailable: String?) {
        for view in rows.arrangedSubviews { rows.removeArrangedSubview(view); view.removeFromSuperview() }
        waitingLabels.removeAll()
        func heading(_ text: String, _ identifier: String) {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = Self.muted
            label.identifier = NSUserInterfaceItemIdentifier(identifier)
            rows.addArrangedSubview(label)
        }
        guard unavailable == nil else { return }
        if !groups.current.isEmpty {
            heading("等你回复 · \(groups.current.count)", "reply-heading-reply")
            groups.current.forEach(addRow)
        }
        if !groups.finished.isEmpty {
            heading("做完了，之后你还没打开过 · \(groups.finished.count)", "reply-heading-finished")
            groups.finished.forEach(addRow)
        }
        if !groups.earlier.isEmpty {
            heading("三天前就停下、一直没回的 · \(groups.earlier.count)", "reply-heading-earlier")
            groups.earlier.forEach(addRow)
        }
    }

    private func addRow(_ item: ReplyItem) {
        let card = ReplyQueueCard()
        card.identifier = NSUserInterfaceItemIdentifier("reply-row:\(item.id)")
        card.translatesAutoresizingMaskIntoConstraints = false
        let tag = NSTextField(labelWithString: item.kindLabel)
        tag.font = .systemFont(ofSize: 10, weight: .semibold)
        tag.textColor = Self.color(for: item.kind)
        tag.identifier = NSUserInterfaceItemIdentifier("reply-kind:\(item.id)")
        tag.setContentCompressionResistancePriority(.required, for: .horizontal)
        let title = NSTextField(labelWithString: item.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = Self.ink
        title.lineBreakMode = .byTruncatingTail
        title.identifier = NSUserInterfaceItemIdentifier("reply-title:\(item.id)")
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.init(1), for: .horizontal)
        let waited = NSTextField(labelWithString: item.waited())
        waited.font = .systemFont(ofSize: 11)
        waited.textColor = Self.muted
        waited.identifier = NSUserInterfaceItemIdentifier("reply-waited:\(item.id)")
        waited.setContentCompressionResistancePriority(.required, for: .horizontal)
        waitingLabels[item.id] = (waited, item)
        let top = NSStackView(views: [tag, title, waited])
        top.orientation = .horizontal
        top.alignment = .firstBaseline
        top.spacing = 8
        let text = NSStackView(views: [top])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        // A stack view resists stretching through its own hugging priority.
        text.setHuggingPriority(.init(1), for: .horizontal)
        let detail = item.ask ?? (item.kind == .approval ? "有一个确认或提问对话框开着" : nil)
        if let detail {
            let ask = NSTextField(wrappingLabelWithString: detail)
            ask.font = .systemFont(ofSize: 12)
            ask.textColor = Self.muted
            ask.maximumNumberOfLines = 2
            ask.lineBreakMode = .byTruncatingTail
            ask.toolTip = detail
            ask.identifier = NSUserInterfaceItemIdentifier("reply-ask:\(item.id)")
            ask.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.addArrangedSubview(ask)
        }
        let open = ReplyQueueButton("打开", identifier: "reply-open:\(item.id)") { [weak self] in self?.onOpen?(item) }
        open.isEnabled = item.link != nil
        open.toolTip = "在 Claude 里打开这个会话"
        let dismiss = ReplyQueueButton("忽略", identifier: "reply-dismiss:\(item.id)") { [weak self] in self?.onDismiss?(item) }
        dismiss.toolTip = "这一轮不再列出"
        let buttons = NSStackView(views: [open, dismiss])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        buttons.setHuggingPriority(.required, for: .horizontal)
        let line = NSStackView(views: [text, buttons])
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = 12
        line.distribution = .fill
        line.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(line)
        rows.addArrangedSubview(card)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            line.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            line.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            line.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            top.widthAnchor.constraint(equalTo: text.widthAnchor),
            card.widthAnchor.constraint(equalTo: rows.widthAnchor)
        ])
    }
}

/// The same list as a submenu, for the menu bar icon and the main menu:
/// choosing a conversation opens it without bringing DewDesk forward.
final class ReplyQueueMenus: NSObject, NSMenuDelegate {
    static let maximumRows = 12
    var items: () -> [ReplyItem] = { [] }
    var unavailable: () -> String? = { nil }
    var onOpen: ((ReplyItem) -> Void)?
    var onShowPanel: (() -> Void)?
    private var roots: [NSMenuItem] = []

    /// Conversations that stopped recently and still need an answer.
    static func waiting(in items: [ReplyItem], at now: Date = Date()) -> Int {
        ReplyItem.grouped(items, at: now).current.count
    }

    static func title(for items: [ReplyItem], at now: Date = Date()) -> String {
        let reply = waiting(in: items, at: now)
        return reply > 0 ? "待回复（\(reply)）" : "待回复"
    }

    func makeItem() -> NSMenuItem {
        let root = NSMenuItem(title: "待回复", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "待回复")
        menu.autoenablesItems = false
        menu.delegate = self
        root.submenu = menu
        roots.append(root)
        populate(menu)
        return root
    }

    func refreshTitles(at now: Date = Date()) {
        let title = Self.title(for: items(), at: now)
        for root in roots where root.title != title { root.title = title }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { populate(menu) }

    func populate(_ menu: NSMenu, now: Date = Date()) {
        menu.removeAllItems()
        func info(_ title: String) {
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
        }
        if let reason = unavailable() { info(reason) }
        else {
            let groups = ReplyItem.grouped(items(), at: now)
            let all = groups.current + groups.finished, shown = Array(all.prefix(Self.maximumRows))
            if all.isEmpty { info(groups.earlier.isEmpty ? "没有等你回复的会话" : "近三天没有新的等你回复") }
            var section: Bool?
            for entry in shown {
                if section != entry.needsReply {
                    if section != nil { menu.addItem(.separator()) }
                    section = entry.needsReply
                    info(entry.needsReply ? "等你回复" : "做完待查看")
                }
                let title = "\(entry.kind == .finished ? "" : "\(entry.kindLabel) · ")\(String(entry.title.prefix(30))) · \(entry.waited(at: now))"
                let row = menu.addItem(withTitle: title, action: #selector(open(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = entry.id
                row.toolTip = entry.ask
                row.isEnabled = entry.link != nil
            }
            if all.count > shown.count { info("还有 \(all.count - shown.count) 个，见清单") }
            if !groups.earlier.isEmpty {
                if !all.isEmpty { menu.addItem(.separator()) }
                info("另有 \(groups.earlier.count) 个三天前就停下的，见清单")
            }
        }
        menu.addItem(.separator())
        let panel = menu.addItem(withTitle: "打开待回复清单…", action: #selector(showPanel), keyEquivalent: "3")
        panel.target = self
    }

    @objc private func open(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let item = items().first(where: { $0.id == id }) else { return }
        onOpen?(item)
    }
    @objc private func showPanel() { onShowPanel?() }
}
