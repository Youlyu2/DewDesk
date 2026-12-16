import AppKit
import SwiftUI

/// What the island shows. The controller owns the store and copies what the
/// view needs into this model after every change.
final class IslandViewModel: ObservableObject {
    @Published var sessions: [IslandSession] = []
    @Published var requests: [IslandRequest] = []
    @Published var expanded = false
    @Published var notchWidth: CGFloat = 0
    @Published var barHeight: CGFloat = 32
    @Published var now = Date()
    /// A short flash on the collapsed bar ("✓ 某某完成").
    @Published var flash: String?
    @Published var hooksMissing = false
    @Published var soundsOn = true
    /// The tallest the expanded island may get on this screen; anything
    /// longer scrolls inside it so the header and buttons stay on screen.
    @Published var maxHeight: CGFloat = 640
    /// The expanded content's own height, reported by the view.
    var contentHeight: CGFloat = 0 { didSet { if abs(contentHeight - oldValue) > 0.5 { onContentHeight?() } } }
    var onContentHeight: (() -> Void)?

    var runningCount: Int { sessions.filter { $0.status == .running }.count }
    var attentionCount: Int {
        Set(sessions.filter(\.needsAttention).map(\.id)).union(requests.map(\.sessionKey)).count
    }

    var onDecide: ((UUID, IslandDecision) -> Void)?
    var onOpen: ((IslandSession) -> Void)?
    var onHover: ((Bool) -> Void)?
    var onCollapse: (() -> Void)?
    var onInstall: (() -> Void)?
    var onClearFinished: (() -> Void)?
    var onToggleSound: (() -> Void)?
    var onEditAutoApprove: (() -> Void)?

    func session(for request: IslandRequest) -> IslandSession? { sessions.first { $0.id == request.sessionKey } }
}

/// The black capsule hanging from the top of the screen, like the notch.
final class IslandPanelController {
    let model = IslandViewModel()
    private let panel: NSPanel
    private let host: IslandHostingView
    private var screen: NSScreen?

    static let collapsedSide: CGFloat = 78
    static let expandedWidth: CGFloat = 580

    init() {
        host = IslandHostingView(rootView: IslandRootView(model: model))
        panel = IslandNSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 32),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = host
        host.wantsLayer = true
        // The panel's size is ours to set; SwiftUI must not resize the window.
        host.sizingOptions = []
        model.onContentHeight = { [weak self] in self?.relayout(animated: false) }
    }

    var isVisible: Bool { panel.isVisible }
    /// For tests: the window and its content.
    var window: NSWindow { panel }

    func show(on screen: NSScreen?) {
        self.screen = screen ?? Self.preferredScreen()
        relayout(animated: false)
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }

    /// At most 640 pt, and never more than 70% of the screen below the menu bar.
    static func maxHeight(on screen: NSScreen) -> CGFloat {
        min(640, max(240, (screen.visibleFrame.height * 0.7).rounded(.down)))
    }

    static func preferredScreen() -> NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// Sizes the panel to its content, anchored at the top centre of the screen.
    func relayout(animated: Bool = true) {
        guard let screen = screen ?? Self.preferredScreen() else { return }
        let top = screen.safeAreaInsets.top
        let notch: CGFloat
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea, top > 0 {
            notch = max(0, screen.frame.width - left.width - right.width)
        } else {
            notch = 0
        }
        if model.notchWidth != notch { model.notchWidth = notch }
        let bar = top > 0 ? top : max(24, NSStatusBar.system.thickness)
        if model.barHeight != bar { model.barHeight = bar }
        // The panel's shoulders reach out past its body into the menu bar.
        let body = model.expanded ? Self.expandedWidth : max(notch, 120) + 2 * Self.collapsedSide
        let width = body + 2 * IslandShape.shoulder(expanded: model.expanded)
        // The view reports its height once laid out at the new width; until
        // then the panel keeps a generous size so nothing is cut off.
        let limit = Self.maxHeight(on: screen)
        if model.maxHeight != limit { model.maxHeight = limit }
        let height = model.expanded ? min(max(model.contentHeight, bar + 40), limit) : bar
        let frame = NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - height, width: width, height: height)
        guard frame != panel.frame else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }
}

/// The first click on the island acts at once, without first focusing it.
final class IslandHostingView: NSHostingView<IslandRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Lets text fields on a card take typing without activating DewDesk's windows.
private final class IslandNSPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Views

struct IslandHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The notch silhouette: a flat top that reaches out into the menu bar
/// through two curved shoulders, and soft continuous corners at the bottom.
struct IslandShape: Shape {
    var shoulder: CGFloat
    var bottomRadius: CGFloat

    static func shoulder(expanded: Bool) -> CGFloat { expanded ? 14 : 5 }

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(shoulder, bottomRadius) }
        set { shoulder = newValue.first; bottomRadius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let s = shoulder
        let left = rect.minX + s, right = rect.maxX - s
        let r = min(bottomRadius, (right - left) / 4, rect.height / 2)
        let k: CGFloat = 0.62
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addCurve(to: CGPoint(x: right, y: rect.minY + s),
                   control1: CGPoint(x: right + s * 0.35, y: rect.minY), control2: CGPoint(x: right, y: rect.minY + s * 0.35))
        p.addLine(to: CGPoint(x: right, y: rect.maxY - r))
        p.addCurve(to: CGPoint(x: right - r, y: rect.maxY),
                   control1: CGPoint(x: right, y: rect.maxY - r * (1 - k)), control2: CGPoint(x: right - r * (1 - k), y: rect.maxY))
        p.addLine(to: CGPoint(x: left + r, y: rect.maxY))
        p.addCurve(to: CGPoint(x: left, y: rect.maxY - r),
                   control1: CGPoint(x: left + r * (1 - k), y: rect.maxY), control2: CGPoint(x: left, y: rect.maxY - r * (1 - k)))
        p.addLine(to: CGPoint(x: left, y: rect.minY + s))
        p.addCurve(to: CGPoint(x: rect.minX, y: rect.minY),
                   control1: CGPoint(x: left, y: rect.minY + s * 0.35), control2: CGPoint(x: left - s * 0.35, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

struct IslandRootView: View {
    @ObservedObject var model: IslandViewModel

    var body: some View {
        let shoulder = IslandShape.shoulder(expanded: model.expanded)
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if model.expanded { IslandExpandedView(model: model) } else { IslandCollapsedBar(model: model) }
            }
            .padding(.horizontal, shoulder)
            .frame(maxWidth: .infinity, alignment: .top)
            .background(IslandShape(shoulder: shoulder, bottomRadius: model.expanded ? 24 : 12).fill(Color.black))
            .contentShape(Rectangle())
            .onHover { model.onHover?($0) }
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: IslandHeightKey.self, value: proxy.size.height)
            })
            .onPreferenceChange(IslandHeightKey.self) { height in
                if model.expanded { model.contentHeight = height }
            }
            // The window is sized to the content; any slack stays below it.
            Spacer(minLength: 0)
        }
        .environment(\.colorScheme, .dark)
    }
}

enum IslandStyle {
    static let green = Color(red: 0.3, green: 0.85, blue: 0.4)
    static let brightGreen = Color(red: 0.4, green: 1.0, blue: 0.5)
    static let buttonGreen = Color(red: 0.16, green: 0.5, blue: 0.24)
    static let orange = Color(red: 1.0, green: 0.7, blue: 0.28)
    static let red = Color(red: 1.0, green: 0.4, blue: 0.4)
    static let blue = Color(red: 0.45, green: 0.72, blue: 1.0)
    static let card = Color(white: 0.075)
    static let well = Color(white: 0.11)
    static let dim = Color(white: 0.55)
    static let text = Color(white: 0.88)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight, design: .monospaced) }

    static func accent(_ status: IslandSession.Status, pending: Bool) -> Color {
        if pending { return orange }
        switch status {
        case .running: return green
        case .waiting: return orange
        case .failed: return red
        case .completed, .idle: return Color(white: 0.32)
        }
    }

    static func source(_ source: IslandSource) -> Color {
        source == .claude ? Color(red: 0.85, green: 0.47, blue: 0.34) : Color(red: 0.6, green: 0.62, blue: 1.0)
    }
}

/// Small tag: 运行中 / 待处理 / 权限请求 …
struct IslandPill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.system(size: 10.5, weight: .bold))
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .foregroundColor(color)
            .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
    }
}

/// App icon and name of where the session runs (Claude, Codex, iTerm2 …).
struct IslandTerminalBadge: View {
    let session: IslandSession
    private static var cache: [String: (String, NSImage?)] = [:]

    /// Names as people call these apps (the Codex app's bundle is named ChatGPT on disk).
    static let names = ["com.anthropic.claudefordesktop": "Claude", "com.openai.codex": "Codex",
                        "com.googlecode.iterm2": "iTerm2", "com.apple.Terminal": "Terminal",
                        "com.microsoft.VSCode": "VS Code", "com.mitchellh.ghostty": "Ghostty",
                        "dev.warp.Warp-Stable": "Warp", "com.todesktop.230313mzl4w4u92": "Cursor"]

    static func info(_ bundle: String?) -> (String, NSImage?)? {
        guard let bundle else { return nil }
        if let hit = cache[bundle] { return hit.0.isEmpty ? nil : hit }
        var value: (String, NSImage?) = (names[bundle] ?? "", nil)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
            if value.0.isEmpty {
                value.0 = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            }
            value.1 = NSWorkspace.shared.icon(forFile: url.path)
        }
        cache[bundle] = value
        return value.0.isEmpty ? nil : value
    }

    var body: some View {
        let bundle = session.termBundle ?? IslandText.terminalBundle(forProgram: session.termProgram)
        if let (name, icon) = Self.info(bundle) {
            HStack(spacing: 4) {
                if let icon { Image(nsImage: icon).resizable().frame(width: 13, height: 13) }
                Text(name).font(IslandStyle.mono(10.5, .medium)).foregroundColor(IslandStyle.dim).lineLimit(1)
            }
            .frame(maxWidth: 96, alignment: .trailing)
        }
    }
}

struct IslandBranch: View {
    let session: IslandSession
    var body: some View {
        HStack(spacing: 3) {
            Text(session.projectName).foregroundColor(Color(white: 0.7))
            if let branch = session.branch {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 9.5, weight: .semibold))
                Text(branch)
            }
        }
        .font(IslandStyle.mono(11, .medium)).foregroundColor(IslandStyle.dim).lineLimit(1).truncationMode(.middle)
    }
}

// MARK: Mascot

/// DewDesk's little worker, in pixels: hoodie in the agent's colour; types
/// while working, waves an "!" when it needs you, smiles when done, dozes idle.
struct IslandMascot: View {
    enum Mood { case working, attention, done, idle, failed }
    let mood: Mood
    var tint: Color = IslandStyle.source(.claude)

    private static let face = [
        "...HHHHHH...",
        "..HHHHHHHH..",
        "..HSSSSSSH..",
        "..SSSSSSSS..",
        "..SSSSSSSS..",
        "...SSSSSS...",
        ".CCCCCCCCCC.",
        "CCCCCCCCCCCC",
        "CCCCCCCCCCCC",
    ]

    var body: some View {
        TimelineView(.periodic(from: .now, by: mood == .idle ? 0.6 : 0.2)) { context in
            let tick = Int(context.date.timeIntervalSinceReferenceDate * (mood == .idle ? 1.6 : 5))
            if let frame = Self.frame(mood: mood, tint: tint, phase: Self.phase(mood, tick: tick)) {
                // One bitmap pixel per art pixel, scaled up without smoothing.
                Image(decorative: frame, scale: 1).interpolation(.none).resizable().aspectRatio(contentMode: .fit)
            }
        }
    }

    /// The few distinct poses each mood cycles through.
    static func phase(_ mood: Mood, tick: Int) -> Int {
        switch mood {
        case .working: return tick % 2
        case .attention: return tick % 4 < 3 ? 0 : 1
        case .idle: return tick % 3
        case .done, .failed: return 0
        }
    }

    private struct FrameKey: Hashable { let mood: Mood; let tint: Color; let phase: Int }
    /// At most 5 moods x 3 phases x 2 tints: each a 12x12 bitmap, under 1 KB.
    /// Redrawing a vector Canvas several times a second instead kept about
    /// 100 MB of GPU buffers alive in SwiftUI's renderer.
    private static var frames: [FrameKey: CGImage] = [:]

    static func frame(mood: Mood, tint: Color, phase: Int) -> CGImage? {
        let key = FrameKey(mood: mood, tint: tint, phase: phase)
        if let cached = frames[key] { return cached }
        guard let image = render(mood: mood, tint: tint, phase: phase) else { return nil }
        if frames.count > 64 { frames.removeAll() }
        frames[key] = image
        return image
    }

    private static func render(mood: Mood, tint: Color, phase: Int) -> CGImage? {
        let side = 12
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Art rows run from -2 (above the head) to 9 (the laptop), top down.
        func px(_ x: Int, _ y: Int, _ color: Color) {
            let row = y + 2
            guard (0..<side).contains(x), (0..<side).contains(row) else { return }
            ctx.setFillColor(NSColor(color).usingColorSpace(.sRGB)?.cgColor ?? CGColor(gray: 0, alpha: 1))
            ctx.fill(CGRect(x: x, y: side - 1 - row, width: 1, height: 1))
        }
        let hair = Color(red: 0.24, green: 0.16, blue: 0.12)
        let skin = Color(red: 1.0, green: 0.82, blue: 0.66)
        let ink = Color(white: 0.08)
        let bob = mood == .working && phase == 0 ? 1 : 0
        for (y, row) in face.enumerated() {
            for (x, cell) in row.enumerated() {
                let lift = y < 6 ? bob : 0
                switch cell {
                case "H": px(x, y + lift, hair)
                case "S": px(x, y + lift, skin)
                case "C": px(x, y, tint)
                default: break
                }
            }
        }
        // Eyes and mouth by mood.
        let eyeY = 3 + bob
        switch mood {
        case .working:
            px(4, eyeY + 1, ink); px(7, eyeY + 1, ink)          // looking down at the keys
        case .attention:
            px(4, eyeY, ink); px(7, eyeY, ink); px(5, eyeY + 2, ink); px(6, eyeY + 2, ink)
        case .done:
            px(3, eyeY, ink); px(4, eyeY - 1, ink); px(5, eyeY, ink)   // ^ ^
            px(6, eyeY, ink); px(7, eyeY - 1, ink); px(8, eyeY, ink)
            px(5, eyeY + 2, Color(red: 0.85, green: 0.4, blue: 0.4)); px(6, eyeY + 2, Color(red: 0.85, green: 0.4, blue: 0.4))
        case .idle:
            px(4, eyeY + 1, ink); px(5, eyeY + 1, ink); px(6, eyeY + 1, ink); px(7, eyeY + 1, ink)
        case .failed:
            px(4, eyeY, ink); px(7, eyeY, ink); px(5, eyeY + 2, ink); px(6, eyeY + 2, ink); px(4, eyeY + 2, ink); px(7, eyeY + 2, ink)
        }
        switch mood {
        case .working:
            // Hands tapping on a laptop.
            let laptop = Color(white: 0.6)
            for x in 2...9 { px(x, 9, laptop) }
            px(phase == 0 ? 3 : 4, 8, skin); px(phase == 0 ? 8 : 7, 8, skin)
        case .attention:
            if phase == 0 { px(11, -2, IslandStyle.orange); px(11, -1, IslandStyle.orange); px(11, 1, IslandStyle.orange) }
        case .idle:
            let z = phase
            px(10, -1 - z, Color(white: 0.6)); px(11, -1 - z, Color(white: 0.6))
        case .failed:
            px(11, -1, IslandStyle.red); px(10, -2, IslandStyle.red); px(10, 0, IslandStyle.red); px(9, -1, IslandStyle.red)
        case .done:
            break
        }
        return ctx.makeImage()
    }

    static func mood(_ session: IslandSession, pending: Bool) -> Mood {
        if pending { return .attention }
        switch session.status {
        case .running: return .working
        case .waiting: return .attention
        case .completed: return .done
        case .failed: return .failed
        case .idle: return .idle
        }
    }
}

struct IslandPulse: View {
    var color: Color = IslandStyle.green
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.18)) { context in
            let tick = Int(context.date.timeIntervalSinceReferenceDate * 5.5)
            HStack(spacing: 3) {
                ForEach(0..<3) { index in
                    RoundedRectangle(cornerRadius: 1).fill(color.opacity(index == tick % 3 ? 1 : 0.28)).frame(width: 4, height: 4)
                }
            }
        }
    }
}

// MARK: Collapsed

struct IslandCollapsedBar: View {
    @ObservedObject var model: IslandViewModel

    var body: some View {
        HStack(spacing: 6) {
            IslandMascot(mood: mood, tint: tint).frame(width: 20, height: 20)
            if model.runningCount > 0 && model.attentionCount == 0 {
                Text("\(model.runningCount)").font(IslandStyle.mono(12, .bold)).foregroundColor(IslandStyle.green)
            }
            Spacer(minLength: max(model.notchWidth, 20))
            trailing
        }
        .padding(.horizontal, 12)
        .frame(height: model.barHeight)
    }

    private var lead: IslandSession? { model.sessions.first }
    private var tint: Color { IslandStyle.source(lead?.source ?? .claude) }
    private var mood: IslandMascot.Mood {
        if model.attentionCount > 0 { return .attention }
        if model.runningCount > 0 { return .working }
        if model.flash != nil { return .done }
        return .idle
    }

    @ViewBuilder private var trailing: some View {
        if model.attentionCount > 0 {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark").font(.system(size: 10, weight: .heavy))
                Text("\(model.attentionCount)").font(IslandStyle.mono(12, .bold))
            }
            .foregroundColor(.black)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(IslandStyle.orange, in: Capsule())
        } else if let flash = model.flash {
            Text(flash).font(.system(size: 11, weight: .semibold)).foregroundColor(IslandStyle.green).lineLimit(1)
        } else if model.runningCount > 0 {
            IslandPulse()
        } else if !model.sessions.isEmpty {
            Text("\(model.sessions.count)").font(IslandStyle.mono(11, .medium)).foregroundColor(IslandStyle.dim)
        }
    }
}

// MARK: Expanded

struct IslandExpandedView: View {
    @ObservedObject var model: IslandViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            DashedLine().stroke(Color(white: 0.22), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .frame(height: 1).padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 8) {
                if let request = model.requests.first {
                    IslandRequestCard(request: request, session: model.session(for: request),
                                      queued: model.requests.count - 1, model: model)
                        .id(request.id)
                } else {
                    if model.hooksMissing {
                        Button(action: { model.onInstall?() }) {
                            HStack(spacing: 6) {
                                Image(systemName: "link.badge.plus")
                                Text("还没接入 Claude Code / Codex，点这里接入").underline()
                            }
                            .font(.system(size: 12, weight: .medium)).foregroundColor(IslandStyle.blue)
                        }.buttonStyle(.plain).padding(.horizontal, 4)
                    }
                    if model.sessions.isEmpty {
                        HStack(spacing: 10) {
                            IslandMascot(mood: .idle).frame(width: 28, height: 28)
                            Text("没有进行中的 Claude Code / Codex 会话").font(.system(size: 12)).foregroundColor(IslandStyle.dim)
                        }.padding(.vertical, 10).padding(.horizontal, 6)
                    } else {
                        let limit = 6
                        IslandScrollArea(maxHeight: model.maxHeight - 90) {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(model.sessions.prefix(limit)) { session in
                                    IslandSessionCard(session: session, now: model.now,
                                                      pending: model.requests.contains { $0.sessionKey == session.id })
                                        .onTapGesture { model.onOpen?(session) }
                                }
                            }
                        }
                        if model.sessions.count > limit {
                            Text("还有 \(model.sessions.count - limit) 个会话").font(IslandStyle.mono(10.5)).foregroundColor(IslandStyle.dim)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .padding(.top, 10)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                IslandMascot(mood: model.attentionCount > 0 ? .attention : (model.runningCount > 0 ? .working : .idle),
                              tint: IslandStyle.source(model.sessions.first?.source ?? .claude))
                    .frame(width: 18, height: 18)
                if model.runningCount > 0 {
                    Text("\(model.runningCount) 运行").font(IslandStyle.mono(10.5, .bold)).foregroundColor(IslandStyle.green)
                }
                if model.attentionCount > 0 {
                    Text("\(model.attentionCount) 待处理").font(IslandStyle.mono(10.5, .bold)).foregroundColor(IslandStyle.orange)
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color(white: 0.12), in: Capsule())
            Spacer(minLength: model.notchWidth > 0 ? model.notchWidth / 2 + 10 : 8)
            IslandRoundButton(symbol: model.soundsOn ? "speaker.wave.2" : "speaker.slash", help: model.soundsOn ? "关闭提示音" : "打开提示音") {
                model.onToggleSound?()
            }
            Menu {
                Button("清除已结束的会话") { model.onClearFinished?() }
                Button("自动批准的工具…") { model.onEditAutoApprove?() }
                Button("接入 Claude Code / Codex…") { model.onInstall?() }
            } label: {
                Image(systemName: "gearshape").font(.system(size: 12, weight: .medium)).foregroundColor(Color(white: 0.75))
                    .frame(width: 26, height: 26).background(Color(white: 0.12), in: Circle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            IslandRoundButton(symbol: "chevron.up", help: "收起") { model.onCollapse?() }
        }
        .frame(height: max(model.barHeight, 34))
        .padding(.horizontal, 4)
    }
}

/// Shows its content at its natural height up to `maxHeight`, and scrolls
/// beyond that, so one long card can never push the island off the screen.
struct IslandScrollArea<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var natural: CGFloat = 0

    init(maxHeight: CGFloat, @ViewBuilder content: () -> Content) {
        self.maxHeight = max(80, maxHeight)
        self.content = content()
    }

    var body: some View {
        let scrolls = natural > maxHeight + 0.5
        ScrollView(.vertical) {
            content
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: IslandScrollHeightKey.self, value: proxy.size.height)
                })
        }
        .scrollIndicators(scrolls ? .automatic : .never)
        .scrollDisabled(!scrolls)
        .frame(height: natural > 0 ? min(natural, maxHeight) : maxHeight)
        .onPreferenceChange(IslandScrollHeightKey.self) { natural = $0 }
    }
}

struct IslandScrollHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct IslandRoundButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11.5, weight: .medium)).foregroundColor(Color(white: hovering ? 0.95 : 0.75))
                .frame(width: 26, height: 26).background(Color(white: hovering ? 0.2 : 0.12), in: Circle())
        }
        .buttonStyle(.plain).help(help).onHover { hovering = $0 }
    }
}

struct DashedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return p
    }
}

// MARK: Session card

struct IslandSessionCard: View {
    let session: IslandSession
    let now: Date
    let pending: Bool
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            IslandMascot(mood: IslandMascot.mood(session, pending: pending), tint: IslandStyle.source(session.source))
                .frame(width: 30, height: 30).padding(.top, 1)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    IslandPill(text: statusText, color: IslandStyle.accent(session.status, pending: pending) == Color(white: 0.32)
                               ? Color(white: 0.6) : IslandStyle.accent(session.status, pending: pending))
                    // Project and branch only when they fit beside the title.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 7) { title; IslandBranch(session: session).fixedSize() }
                        title
                    }
                    Spacer(minLength: 4)
                    Text(timeText).font(IslandStyle.mono(10.5, .semibold)).foregroundColor(Color(white: 0.8))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 5))
                    IslandTerminalBadge(session: session)
                }
                if let prompt = session.lastPrompt, !session.displayTitle.hasPrefix(String(prompt.prefix(40))) {
                    line(symbol: "›", color: IslandStyle.dim, text: prompt, textColor: Color(white: 0.62))
                }
                statusLine
            }
        }
        .padding(.vertical, 10).padding(.leading, 12).padding(.trailing, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? Color(white: 0.11) : IslandStyle.card))
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(topLeadingRadius: 10, bottomLeadingRadius: 10)
                .fill(IslandStyle.accent(session.status, pending: pending)).frame(width: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help("打开这个会话")
    }

    private var title: some View {
        Text(session.displayTitle).font(.system(size: 13, weight: .bold)).foregroundColor(.white).lineLimit(1)
    }

    private func line(symbol: String, color: Color, text: String, textColor: Color, lines: Int = 1) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(symbol).font(IslandStyle.mono(11.5, .bold)).foregroundColor(color).frame(width: 10, alignment: .leading)
            Text(text).font(.system(size: 12)).foregroundColor(textColor).lineLimit(lines)
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch (pending, session.status) {
        case (true, _), (_, .waiting):
            line(symbol: "?", color: IslandStyle.orange,
                 text: pending ? "等你批准 \(session.tool.map(IslandText.toolLabel) ?? "")" : "请在 \(session.source.label) 中处理后继续",
                 textColor: IslandStyle.orange)
        case (_, .running):
            if let tool = session.tool {
                HStack(spacing: 7) {
                    HStack(spacing: 3) {
                        Text("▶").font(.system(size: 8, weight: .bold))
                        Text(IslandText.toolLabel(tool)).font(IslandStyle.mono(11.5, .bold))
                    }
                    .foregroundColor(IslandStyle.brightGreen)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(IslandStyle.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    Text(session.toolDetail ?? "").font(IslandStyle.mono(11.5)).foregroundColor(Color(white: 0.82)).lineLimit(1)
                        .truncationMode(.middle)
                }
            } else {
                HStack(spacing: 6) { IslandPulse(); Text("思考中").font(.system(size: 12)).foregroundColor(IslandStyle.dim) }
                    .padding(.leading, 2)
            }
        case (_, .completed):
            line(symbol: "●", color: Color(red: 0.95, green: 0.45, blue: 0.3), text: session.lastMessage ?? "本轮已完成",
                 textColor: IslandStyle.text, lines: 2)
        case (_, .failed):
            line(symbol: "●", color: IslandStyle.red, text: session.lastMessage ?? "本轮出错", textColor: IslandStyle.red, lines: 2)
        case (_, .idle):
            EmptyView()
        }
    }

    private var statusText: String {
        if pending { return "待处理" }
        switch session.status {
        case .running: return "运行中"
        case .waiting: return "待处理"
        case .completed: return "已完成"
        case .failed: return "出错"
        case .idle: return "待命"
        }
    }

    private var timeText: String {
        let start = session.status == .running ? (session.turnStartedAt ?? session.updatedAt) : session.updatedAt
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }
}

// MARK: Request card

struct IslandRequestCard: View {
    let request: IslandRequest
    let session: IslandSession?
    let queued: Int
    @ObservedObject var model: IslandViewModel
    @State private var picks: [Int: Set<String>] = [:]
    @State private var others: [Int: String] = [:]
    @State private var otherOpen: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                IslandMascot(mood: .attention, tint: IslandStyle.source(request.source)).frame(width: 18, height: 18)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        requestTitle
                        if let session { IslandBranch(session: session).fixedSize() }
                    }
                    requestTitle
                }
                if let session {
                    Button(action: { model.onOpen?(session) }) {
                        Image(systemName: "arrow.up.forward.square").font(.system(size: 12)).foregroundColor(IslandStyle.dim)
                    }.buttonStyle(.plain).help("跳到这个会话")
                }
                Spacer(minLength: 4)
                if request.isSubagent { IslandPill(text: "子代理", color: Color(white: 0.6)) }
                if queued > 0 { IslandPill(text: "还有 \(queued) 个", color: Color(white: 0.6)) }
            }
            switch request.kind {
            case .permission: permission
            case .question(let questions): question(questions)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
    }

    private var requestTitle: some View {
        Text(session?.displayTitle ?? request.source.label).font(.system(size: 13, weight: .bold)).foregroundColor(.white).lineLimit(1)
    }

    // MARK: Permission

    private var verb: String {
        switch request.toolName {
        case "Bash", "shell", "exec_command", "local_shell": return "请求运行命令"
        case "Edit", "MultiEdit", "Write", "NotebookEdit", "apply_patch": return "请求修改文件"
        case "Read": return "请求读取文件"
        case "WebFetch": return "请求访问网页"
        case "WebSearch": return "请求搜索网络"
        case "ExitPlanMode": return "请求批准计划"
        default: return request.toolName.hasPrefix("mcp__") ? "请求调用工具" : "请求使用工具"
        }
    }

    private var permission: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                IslandPill(text: "权限请求", color: IslandStyle.orange)
                Text("\(IslandText.toolLabel(request.toolName)) \(verb)").font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
            }
            IslandScrollArea(maxHeight: model.maxHeight - 210) {
                VStack(alignment: .leading, spacing: 5) { preview }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 13).padding(.vertical, 11)
            }
            .background(IslandStyle.well.opacity(0.9), in: RoundedRectangle(cornerRadius: 9))
            HStack(spacing: 10) {
                Button(action: { model.onDecide?(request.id, .allowAlways) }) {
                    Text("本会话始终允许 \(IslandText.toolLabel(request.toolName))").underline()
                        .font(.system(size: 12, weight: .medium)).foregroundColor(IslandStyle.blue).lineLimit(1)
                }.buttonStyle(.plain)
                Spacer(minLength: 6)
                Button("收起") { model.onCollapse?() }.buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(Color(white: 0.5))
                IslandActionButton(title: "拒绝", color: IslandStyle.red, style: .outlined) { model.onDecide?(request.id, .deny) }
                IslandActionButton(title: "允许一次", color: IslandStyle.buttonGreen, style: .filled) { model.onDecide?(request.id, .allow) }
            }
        }
    }

    @ViewBuilder private var preview: some View {
        let input = request.toolInput
        if let command = IslandText.command(in: input) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("$").font(IslandStyle.mono(13, .bold)).foregroundColor(IslandStyle.green)
                Text(IslandText.paragraph(command, 900)).font(IslandStyle.mono(12.5)).foregroundColor(.white)
                    .lineLimit(8).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if let description = input["description"] as? String, !description.isEmpty {
                Text(description).font(.system(size: 11.5)).foregroundColor(IslandStyle.dim).padding(.leading, 15)
            }
        } else if let path = (input["file_path"] ?? input["path"] ?? input["notebook_path"]) as? String {
            Text(IslandText.shortPath(path)).font(IslandStyle.mono(12.5, .semibold)).foregroundColor(.white).lineLimit(1).truncationMode(.middle)
            if let old = input["old_string"] as? String, let new = input["new_string"] as? String {
                diff(old, prefix: "-", color: IslandStyle.red)
                diff(new, prefix: "+", color: IslandStyle.green)
            } else if let content = input["content"] as? String {
                diff(content, prefix: "+", color: IslandStyle.green)
            }
        } else {
            Text(request.detail ?? request.summary).font(IslandStyle.mono(12)).foregroundColor(Color(white: 0.85))
                .lineLimit(10).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    private func diff(_ text: String, prefix: String, color: Color) -> some View {
        let lines = IslandText.paragraph(text, 600).components(separatedBy: "\n").prefix(5)
        return VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text("\(prefix) \(line)").font(IslandStyle.mono(11.5)).foregroundColor(color.opacity(0.95)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(color.opacity(0.08))
            }
        }
    }

    // MARK: Question

    private func question(_ questions: [IslandQuestion]) -> some View {
        let instant = questions.count == 1 && !questions[0].multiSelect
        return VStack(alignment: .leading, spacing: 12) {
            IslandScrollArea(maxHeight: model.maxHeight - 160) {
              VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(questions.enumerated()), id: \.offset) { index, item in
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("?").font(IslandStyle.mono(14, .heavy)).foregroundColor(IslandStyle.blue)
                        if let header = item.header, !header.isEmpty { IslandPill(text: header, color: IslandStyle.blue) }
                        Text(item.question).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(item.options.enumerated()), id: \.offset) { number, option in
                        optionRow(option, number: number + 1, question: item, index: index, instant: instant)
                    }
                    otherRow(index: index, instant: instant, question: item)
                }
                }
              }
            }
            HStack(spacing: 10) {
                Spacer()
                Button("收起") { model.onCollapse?() }.buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(Color(white: 0.5))
                IslandActionButton(title: "跳过", color: Color(white: 0.85), style: .outlined) { model.onDecide?(request.id, .passThrough) }
                if !instant || otherOpen.contains(0) {
                    IslandActionButton(title: "提交", color: IslandStyle.buttonGreen, style: .filled) {
                        model.onDecide?(request.id, .answer(answers(questions)))
                    }
                    .disabled(!complete(questions)).opacity(complete(questions) ? 1 : 0.4)
                }
            }
        }
    }

    private func optionRow(_ option: IslandQuestion.Option, number: Int, question: IslandQuestion, index: Int, instant: Bool) -> some View {
        let chosen = picks[index]?.contains(option.label) == true
        return Button {
            var set = picks[index] ?? []
            if question.multiSelect {
                if chosen { set.remove(option.label) } else { set.insert(option.label) }
                picks[index] = set
            } else {
                picks[index] = [option.label]
                others[index] = nil
                otherOpen.remove(index)
                if instant { model.onDecide?(request.id, .answer([question.question: option.label])) }
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Text("\(number).").font(IslandStyle.mono(13, .semibold)).foregroundColor(IslandStyle.blue).frame(width: 24, alignment: .trailing)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label).font(.system(size: 13.5, weight: .medium)).foregroundColor(.white)
                    if let detail = option.detail, !detail.isEmpty {
                        Text(detail).font(.system(size: 11.5)).foregroundColor(IslandStyle.dim).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if question.multiSelect || chosen {
                    Image(systemName: chosen ? "checkmark.circle.fill" : "circle").font(.system(size: 13))
                        .foregroundColor(chosen ? IslandStyle.green : Color(white: 0.35))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: chosen ? 0.13 : 0.06)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(chosen ? IslandStyle.blue.opacity(0.6) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func otherRow(index: Int, instant: Bool, question: IslandQuestion) -> some View {
        if otherOpen.contains(index) {
            HStack(spacing: 10) {
                Text("…").font(IslandStyle.mono(13, .bold)).foregroundColor(IslandStyle.blue).frame(width: 24, alignment: .trailing)
                TextField("写下你的回答", text: Binding(get: { others[index] ?? "" }, set: { others[index] = $0; if !$0.isEmpty { picks[index] = nil } }))
                    .textFieldStyle(.plain).font(.system(size: 13)).foregroundColor(.white)
                    .onSubmit { if instant, let text = others[index], !text.isEmpty { model.onDecide?(request.id, .answer([question.question: text])) } }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.1)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(IslandStyle.blue.opacity(0.5), lineWidth: 1))
        } else {
            Button { otherOpen.insert(index) } label: {
                HStack(spacing: 10) {
                    Text("…").font(IslandStyle.mono(13, .bold)).foregroundColor(IslandStyle.blue).frame(width: 24, alignment: .trailing)
                    Text("其他").font(.system(size: 13.5, weight: .medium)).foregroundColor(.white)
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.06)))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private func answer(_ question: IslandQuestion, _ index: Int) -> String? {
        if let other = others[index]?.trimmingCharacters(in: .whitespacesAndNewlines), !other.isEmpty { return other }
        guard let set = picks[index], !set.isEmpty else { return nil }
        return question.options.map(\.label).filter(set.contains).joined(separator: ", ")
    }

    private func complete(_ questions: [IslandQuestion]) -> Bool {
        questions.indices.allSatisfy { answer(questions[$0], $0) != nil }
    }

    private func answers(_ questions: [IslandQuestion]) -> [String: String] {
        var result: [String: String] = [:]
        for (index, question) in questions.enumerated() { result[question.question] = answer(question, index) }
        return result
    }
}

struct IslandActionButton: View {
    enum Style { case filled, outlined }
    let title: String
    let color: Color
    let style: Style
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13.5, weight: .bold))
                .foregroundColor(style == .filled ? .white : color)
                .padding(.horizontal, 15).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(style == .filled ? color.opacity(hovering ? 1 : 0.9) : Color.white.opacity(hovering ? 0.06 : 0)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(style == .outlined ? color.opacity(0.75) : .clear, lineWidth: 1.2))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
    }
}
