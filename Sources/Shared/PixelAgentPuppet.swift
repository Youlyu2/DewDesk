import AppKit
import ImageIO

private final class AgentPuppetResourceAnchor: NSObject {}

/// The Agent-controlled employee, in the same hand-drawn pixel art as the
/// automatic one. The head and hoodie are cut from the authored standing
/// frames of `employee-walk.png`, so they are that art pixel for pixel; the
/// arms, legs, fists and shoes are rasterized from the supplied joint angles
/// with the sheet's own palette, outline weight and pixel size. There are no
/// gesture names, animation clips or pose sprites.
/// Units are the sheet's pixels with the origin under the feet and Y up.
enum PixelAgentPuppet {
    // MARK: Art cut from the sprite sheet

    private struct Bitmap {
        var width: Int, height: Int
        var data: [UInt8]                       // RGBA, row 0 on top, alpha 0 or 255

        func opaque(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && y >= 0 && x < width && y < height && data[(y * width + x) * 4 + 3] != 0
        }
        func dark(_ x: Int, _ y: Int) -> Bool {
            let i = (y * width + x) * 4
            return max(data[i], data[i + 1], data[i + 2]) < 60
        }
        func green(_ x: Int, _ y: Int) -> Bool {
            let i = (y * width + x) * 4
            let r = Int(data[i]), g = Int(data[i + 1]), b = Int(data[i + 2])
            return g > r + 12 && g > b + 12
        }
        mutating func set(_ x: Int, _ y: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) {
            let i = (y * width + x) * 4
            data[i] = r; data[i + 1] = g; data[i + 2] = b; data[i + 3] = a
        }
        mutating func copy(_ x: Int, _ y: Int, from sx: Int, _ sy: Int) {
            let i = (y * width + x) * 4, j = (sy * width + sx) * 4
            data[i] = data[j]; data[i + 1] = data[j + 1]; data[i + 2] = data[j + 2]; data[i + 3] = 255
        }
        func image() -> CGImage? {
            var bytes = data
            return bytes.withUnsafeMutableBytes { raw -> CGImage? in
                CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                              | CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
            }
        }
    }

    /// A cut-out with its position relative to the feet anchor (Y up).
    private struct Part { var image: CGImage; var rect: CGRect }

    private struct View {
        var head: Part
        var tiltedHead: Part            // same head with the cut under the chin outlined
        var torso: Part
        var eyes: [CGRect]              // feet-relative, for the expression overlay
        var mouth: CGPoint
    }

    private struct Sheet { var front: View, side: View, back: View }

    private static let pad = 6
    private static let lineWeight: CGFloat = 4.5
    private static let sheet: Sheet? = loadSheet()
    static var usesAuthoredArt: Bool { sheet != nil }

    private static func loadSheet() -> Sheet? {
        let bundles = [Bundle(for: AgentPuppetResourceAnchor.self), Bundle.main]
        var candidates = bundles.compactMap {
            $0.url(forResource: "employee-walk", withExtension: "png", subdirectory: "Room")
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/Room/employee-walk.png"))
        // Every measurement below belongs to this exact sheet layout.
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == 1086, image.height == 1448,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                  bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let raw = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // Only the first column (the standing frames) is used.
        let width = 272, height = image.height
        var atlas = Bitmap(width: width, height: height, data: [UInt8](repeating: 0, count: width * height * 4))
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * image.width + x) * 4, alpha = Int(raw[i + 3])
                guard alpha >= 160 else { continue }
                atlas.set(x, y, UInt8(min(255, (Int(raw[i]) * 255 + alpha / 2) / alpha)),
                          UInt8(min(255, (Int(raw[i + 1]) * 255 + alpha / 2) / alpha)),
                          UInt8(min(255, (Int(raw[i + 2]) * 255 + alpha / 2) / alpha)))
            }
        }

        func cut(x: ClosedRange<Int>, y: ClosedRange<Int>, keep: (Int, Int) -> Bool = { _, _ in true }) -> Bitmap {
            let w = x.count + pad * 2, h = y.count + pad * 2
            var piece = Bitmap(width: w, height: h, data: [UInt8](repeating: 0, count: w * h * 4))
            for sy in y {
                for sx in x where atlas.opaque(sx, sy) && keep(sx, sy) {
                    let i = (sy * width + sx) * 4
                    piece.set(sx - x.lowerBound + pad, sy - y.lowerBound + pad,
                              atlas.data[i], atlas.data[i + 1], atlas.data[i + 2])
                }
            }
            return piece
        }
        /// Close a cut edge with the sheet's own line weight. Edges the artist
        /// already outlined are dark and get nothing extra.
        func outlined(_ piece: Bitmap, rows: Range<Int>? = nil) -> Bitmap {
            var result = piece
            let reach = Int(lineWeight.rounded(.up))
            for y in rows ?? 0..<piece.height {
                for x in 0..<piece.width where !piece.opaque(x, y) {
                    var touches = false
                    search: for dy in -reach...reach {
                        for dx in -reach...reach where dx * dx + dy * dy <= reach * reach
                            && piece.opaque(x + dx, y + dy) && !piece.dark(x + dx, y + dy) {
                            touches = true; break search
                        }
                    }
                    if touches { result.set(x, y, 4, 6, 4) }
                }
            }
            return result
        }
        func part(_ piece: Bitmap, x: Int, y: ClosedRange<Int>, feetX: CGFloat, sole: Int) -> Part? {
            guard let image = piece.image() else { return nil }
            return Part(image: image, rect: CGRect(x: CGFloat(x - pad) - feetX,
                                                   y: CGFloat(sole - y.upperBound - pad),
                                                   width: CGFloat(piece.width), height: CGFloat(piece.height)))
        }
        func view(headX: ClosedRange<Int>, headY: ClosedRange<Int>, torso: Bitmap, torsoX: Int,
                  torsoY: ClosedRange<Int>, feetX: CGFloat, sole: Int, eyes: [(ClosedRange<Int>, ClosedRange<Int>)],
                  mouth: (Int, Int)) -> View? {
            let head = cut(x: headX, y: headY) { x, y in !atlas.green(x, y) }
            let chin = outlined(head, rows: head.height - pad - 1..<head.height)
            guard let headPart = part(head, x: headX.lowerBound, y: headY, feetX: feetX, sole: sole),
                  let tilted = part(chin, x: headX.lowerBound, y: headY, feetX: feetX, sole: sole),
                  let torsoPart = part(torso, x: torsoX, y: torsoY, feetX: feetX, sole: sole) else { return nil }
            return View(head: headPart, tiltedHead: tilted, torso: torsoPart,
                eyes: eyes.map { CGRect(x: CGFloat($0.0.lowerBound) - feetX, y: CGFloat(sole + 1 - $0.1.upperBound - 1),
                                        width: CGFloat($0.0.count), height: CGFloat($0.1.count)) },
                mouth: CGPoint(x: CGFloat(mouth.0) - feetX, y: CGFloat(sole - mouth.1)))
        }

        // Front and back: the hanging sleeves are cut away at the lines the
        // artist drew between sleeve and body; the hood keeps its full width.
        let frontTorso = outlined(cut(x: 94...207, y: 176...281) { x, y in
            y <= 204 ? (96...205).contains(x) : (107...193).contains(x)
        })
        let backTorso = outlined(cut(x: 92...212, y: 1254...1353) { x, y in
            y <= 1286 ? (94...210).contains(x) : (106...200).contains(x)
        })
        // Side: the sleeve lies across the body. Its inner lines are painted
        // over with the cloth beside them; the silhouette stays the artist's.
        var sideTorso = cut(x: 96...206, y: 536...624)
        let original = sideTorso
        func nearEdge(_ x: Int, _ y: Int) -> Bool {
            if y - pad < 3 || original.height - pad - 1 - y < 5 { return true }
            for dy in -9...9 {
                for dx in -9...9 where dx * dx + dy * dy <= 81 {
                    let px = x + dx, py = y + dy
                    if py >= pad, py < original.height - pad, !original.opaque(px, py) { return true }
                }
            }
            return false
        }
        for y in pad..<original.height - pad {
            for x in pad..<original.width - pad where original.opaque(x, y) && original.dark(x, y)
                && !nearEdge(x, y) {
                var filled = false
                for distance in 1..<original.width where !filled {
                    for sx in [x - distance, x + distance] where original.opaque(sx, y) && original.green(sx, y)
                        && !original.dark(sx, y) {
                        sideTorso.copy(x, y, from: sx, y); filled = true; break
                    }
                }
            }
        }

        guard let front = view(headX: 60...241, headY: 35...175, torso: frontTorso, torsoX: 94, torsoY: 176...281,
                               feetX: 150.5, sole: 372, eyes: [(125...136, 140...163), (167...178, 140...163)],
                               mouth: (151, 168)),
              let side = view(headX: 60...241, headY: 392...535, torso: outlined(sideTorso), torsoX: 96,
                              torsoY: 536...624, feetX: 152, sole: 730, eyes: [(113...121, 488...509)],
                              mouth: (104, 521)),
              let back = view(headX: 60...241, headY: 1122...1253, torso: backTorso, torsoX: 92, torsoY: 1254...1353,
                              feetX: 150.5, sole: 1444, eyes: [], mouth: (0, 0)) else { return nil }
        return Sheet(front: front, side: side, back: back)
    }

    // MARK: Palette sampled from the same sheet

    private struct Tone { var light: UInt32, mid: UInt32, dark: UInt32 }
    private static let line: UInt32 = 0x040604
    private static let cloth = Tone(light: 0x587335, mid: 0x436233, dark: 0x2F4A28)
    private static let denim = Tone(light: 0x2E3458, mid: 0x202645, dark: 0x161A33)
    private static let leather = Tone(light: 0x8F3B14, mid: 0x6A2C10, dark: 0x4A1E08)
    private static let skin = Tone(light: 0xFCCA99, mid: 0xF7AF77, dark: 0xE98A52)
    private static let hairDark: UInt32 = 0x441C15, hair: UInt32 = 0x623021
    private static let faceSkin: UInt32 = 0xFBC28F
    private static let mouthColor: UInt32 = 0x8A3A2C

    private static func far(_ tone: Tone) -> Tone { Tone(light: tone.mid, mid: tone.dark, dark: tone.dark) }

    // MARK: Skeleton

    private struct Limb { var start: CGPoint, bend: CGPoint, end: CGPoint, endAngle: CGFloat }

    /// The standing frames differ a little per direction; the skeleton follows
    /// the frame it is dressed with. All values are sheet pixels.
    private struct Build {
        var hip: CGFloat                 // height of the hip joints = pivot of the lean
        var hipSpread: CGFloat
        var thigh: CGFloat, shin: CGFloat, ankle: CGFloat, legRadius: CGFloat
        var shoulder: CGPoint            // right shoulder; the left one is mirrored
        var neck: CGPoint
    }

    private struct Rig {
        let pose: AgentPose
        let build: Build
        let side: Bool
        let direction: CGFloat           // +1 facing right, -1 facing left, 0 front/back
        let lean: CGFloat
        let leftArm: Limb, rightArm: Limb, leftLeg: Limb, rightLeg: Limb
        let lift: CGFloat

        init(_ pose: AgentPose) {
            self.pose = pose
            let isSide = pose.facing == .left || pose.facing == .right
            side = isSide
            direction = pose.facing == .left ? -1 : pose.facing == .right ? 1 : 0
            let build = isSide
                ? Build(hip: 110, hipSpread: 12, thigh: 40, shin: 38, ankle: 32, legRadius: 22,
                        shoulder: CGPoint(x: 7, y: 164), neck: CGPoint(x: 6, y: 194))
                : Build(hip: 95, hipSpread: 21, thigh: 33, shin: 32, ankle: 30, legRadius: 20,
                        shoulder: CGPoint(x: 52, y: 167), neck: CGPoint(x: 0, y: pose.facing == .back ? 191 : 196))
            self.build = build
            let lean = radians(safeAngle(pose, .torsoLean))
            self.lean = lean
            // The side frame faces left; facing right mirrors its offsets.
            let flip: CGFloat = pose.facing == .right ? -1 : 1
            func body(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                let local = rotated(CGPoint(x: x, y: y - build.hip), by: lean)
                return CGPoint(x: local.x, y: local.y + build.hip)
            }
            func arm(left: Bool) -> Limb {
                let shoulder: AgentJoint = left ? .leftShoulder : .rightShoulder
                let elbow: AgentJoint = left ? .leftElbow : .rightElbow
                let wrist: AgentJoint = left ? .leftWrist : .rightWrist
                let x = isSide ? build.shoulder.x * flip + (left ? -2 : 2) : (left ? -1 : 1) * build.shoulder.x
                let start = body(x, build.shoulder.y)
                let upper = radians(safeAngle(pose, shoulder)) + lean
                let lower = upper + radians(safeAngle(pose, elbow))
                let bend = offset(start, length: 33, angle: upper)
                return Limb(start: start, bend: bend, end: offset(bend, length: 31, angle: lower),
                            endAngle: lower + radians(safeAngle(pose, wrist)))
            }
            func leg(left: Bool) -> Limb {
                let hip: AgentJoint = left ? .leftHip : .rightHip
                let knee: AgentJoint = left ? .leftKnee : .rightKnee
                // In profile the near leg stands a little behind the far one, as drawn.
                let near = left == (pose.facing != .right)
                let x = isSide ? (near ? build.hipSpread + 1 : -build.hipSpread) * flip : (left ? -1 : 1) * build.hipSpread
                let start = CGPoint(x: x, y: build.hip)
                let upper = radians(safeAngle(pose, hip))
                let lower = upper + radians(safeAngle(pose, knee))
                let bend = offset(start, length: build.thigh, angle: upper)
                return Limb(start: start, bend: bend, end: offset(bend, length: build.shin, angle: lower), endAngle: lower)
            }
            leftArm = arm(left: true); rightArm = arm(left: false)
            leftLeg = leg(left: true); rightLeg = leg(left: false)
            // Bend either leg freely without letting its sole fall through the
            // ground. The lower of the two feet remains the contact anchor.
            lift = -(min(leftLeg.end.y, rightLeg.end.y) - build.ankle)
        }

        func body(_ point: CGPoint) -> CGPoint {
            let local = rotated(CGPoint(x: point.x, y: point.y - build.hip), by: lean)
            return CGPoint(x: local.x, y: local.y + build.hip)
        }
    }

    // MARK: Drawing

    /// Scene units per sheet pixel: the same height as the walking employee.
    private static let sceneScale: CGFloat = 310.0 / 339.0

    static func draw(in c: CGContext, pose: AgentPose, scale: CGFloat = 1) {
        guard pose.x.isFinite, pose.y.isFinite, scale.isFinite, scale > 0, scale <= 4 else { return }
        let rig = Rig(pose)
        c.saveGState()
        defer { c.restoreGState() }
        c.setShouldAntialias(false)
        c.interpolationQuality = .none
        c.translateBy(x: CGFloat(pose.x).rounded(), y: CGFloat(pose.y).rounded())
        c.scaleBy(x: scale * sceneScale, y: scale * sceneScale)

        let feetMin = min(rig.leftLeg.end.x, rig.rightLeg.end.x) - 30
        let feetMax = max(rig.leftLeg.end.x, rig.rightLeg.end.x) + 30
        c.setFillColor(color(0x2E2B26, alpha: 0.19))
        raster(in: c, bounds: CGRect(x: feetMin, y: -6, width: feetMax - feetMin, height: 12)) { p in
            let u = (p.x - (feetMin + feetMax) / 2) / ((feetMax - feetMin) / 2), v = p.y / 6
            return u * u + v * v <= 1 ? 0 : nil
        }
        c.translateBy(x: 0, y: rig.lift)

        let view: View? = sheet.map { rig.side ? $0.side : pose.facing == .back ? $0.back : $0.front }
        // Facing left shows the left side of the body, so its limbs are in front.
        let leftIsNear = pose.facing != .right
        let nearArm = leftIsNear ? rig.leftArm : rig.rightArm, farArm = leftIsNear ? rig.rightArm : rig.leftArm
        let nearLeg = leftIsNear ? rig.leftLeg : rig.rightLeg, farLeg = leftIsNear ? rig.rightLeg : rig.leftLeg

        switch pose.facing {
        case .left, .right:
            arm(in: c, farArm, far: true)
            leg(in: c, farLeg, rig: rig, far: true)
            leg(in: c, nearLeg, rig: rig, far: false)
            torso(in: c, rig: rig, view: view)
            head(in: c, rig: rig, view: view)
            arm(in: c, nearArm, far: false)
        case .back:
            // Seen from behind, the arms are on the far side of the body.
            arm(in: c, rig.leftArm, far: false); arm(in: c, rig.rightArm, far: false)
            leg(in: c, rig.leftLeg, rig: rig, far: false); leg(in: c, rig.rightLeg, rig: rig, far: false)
            torso(in: c, rig: rig, view: view)
            head(in: c, rig: rig, view: view)
        case .front:
            leg(in: c, rig.leftLeg, rig: rig, far: false); leg(in: c, rig.rightLeg, rig: rig, far: false)
            torso(in: c, rig: rig, view: view)
            // An arm brought up in front of the face covers it; a hanging one
            // stays under the hair that falls over the shoulders.
            let raised = [rig.leftArm, rig.rightArm].map { max($0.end.y, $0.bend.y) > rig.build.neck.y - 18 }
            for (limb, up) in zip([rig.leftArm, rig.rightArm], raised) where !up { arm(in: c, limb, far: false) }
            head(in: c, rig: rig, view: view)
            for (limb, up) in zip([rig.leftArm, rig.rightArm], raised) where up { arm(in: c, limb, far: false) }
        }
    }

    private static func arm(in c: CGContext, _ limb: Limb, far isFar: Bool) {
        tube(in: c, [limb.start, limb.bend, limb.end], radii: [19.5, 19.5, 19], tone: isFar ? far(cloth) : cloth)
        // A closed fist, as on the sheet: slightly wider than long, one knuckle line.
        let along = CGPoint(x: sin(limb.endAngle), y: -cos(limb.endAngle))
        let across = CGPoint(x: along.y, y: -along.x)
        let center = CGPoint(x: limb.end.x + along.x * 10, y: limb.end.y + along.y * 10)
        let tone = isFar ? far(skin) : skin
        raster(in: c, bounds: CGRect(x: center.x - 21, y: center.y - 21, width: 42, height: 42)) { p in
            let u = (p.x - center.x) * along.x + (p.y - center.y) * along.y
            let v = (p.x - center.x) * across.x + (p.y - center.y) * across.y
            let reach = sqrt((u / 16.5) * (u / 16.5) + (v / 19) * (v / 19))
            guard reach <= 1 else { return nil }
            if reach > 1 - lineWeight / 17 { return line }
            if u > 3, u < 9, v > 2, v < 7 { return tone.dark }
            let lit = p.x - center.x - (p.y - center.y) * 1.3
            return lit < -4 ? tone.light : lit > 7 ? tone.dark : tone.mid
        }
    }

    private static func leg(in c: CGContext, _ limb: Limb, rig: Rig, far isFar: Bool) {
        let r = rig.build.legRadius
        tube(in: c, [limb.start, limb.bend, limb.end], radii: [r, r, r - 1], tone: isFar ? far(denim) : denim)
        // Shoes stay level under the ankle so the sole always meets the floor.
        let tone = isFar ? far(leather) : leather
        let y = limb.end.y - rig.build.ankle + 16.5
        let heel = CGPoint(x: limb.end.x - (rig.side ? rig.direction * 12 : 7), y: y)
        let toe = CGPoint(x: limb.end.x + (rig.side ? rig.direction * 24 : 7), y: y)
        tube(in: c, [heel, toe], radii: [16.5, rig.side ? 15.5 : 16.5], tone: tone, flatBase: y - 16.5)
    }

    private static func torso(in c: CGContext, rig: Rig, view: View?) {
        guard let view else {
            tube(in: c, [CGPoint(x: 0, y: rig.build.hip + 12), rig.body(CGPoint(x: 0, y: rig.build.neck.y - 34))],
                 radii: [rig.side ? 44 : 46, rig.side ? 42 : 48], tone: cloth)
            return
        }
        place(view.torso, in: c, pivot: CGPoint(x: 0, y: rig.build.hip), angle: rig.lean, mirrored: rig.pose.facing == .right)
    }

    private static func head(in c: CGContext, rig: Rig, view: View?) {
        let mirrored = rig.pose.facing == .right
        let tilt = rig.lean + radians(safeAngle(rig.pose, .headTilt))
        let neck = rig.body(CGPoint(x: (mirrored ? -1 : 1) * rig.build.neck.x, y: rig.build.neck.y))
        let rest = CGPoint(x: (mirrored ? -1 : 1) * rig.build.neck.x, y: rig.build.neck.y)
        c.saveGState()
        defer { c.restoreGState() }
        // Carry the head from its resting place to wherever the neck now is.
        c.translateBy(x: neck.x, y: neck.y)
        c.rotate(by: -tilt)
        c.translateBy(x: -rest.x, y: -rest.y)
        guard let view else {
            let center = CGPoint(x: rest.x, y: rest.y + 66)
            raster(in: c, bounds: CGRect(x: center.x - 84, y: center.y - 72, width: 168, height: 144)) { p in
                let reach = hypot((p.x - center.x) / 82, (p.y - center.y) / 70)
                return reach > 1 ? nil : reach > 0.93 ? line : hair
            }
            return
        }
        if mirrored { c.scaleBy(x: -1, y: 1) }
        // The chin is only a cut edge once the head leaves its resting angle.
        let part = abs(tilt) > 0.05 && rig.pose.facing == .front ? view.tiltedHead : view.head
        c.draw(part.image, in: part.rect)
        guard rig.pose.facing != .back else { return }  // Rear hair never shows a face.
        face(in: c, pose: rig.pose, view: view, profile: rig.side)
    }

    /// Expression is painted onto the authored face only where a parameter
    /// leaves its neutral value, so the resting face is the sheet's own.
    private static func face(in c: CGContext, pose: AgentPose, view: View, profile: Bool) {
        let eyeOpen = bounded(pose.face.eyes, within: 0...1, fallback: 1)
        let brows = bounded(pose.face.brows, within: -1...1, fallback: 0)
        let mouth = bounded(pose.face.mouth, within: -1...1, fallback: 0)
        let mouthOpen = bounded(pose.face.mouthOpen, within: 0...1, fallback: 0)
        func block(_ rect: CGRect, _ hex: UInt32) {
            c.setFillColor(color(hex))
            c.fill(CGRect(x: (rect.minX / 3).rounded() * 3, y: (rect.minY / 3).rounded() * 3,
                          width: max(3, (rect.width / 3).rounded() * 3), height: max(3, (rect.height / 3).rounded() * 3)))
        }
        for (index, eye) in view.eyes.enumerated() {
            if eyeOpen < 0.95 {
                // A lid comes down over the authored eye; shut, it is one line.
                let lid = (eye.height * (1 - eyeOpen)).rounded()
                c.setFillColor(color(faceSkin))
                c.fill(CGRect(x: eye.minX - 1, y: eye.maxY - lid, width: eye.width + 2, height: lid + 1))
                if eyeOpen < 0.12 {
                    c.setFillColor(color(line))
                    c.fill(CGRect(x: eye.minX, y: eye.minY, width: eye.width, height: 3))
                }
            }
            if abs(brows) > 0.05 {
                // The outer end rises or falls; in profile the only brow slopes forward.
                let outward: CGFloat = profile ? -1 : index == 0 ? -1 : 1
                let base = eye.maxY + 5 + brows * 3
                for step in 0..<3 {
                    let x = eye.midX + CGFloat(step - 1) * 6 - 3
                    block(CGRect(x: x, y: base + CGFloat(step - 1) * outward * brows * 3, width: 6, height: 3), hairDark)
                }
            }
        }
        let m = view.mouth
        if mouthOpen > 0.1 {
            let height = 3 + mouthOpen * 6
            block(CGRect(x: m.x - (profile ? 3 : 6), y: m.y - height + 3, width: profile ? 6 : 12, height: height), mouthColor)
        } else if abs(mouth) > 0.05 {
            let lift = (mouth * 3).rounded()
            block(CGRect(x: m.x - (profile ? 3 : 6), y: m.y, width: profile ? 6 : 12, height: 3), mouthColor)
            if !profile {
                block(CGRect(x: m.x - 9, y: m.y + lift, width: 3, height: 3), mouthColor)
                block(CGRect(x: m.x + 6, y: m.y + lift, width: 3, height: 3), mouthColor)
            } else {
                block(CGRect(x: m.x + 3, y: m.y + lift, width: 3, height: 3), mouthColor)
            }
        }
    }

    private static func place(_ part: Part, in c: CGContext, pivot: CGPoint, angle: CGFloat, mirrored: Bool) {
        c.saveGState()
        c.translateBy(x: pivot.x, y: pivot.y)
        c.rotate(by: -angle)
        c.translateBy(x: -pivot.x, y: -pivot.y)
        if mirrored { c.scaleBy(x: -1, y: 1) }
        c.draw(part.image, in: part.rect)
        c.restoreGState()
    }

    // MARK: Pixel rasterizers

    private static let cell: CGFloat = 3

    /// Paints whole sheet-sized pixels on a grid fixed to the body, merging
    /// runs of one colour. `paint` returns nil outside the shape; 0 keeps the
    /// fill colour already set on the context.
    private static func raster(in c: CGContext, bounds: CGRect, paint: (CGPoint) -> UInt32?) {
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              bounds.width < 2_000, bounds.height < 2_000 else { return }
        let firstColumn = Int((bounds.minX / cell).rounded(.down)), lastColumn = Int((bounds.maxX / cell).rounded(.up))
        let firstRow = Int((bounds.minY / cell).rounded(.down)), lastRow = Int((bounds.maxY / cell).rounded(.up))
        for row in firstRow...lastRow {
            var runStart = firstColumn, runColor: UInt32?
            func flush(until column: Int) {
                guard let runColor, column > runStart else { return }
                if runColor != 0 { c.setFillColor(color(runColor)) }
                c.fill(CGRect(x: CGFloat(runStart) * cell, y: CGFloat(row) * cell,
                              width: CGFloat(column - runStart) * cell, height: cell))
            }
            for column in firstColumn...lastColumn {
                let value = paint(CGPoint(x: (CGFloat(column) + 0.5) * cell, y: (CGFloat(row) + 0.5) * cell))
                if value != runColor { flush(until: column); runStart = column; runColor = value }
            }
            flush(until: lastColumn + 1)
        }
    }

    /// One continuous outlined shape along a jointed path, so an elbow or a
    /// knee never shows a seam. Light falls from the upper left as on the sheet.
    private static func tube(in c: CGContext, _ points: [CGPoint], radii: [CGFloat], tone: Tone,
                             flatBase: CGFloat? = nil) {
        guard points.count >= 2, points.count == radii.count,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return }
        let reach = (radii.max() ?? 0) + cell
        let xs = points.map(\.x), ys = points.map(\.y)
        let bounds = CGRect(x: xs.min()! - reach, y: ys.min()! - reach,
                            width: xs.max()! - xs.min()! + reach * 2, height: ys.max()! - ys.min()! + reach * 2)
        raster(in: c, bounds: bounds) { p in
            if let flatBase, p.y < flatBase { return nil }
            var depth = -CGFloat.greatestFiniteMagnitude, nearest = points[0], radius = radii[0]
            for index in 0..<points.count - 1 {
                let a = points[index], b = points[index + 1]
                let dx = b.x - a.x, dy = b.y - a.y
                let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(0.001, dx * dx + dy * dy)))
                let q = CGPoint(x: a.x + dx * t, y: a.y + dy * t)
                let r = radii[index] + (radii[index + 1] - radii[index]) * t
                let inside = r - hypot(p.x - q.x, p.y - q.y)
                if inside > depth { depth = inside; nearest = q; radius = r }
            }
            guard depth >= 0 else { return nil }
            if depth < lineWeight || flatBase.map({ p.y - $0 < lineWeight }) == true { return line }
            let lit = ((p.x - nearest.x) * -0.55 + (p.y - nearest.y) * 0.8) / radius
            return lit > 0.3 ? tone.light : lit < -0.3 ? tone.dark : tone.mid
        }
    }

    // MARK: Numbers

    private static func radians(_ degrees: CGFloat) -> CGFloat { degrees * .pi / 180 }
    private static func safeAngle(_ pose: AgentPose, _ joint: AgentJoint) -> CGFloat {
        bounded(pose.angle(joint), within: joint.limits, fallback: 0)
    }
    private static func bounded(_ value: Double, within limits: ClosedRange<Double>, fallback: Double) -> CGFloat {
        CGFloat(value.isFinite ? max(limits.lowerBound, min(limits.upperBound, value)) : fallback)
    }
    private static func rotated(_ point: CGPoint, by angle: CGFloat) -> CGPoint {
        CGPoint(x: point.x * cos(angle) + point.y * sin(angle), y: -point.x * sin(angle) + point.y * cos(angle))
    }
    private static func offset(_ point: CGPoint, length: CGFloat, angle: CGFloat) -> CGPoint {
        CGPoint(x: point.x + sin(angle) * length, y: point.y - cos(angle) * length)
    }
    private static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
}
