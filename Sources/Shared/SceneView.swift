import AppKit

final class WorkplaceSceneView: NSView {
    var snapshot: SceneSnapshot = .empty() {
        didSet {
            updateSceneAccessibility()
            refreshStaticFrame()
            if oldValue.tasks.map(\.id) != snapshot.tasks.map(\.id) || oldValue.tasks.map(\.slot) != snapshot.tasks.map(\.slot)
                || oldValue.world?.theme != snapshot.world?.theme || (oldValue.replyQueue == nil) != (snapshot.replyQueue == nil)
                || oldValue.isOnline != snapshot.isOnline {
                window?.invalidateCursorRects(for: self)
            }
        }
    }
    /// Set only by the app's own windows: a click on a task's monitor opens
    /// that conversation. The screen saver and the desktop wallpaper leave
    /// both unset and never take clicks.
    var onOpenTask: ((WorkplaceTask) -> Void)? {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    var canOpenTask: ((WorkplaceTask) -> Bool)?
    /// A click on the reply-list screen. Unset in the same hosts as above.
    var onOpenReplies: (() -> Void)? {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    private var pressedTaskID: String?
    private var pressedReplies = false
    var background: WorkplaceBackground = .room {
        didSet {
            guard oldValue != background else { return }
            window?.invalidateCursorRects(for: self)
            animation.reset()
            updateSceneAccessibility()
            refreshStaticFrame()
        }
    }
    var viewport: WorldViewport? {
        didSet {
            guard oldValue != viewport else { return }
            refreshStaticFrame()
        }
    }
    var isScreenSaver = false
    /// The scene draws on the CPU into one reused bitmap of its own and hands
    /// it to the layer. AppKit's own path for a layer-backed view on a Retina
    /// screen uploads the room's large sprite sheets as GPU textures: 33 buffers
    /// of 4 MB (~136 MB) for any scene view, even the side panel's small preview.
    /// Pixels per point for that bitmap; nil follows the screen. The desktop
    /// wallpaper uses 1: a 4K screen's frame is then ~8 MB instead of ~33 MB,
    /// enlarged without smoothing so the pixel art stays crisp.
    var fixedContentsScale: CGFloat? {
        didSet { if oldValue != fixedContentsScale { frameBitmap = nil; layer?.contents = nil; needsDisplay = true } }
    }
    private var frameBitmap: CGContext?
    /// Leave drawing to AppKit's Retina path instead, for views too large to draw
    /// on the CPU at their frame rate (the immersive full-screen view). The GPU
    /// then scales the artwork, but its sprite textures stay until the app quits.
    var drawsWithAppKit = false {
        didSet { if oldValue != drawsWithAppKit { frameBitmap = nil; layer?.contents = nil; needsDisplay = true } }
    }
    var maximumFramesPerSecond: Int = 30 {
        didSet { if timer != nil { stopAnimating(); startAnimating() } }
    }
    private var timer: Timer?
    var isAnimating: Bool { timer != nil }
    private let animation = SceneAnimation()
    private var suspended = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    override init(frame: NSRect) { super.init(frame: frame); configure() }
    required init?(coder: NSCoder) { super.init(coder: coder); configure() }
    deinit { stopAnimating(); observers.forEach { $0.0.removeObserver($0.1) } }

    private func configure() {
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Dewdesk 场景")
        updateSceneAccessibility()
        layer?.backgroundColor = NSColor(calibratedRed:0.957,green:0.941,blue:0.906,alpha:1).cgColor
        let center = NSWorkspace.shared.notificationCenter
        observers.append((center, center.addObserver(forName:NSWorkspace.screensDidSleepNotification,object:nil,queue:.main) { [weak self] _ in
            self?.suspended = true; self?.stopAnimating()
        }))
        observers.append((center, center.addObserver(forName:NSWorkspace.screensDidWakeNotification,object:nil,queue:.main) { [weak self] _ in
            self?.suspended = false; self?.refreshStaticFrame(); self?.startAnimating()
        }))
        observers.append((NotificationCenter.default, NotificationCenter.default.addObserver(forName:NSWindow.didChangeOcclusionStateNotification,object:nil,queue:.main) { [weak self] note in
            guard let self, let changed=note.object as? NSWindow, changed === self.window else { return }
            if changed.occlusionState.contains(.visible) { self.startAnimating() } else { self.stopAnimating() }
        }))
        observers.append((center, center.addObserver(forName:NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,object:nil,queue:.main) { [weak self] _ in
            self?.stopAnimating(); self?.startAnimating()
        }))
    }
    private func updateSceneAccessibility() {
        let world = snapshot.effectiveWorld(at: Date())
        let theme = world.theme
        if theme == .underwater {
            let title = theme.title(for: background)
            let condition = theme.title(for: world.weather)
            if background == .outdoors {
                let count = snapshot.pendingNotes?.count ?? 0
                setAccessibilityValue("\(title)，\(condition)，\(count) 位访客等待交办")
            } else {
                let action = snapshot.action.flatMap { $0.isActive() ? "，正在\(theme.title(for: $0.kind))" : nil } ?? ""
                setAccessibilityValue("\(title)潜游，\(condition)，\(snapshot.tasks.count) 艘任务潜水艇\(action)")
            }
        } else if background == .outdoors {
            let notes = snapshot.pendingNotes ?? []
            let waiting = notes.isEmpty ? "门外暂无待办" : "\(notes.count) 位访客等待交办"
            setAccessibilityValue("窗外风景，\(world.weather.title)，\(world.environment(at: Date()).title)，\(waiting)")
        } else {
            if snapshot.employeeControlMode == .agent {
                setAccessibilityValue("Agent 接管，关节与表情由本地指令控制，\(snapshot.tasks.count) 个会话，\(world.weather.title)")
                return
            }
            let pose = snapshot.resolvedPose()
            let title = pose == .standing ? "站着打工" : pose == .sitting ? "坐着打工" : "摸鱼"
            let origin = snapshot.taskOrigin.flatMap { $0.isLive ? $0.agentName : nil } ?? "模拟"
            let action = snapshot.action.flatMap { $0.isActive() ? "，正在\($0.kind.title)" : nil } ?? ""
            setAccessibilityValue("\(title)，\(snapshot.tasks.count) 个\(origin)会话\(action)，\(world.weather.title)")
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { refreshStaticFrame(); startAnimating() } else { stopAnimating() }
    }
    override func viewDidHide() { super.viewDidHide(); stopAnimating() }
    override func viewDidUnhide() { super.viewDidUnhide(); refreshStaticFrame(); startAnimating() }
    private func refreshStaticFrame() {
        // Desktop/offscreen windows can retain a stale occlusion flag. Mark the
        // latest snapshot dirty even while their continuous timer is paused.
        // A single redraw must not leave newly added screens at opacity zero.
        if timer == nil { animation.reset() }
        if !suspended, !isHiddenOrHasHiddenAncestor, window != nil { needsDisplay = true }
    }
    func startAnimating() {
        guard timer == nil, !suspended, !isHiddenOrHasHiddenAncestor, let window, window.occlusionState.contains(.visible) else { return }
        animation.reset()
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let frames = min(60, max(1, maximumFramesPerSecond))
        let next=Timer(timeInterval:reduce ? 1:1.0/Double(frames),repeats:true) { [weak self] _ in self?.needsDisplay=true }
        next.tolerance=reduce ? 0.1:0.004
        timer=next;RunLoop.main.add(next,forMode:.common)
        needsDisplay=true
    }
    func stopAnimating() { timer?.invalidate();timer=nil;animation.reset() }
    private var openableScreens: [(task: WorkplaceTask, rect: CGRect)] {
        guard !isScreenSaver, onOpenTask != nil else { return [] }
        return SceneRenderer.taskScreens(in: bounds, snapshot: snapshot, background: background)
            .filter { canOpenTask?($0.task) ?? true }
    }
    func openableTask(at point: CGPoint) -> WorkplaceTask? {
        openableScreens.first { $0.rect.contains(point) }?.task
    }
    var replyScreen: CGRect? {
        guard !isScreenSaver, onOpenReplies != nil else { return nil }
        return SceneRenderer.replyScreen(in: bounds, snapshot: snapshot, background: background)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { onOpenTask != nil || onOpenReplies != nil }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressedTaskID = openableTask(at: point)?.id
        pressedReplies = pressedTaskID == nil && replyScreen?.contains(point) == true
        if pressedTaskID == nil, !pressedReplies { super.mouseDown(with: event) }
    }
    override func mouseUp(with event: NSEvent) {
        if pressedReplies {
            pressedReplies = false
            if replyScreen?.contains(convert(event.locationInWindow, from: nil)) == true { onOpenReplies?() }
            return
        }
        // Press and release on the same monitor, like any button.
        guard let pressed = pressedTaskID else { super.mouseUp(with: event); return }
        pressedTaskID = nil
        if let task = openableTask(at: convert(event.locationInWindow, from: nil)), task.id == pressed {
            onOpenTask?(task)
        }
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        for screen in openableScreens { addCursorRect(screen.rect, cursor: .pointingHand) }
        if let replyScreen { addCursorRect(replyScreen, cursor: .pointingHand) }
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context=NSGraphicsContext.current?.cgContext else { return }
        drawScene(in: context)
    }

    private func drawScene(in context: CGContext) {
        if timer == nil { animation.reset() }
        SceneRenderer.draw(in:context,bounds:bounds,snapshot:snapshot,time:ProcessInfo.processInfo.systemUptime,
                           reduceMotion:NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,animation:animation,
                           background:background, viewport:resolvedViewport)
    }

    override var wantsUpdateLayer: Bool { !drawsWithAppKit || fixedContentsScale != nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true   // a new screen scale or colour space needs a new bitmap
    }

    override func updateLayer() {
        guard let layer else { return }
        let scale = fixedContentsScale ?? window?.backingScaleFactor ?? layer.contentsScale
        let width = Int((bounds.width * scale).rounded()), height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0 else { return }
        let space = window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        if frameBitmap?.width != width || frameBitmap?.height != height || frameBitmap?.colorSpace != space {
            frameBitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }
        guard let frame = frameBitmap else { return }
        frame.clear(CGRect(x: 0, y: 0, width: width, height: height))
        frame.saveGState()
        frame.scaleBy(x: scale, y: scale)
        drawScene(in: frame)
        frame.restoreGState()
        layer.contentsGravity = .resize
        layer.magnificationFilter = scale < (window?.backingScaleFactor ?? scale) ? .nearest : .linear
        layer.contents = frame.makeImage()
    }

    /// For checks: the pixel size of the frame last handed to the layer.
    var framePixelSize: CGSize? {
        guard let contents = layer?.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
        let image = contents as! CGImage
        return CGSize(width: image.width, height: image.height)
    }

    private var resolvedViewport: WorldViewport {
        if let viewport { return viewport }
        // The companion app always previews the room's main-screen camera,
        // even when its ordinary control window has been moved to the left.
        let screen = background == .room ? DisplaySceneRouting.mainScreen()
            : DisplaySceneRouting.screen(for: window)
        return DisplaySceneRouting.viewport(for: screen, world: snapshot.world ?? SceneWorld()) ?? .companion(for: background)
    }
}

