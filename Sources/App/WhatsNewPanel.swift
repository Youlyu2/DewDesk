import AppKit

/// What changed recently and where to find it. The menu bar shows a pointer
/// to this list until it has been opened once; raise `revision` whenever the
/// entries change so that it shows again.
enum WhatsNew {
    static let revision = 2
    static let menuTitle = "这次更新了什么…"
    static let entries: [(title: String, detail: String)] = [
        ("竖排面板", "像经典 QQ 一样的竖长条面板（⌘5 开关）：最上面是等你回复的会话，下面每个项目一个分组，点一行直接进 Claude。拖到屏幕左、右或上边缘，鼠标离开就缩进去只留一条边，碰一下边又滑出来；藏着的时候有新会话等你，那条边会闪。"),
        ("项目", "待办变成了项目，都在竖排面板里：项目就是 Claude 侧边栏的分组，每个项目有统筹会话和子任务。右键一行或一个项目标题就能开始、归类、设统筹、完成；底部输入框随手记一件事，会自动归到方向。"),
        ("待回复", "菜单栏图标旁的数字，是近三天停下来等你回复的 Claude 会话数。在菜单的「待回复」里点一行就进那个会话，⌘3 打开完整清单。"),
        ("小人会朝你挥手", "有会话新开始等你回复时，房间里的人挥一下手。"),
        ("仓库同步", "菜单里的「仓库」（⌘4）：一键拉取所有仓库，看哪些工作区落后或有改动；没有本地提交也没有改动的分支可以一键快进。"),
        ("开发机", "菜单里的「开发机」：每 15 分钟看一眼远程机器上的 Claude 有没有在跑、登录还有几天过期。"),
        ("用电池时会睡眠", "「电脑休眠」里可以选用电池闲置几分钟后睡眠，不再被 Claude 的远程控制一直顶着不睡。"),
        ("点屏幕进会话", "点房间里某块屏幕，直接在 Claude 里打开那个会话。"),
        ("优先级 P0 / P1 / P2", "门外待办按 P0、P1、P2 和讨论热度排队，P0 的卡片是红框。")
    ]
}

final class WhatsNewPanelController: NSWindowController {
    init() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 520, height: 470),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "这次更新"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = NSColor(srgbRed: 0.949, green: 0.973, blue: 0.992, alpha: 1)
        window.center()
        let ink = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
        let muted = NSColor(srgbRed: 0.533, green: 0.533, blue: 0.533, alpha: 1)
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 12
        for (index, entry) in WhatsNew.entries.enumerated() {
            let title = NSTextField(labelWithString: entry.title)
            title.font = .systemFont(ofSize: 13, weight: .semibold)
            title.textColor = ink
            title.identifier = NSUserInterfaceItemIdentifier("whats-new-title:\(index)")
            let detail = NSTextField(wrappingLabelWithString: entry.detail)
            detail.font = .systemFont(ofSize: 12)
            detail.textColor = muted
            detail.preferredMaxLayoutWidth = 472
            let row = NSStackView(views: [title, detail])
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 3
            rows.addArrangedSubview(row)
        }
        rows.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        window.contentView = root
        root.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            rows.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            rows.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            rows.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -20)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
