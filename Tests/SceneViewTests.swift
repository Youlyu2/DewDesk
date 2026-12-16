import AppKit

@main
struct SceneViewTests {
    private static var checks = 0
    private static func expect(_ result: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !result() { fatalError("FAIL: \(message)") }
    }

    static func main() {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 1672, height: 941)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = WorkplaceSceneView(frame: bounds)
        window.contentView = view
        expect(!window.isVisible, "regression host never displays or activates a window")
        expect(!view.isAnimating, "offscreen attached view does not start a continuous timer")

        // Scene views draw their own bitmap, never AppKit's Retina path (which
        // keeps ~136 MB of sprite textures on the GPU). The desktop wallpaper
        // fixes it at 1x whatever the screen, enlarged without smoothing.
        let wallpaper = WorkplaceSceneView(frame: bounds)
        let wallpaperWindow = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        wallpaperWindow.isReleasedWhenClosed = false
        defer { wallpaperWindow.close() }
        wallpaperWindow.contentView = wallpaper
        expect(wallpaper.wantsUpdateLayer, "scene views draw their own frame")
        wallpaper.updateLayer()
        let screenScale = wallpaperWindow.backingScaleFactor
        expect(wallpaper.framePixelSize == CGSize(width: 1672 * screenScale, height: 941 * screenScale),
               "by default the frame follows the screen's scale (\(String(describing: wallpaper.framePixelSize)))")
        wallpaper.fixedContentsScale = 1
        wallpaper.updateLayer()
        expect(wallpaper.framePixelSize == CGSize(width: 1672, height: 941), "fixed 1x frame is 1 pixel per point (\(String(describing: wallpaper.framePixelSize)))")
        expect(screenScale == 1 || wallpaper.layer?.magnificationFilter == .nearest, "a 1x frame on a Retina screen enlarges without smoothing")
        if let contents = wallpaper.layer?.contents {
            let image = contents as! CGImage
            let data = image.dataProvider!.data! as Data
            let opaque = stride(from: 3, to: data.count, by: 4 * 997).filter { data[$0] == 255 }.count
            expect(opaque > (data.count / (4 * 997)) * 9 / 10, "the frame contains the drawn scene, not an empty layer")
        } else {
            expect(false, "the frame reaches the layer")
        }
        // The immersive view is too large to draw on the CPU at 30 fps and goes
        // back to AppKit's own drawing; a fixed scale still takes the CPU path.
        let immersive = WorkplaceSceneView(frame: bounds)
        immersive.drawsWithAppKit = true
        expect(!immersive.wantsUpdateLayer, "drawsWithAppKit hands drawing back to AppKit")
        immersive.fixedContentsScale = 1
        expect(immersive.wantsUpdateLayer, "a fixed scale always draws its own frame")

        view.snapshot = .empty()
        _ = capture(view)
        view.needsDisplay = false
        var active = SceneSnapshot.empty()
        active.mode = .sitting
        active.tasks = [WorkplaceTask(id: "static-monitor", title: "回归测试显示器", status: .running, slot: 0)]
        view.snapshot = active
        expect(view.needsDisplay, "new snapshot invalidates an attached view even with no visible occlusion flag")
        let actual = capture(view)
        expect(!view.isAnimating, "snapshot redraw does not restart the paused timer")
        let target = reference(active, bounds: bounds)
        assertTitleMatches(actual: actual, expected: target, bounds: bounds)

        var controlled = active
        controlled.employeeControlMode = .agent
        view.snapshot = controlled
        expect((view.accessibilityValue() as? String)?.hasPrefix("Agent 接管") == true,
               "accessible scene describes Agent ownership instead of an automatic sitting pose")
        view.snapshot = active
        expect((view.accessibilityValue() as? String)?.hasPrefix("坐着打工") == true,
               "accessible scene returns to automatic posture after release")

        // Clicking a task's monitor. Plate coordinates equal view coordinates at this size.
        var clickable = SceneSnapshot.empty()
        clickable.tasks = [WorkplaceTask(id: "a", title: "A", status: .running, slot: 0),
                           WorkplaceTask(id: "b", title: "B", status: .waiting, slot: 1),
                           WorkplaceTask(id: "c", title: "C", status: .running, slot: 4)]
        func hit(_ x: CGFloat, _ y: CGFloat, _ background: WorkplaceBackground = .room, _ snapshot: SceneSnapshot? = nil) -> String? {
            SceneRenderer.task(at: CGPoint(x: x, y: y), in: bounds, snapshot: snapshot ?? clickable, background: background)?.id
        }
        expect(hit(815, 630) == "a" && hit(535, 630) == "b" && hit(815, 790) == "c",
               "a point on a monitor finds the task shown there")
        expect(hit(815, 300) == nil && hit(1095, 630) == nil && hit(100, 100) == nil,
               "the floor, an overview monitor and the wall open nothing")
        expect(hit(815, 630, .outdoors) == nil, "the garden has no monitors to click")
        var sea = clickable; sea.world = SceneWorld(theme: .underwater)
        expect(hit(815, 630, .room, sea) == nil, "the underwater room lays its tasks out differently and is not clickable")
        let half = CGRect(x: 0, y: 0, width: 836, height: 470.5)
        expect(SceneRenderer.task(at: CGPoint(x: 407, y: 315), in: half, snapshot: clickable, background: .room)?.id == "a",
               "hit testing follows the room's scale in a smaller window")
        var opened: [String] = []
        view.snapshot = clickable
        expect(view.openableTask(at: CGPoint(x: 815, y: 630)) == nil, "a view nobody wired for clicks opens nothing")
        view.canOpenTask = { $0.id != "b" }
        view.onOpenTask = { opened.append($0.id) }
        expect(view.openableTask(at: CGPoint(x: 815, y: 630))?.id == "a" && view.openableTask(at: CGPoint(x: 535, y: 630)) == nil,
               "only tasks that have a conversation to open respond")
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: view.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [],
                               timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: 1)!
        }
        view.mouseDown(with: mouse(.leftMouseDown, 815, 630)); view.mouseUp(with: mouse(.leftMouseUp, 820, 640))
        expect(opened == ["a"], "press and release on one monitor opens its task once")
        view.mouseDown(with: mouse(.leftMouseDown, 815, 630)); view.mouseUp(with: mouse(.leftMouseUp, 815, 300))
        view.mouseDown(with: mouse(.leftMouseDown, 815, 300)); view.mouseUp(with: mouse(.leftMouseUp, 815, 630))
        view.mouseDown(with: mouse(.leftMouseDown, 815, 630)); view.mouseUp(with: mouse(.leftMouseUp, 815, 790))
        expect(opened == ["a"], "dragging off, onto, or across monitors opens nothing")
        view.isScreenSaver = true
        expect(view.openableTask(at: CGPoint(x: 815, y: 630)) == nil, "a screen saver host never takes clicks")
        view.isScreenSaver = false
        view.onOpenTask = nil; view.canOpenTask = nil

        // The third base monitor doubles as the reply list while no task is on it.
        func replyRect(_ snapshot: SceneSnapshot, _ background: WorkplaceBackground = .room) -> CGRect? {
            SceneRenderer.replyScreen(in: bounds, snapshot: snapshot, background: background)
        }
        var replies = clickable
        replies.updatedAt = Date()
        expect(replyRect(replies) == nil, "with no reply list being watched the overview screen is not a button")
        replies.replyQueue = []
        expect(replyRect(replies)?.contains(CGPoint(x: 1095, y: 630)) == true
               && replyRect(replies)?.contains(CGPoint(x: 815, y: 630)) == false, "the reply list is the third base monitor")
        expect(replyRect(replies, .outdoors) == nil, "the garden has no such screen")
        var taken = replies
        taken.tasks.append(WorkplaceTask(id: "d", title: "D", status: .running, slot: 2))
        expect(replyRect(taken) == nil, "a task on that monitor takes the screen back")
        var asleep = replies; asleep.updatedAt = Date().addingTimeInterval(-60)
        var seaReplies = replies; seaReplies.world = SceneWorld(theme: .underwater)
        expect(replyRect(asleep) == nil && replyRect(seaReplies) == nil, "an offline room and the underwater room have no reply screen")
        var listShown = 0
        view.snapshot = replies
        expect(view.replyScreen == nil, "a view nobody wired for the list ignores the screen")
        view.onOpenReplies = { listShown += 1 }
        view.onOpenTask = { opened.append($0.id) }
        view.mouseDown(with: mouse(.leftMouseDown, 1095, 630)); view.mouseUp(with: mouse(.leftMouseUp, 1100, 640))
        expect(listShown == 1 && opened == ["a"], "press and release on the reply screen opens the list, not a task")
        view.mouseDown(with: mouse(.leftMouseDown, 1095, 630)); view.mouseUp(with: mouse(.leftMouseUp, 815, 630))
        view.mouseDown(with: mouse(.leftMouseDown, 815, 630)); view.mouseUp(with: mouse(.leftMouseUp, 1095, 630))
        expect(listShown == 1 && opened == ["a"], "dragging between the list and a task opens neither")
        view.mouseDown(with: mouse(.leftMouseDown, 815, 630)); view.mouseUp(with: mouse(.leftMouseUp, 815, 630))
        expect(listShown == 1 && opened == ["a", "a"], "task monitors keep opening their own conversation")
        view.isScreenSaver = true
        expect(view.replyScreen == nil, "a screen saver host never offers the list")
        view.isScreenSaver = false
        view.onOpenReplies = nil; view.onOpenTask = nil

        view.isHidden = true
        view.needsDisplay = false
        view.snapshot = .empty()
        expect(!view.needsDisplay, "hidden view is not scheduled for redraw")
        view.isHidden = false
        expect(view.needsDisplay, "unhiding schedules the current complete frame")
        expect(!view.isAnimating, "unhiding an offscreen host does not start continuous animation")
        expect(!window.isVisible, "test leaves the window unshown")
        print("PASS: \(checks) static scene refresh checks; no window activation or user-state writes")
    }

    private static func capture(_ view: NSView) -> CGImage {
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.cgImage!
    }

    private static func reference(_ snapshot: SceneSnapshot, bounds: CGRect) -> CGImage {
        let ctx = context(width: Int(bounds.width), height: Int(bounds.height))
        SceneRenderer.draw(in: ctx, bounds: bounds, snapshot: snapshot, time: 0, reduceMotion: true)
        return ctx.makeImage()!
    }

    private static func context(width: Int, height: Int) -> CGContext {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    /// Compare only real task-title pixels. Clocks and breathing sprites can
    /// change between draws, while this title must already be fully visible.
    private static func assertTitleMatches(actual: CGImage, expected: CGImage, bounds: CGRect) {
        let w = Int(bounds.width), h = Int(bounds.height)
        let a = context(width: w, height: h), e = context(width: w, height: h)
        a.interpolationQuality = .none; e.interpolationQuality = .none
        a.draw(actual, in: bounds); e.draw(expected, in: bounds)
        let ap = a.data!.assumingMemoryBound(to: UInt8.self)
        let ep = e.data!.assumingMemoryBound(to: UInt8.self)
        var bright = 0, matched = 0
        for y in 615..<649 {
            for x in 688..<946 {
                let i = ((h - 1 - y) * w + x) * 4
                guard ep[i] > 150, ep[i+1] > 170, ep[i+2] > 140 else { continue }
                bright += 1
                let delta = abs(Int(ap[i]) - Int(ep[i])) + abs(Int(ap[i+1]) - Int(ep[i+1])) + abs(Int(ap[i+2]) - Int(ep[i+2]))
                if delta < 105 { matched += 1 }
            }
        }
        expect(bright > 50, "reference title contains visible text pixels")
        expect(Double(matched) / Double(max(1, bright)) > 0.75,
               "single paused-view redraw renders the new task monitor fully opaque")
    }
}
