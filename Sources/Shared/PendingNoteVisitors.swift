import AppKit

/// One garden visitor per personal reminder. Identity, seat and walking phase
/// survive redraws and host restarts; only the real date advances the waiting
/// label. This layer is intentionally absent from the room's window backdrop.
enum PendingNoteVisitors {
    struct Motion: Equatable {
        let offset: CGPoint
        let direction: PixelWalkDirection
        let distance: CGFloat
        let isMoving: Bool
    }

    struct Placement {
        let note: PendingNote
        let slot: Int
        let cell: CGRect
        var bubble: CGRect
        let feet: CGPoint
        let spriteHeight: CGFloat
        let scale: CGFloat
        let motion: Motion
        let accent: UInt32
        let waitingLabel: String
        /// Every visitor carries a card. In a crowd the cards move up onto a
        /// board in the sky and the person wears the matching number.
        let showsBubble: Bool
        /// Place in the queue (0 = first): priority, then discussion heat, then wait.
        let rank: Int

        var spriteBounds: CGRect {
            CGRect(x: feet.x - spriteHeight * 0.5, y: feet.y,
                   width: spriteHeight, height: spriteHeight + 2 * scale)
        }
    }

    private static let palette: [UInt32] = [0x487A68, 0x8C6AAA, 0xB87840, 0x447F9D,
                                            0xA65D73, 0x6E7D3F, 0x946B4C, 0x4F7B85]
    // Character size follows the scene's scale, not how many notes happen to
    // exist. Leave enough vertical space for an adult silhouette and its card;
    // squeezing the whole queue into half the scene made every person tiny.
    private static let spriteHeight: CGFloat = 144
    private static let rowPitch: CGFloat = 250
    private static let rowDepth: CGFloat = 110
    private static let bottomMargin: CGFloat = 82
    private static let bubbleHeight: CGFloat = 68
    private static let bubbleGap: CGFloat = 22
    static let maximumBubbles = 8

    /// Swift's randomized hash must never decide a visitor's visual identity.
    static func identitySeed(_ id: String) -> UInt64 {
        id.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
    }

    static func motion(for id: String, at date: Date, reduceMotion: Bool) -> Motion {
        guard !reduceMotion else { return Motion(offset: .zero, direction: .down, distance: 0, isMoving: false) }
        let seed = identitySeed(id)
        let halfWidth = CGFloat(14 + seed % 9)
        let halfDepth = CGFloat(6 + (seed >> 8) % 7)
        let speed = CGFloat(7 + (seed >> 16) % 5)
        let pause = Double(5 + (seed >> 24) % 4)
        let nodes = [CGPoint(x: -halfWidth, y: -halfDepth), CGPoint(x: halfWidth, y: -halfDepth),
                     CGPoint(x: halfWidth, y: halfDepth), CGPoint(x: -halfWidth, y: halfDepth)]
        let headings: [PixelWalkDirection] = [.right, .up, .left, .down]
        let lengths = [halfWidth * 2, halfDepth * 2, halfWidth * 2, halfDepth * 2]
        let cycle = lengths.reduce(0.0) { $0 + Double($1 / speed) + pause }
        let clock = date.timeIntervalSinceReferenceDate
        var phase = WorldAtmosphere.positiveRemainder((clock.isFinite ? clock : 0)
            + Double(seed % 10_000), cycle)
        var travelled: CGFloat = 0
        for index in 0..<4 {
            let duration = Double(lengths[index] / speed)
            let start = nodes[index], end = nodes[(index + 1) % 4]
            if phase < duration {
                let t = CGFloat(phase / duration)
                return Motion(offset: CGPoint(x: start.x + (end.x - start.x) * t,
                                              y: start.y + (end.y - start.y) * t),
                    direction: headings[index], distance: travelled + lengths[index] * t, isMoving: true)
            }
            phase -= duration; travelled += lengths[index]
            if phase < pause {
                return Motion(offset: end, direction: headings[index], distance: travelled, isMoving: false)
            }
            phase -= pause
        }
        return Motion(offset: nodes[0], direction: .down, distance: 0, isMoving: false)
    }

    static func placements(notes: [PendingNote], bounds: CGRect, at date: Date,
                           reduceMotion: Bool) -> [Placement] {
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { return [] }
        var seen = Set<String>()
        let unique = notes.filter { seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
        guard !unique.isEmpty else { return [] }
        let grid = PendingNote.visitorVariants
        var seats: [String: Int] = [:], occupied = Set<Int>()
        for note in unique {
            if let slot = note.slot, slot >= 0, occupied.insert(slot).inserted {
                seats[note.id] = slot
            }
        }
        // Compatibility for snapshots written before slots were introduced.
        // New notes persist their seat, so deleting a neighbor cannot move them.
        for note in unique where seats[note.id] == nil {
            let first = Int(identitySeed(note.id) % UInt64(grid))
            var slot = (0..<grid).map({ (first + $0) % grid }).first(where: { !occupied.contains($0) }) ?? grid
            while occupied.contains(slot) { slot += 1 }
            occupied.insert(slot); seats[note.id] = slot
        }
        // First eight: two staggered ground rows, four people each. Alternating columns
        // let the farther people stand between the nearer cards, so enlarging
        // a person never pushes their feet up onto the fence or mountains.
        // The management panel retains full-size text beside its small preview.
        let columns = 4
        let scale = min(bounds.width / 1672, bounds.height / 941)
        let margin = max(24 * scale, min(bounds.width * 0.04, 60 * scale))
        let cellWidth = (bounds.width - margin * 2) / CGFloat(columns * 2)
        let bubbleWidth = min(210 * scale, cellWidth - 12 * scale)
        let hudScale = min(bounds.height / 941, bounds.width / 400)
        let firstFeetY = max(bottomMargin * scale, 60 * hudScale + 24 * scale)
        var ranks: [String: Int] = [:]
        for (index, note) in PendingNote.ranked(unique).enumerated() { ranks[note.id] = index }
        let people: [Placement] = unique.compactMap { note in
            guard let slot = seats[note.id] else { return nil }
            let centerX: CGFloat, baseY: CGFloat
            if slot < grid {
                let row = slot / columns, column = (slot % columns) * 2 + row
                centerX = bounds.minX + margin + (CGFloat(column) + 0.5) * cellWidth
                baseY = bounds.minY + firstFeetY + CGFloat(row) * rowDepth * scale
            } else {
                // The crowd: seats past the first eight scatter over the same
                // ground band with an R2 low-discrepancy sequence, so the yard
                // fills evenly as it grows and people freely overlap. A seat's
                // spot depends only on its number, so it never jumps around.
                let n = Double(slot - grid + 1)
                let fx = CGFloat((0.5 + n * 0.7548776662466927).truncatingRemainder(dividingBy: 1))
                let fy = CGFloat((0.5 + n * 0.5698402909980532).truncatingRemainder(dividingBy: 1))
                let span = bounds.width - margin * 2 - cellWidth
                centerX = bounds.minX + margin + cellWidth * 0.5 + fx * max(0, span)
                baseY = bounds.minY + firstFeetY + fy * rowDepth * 1.1 * scale
            }
            let movement = motion(for: note.id, at: date, reduceMotion: reduceMotion)
            let cell = CGRect(x: centerX - cellWidth / 2,
                y: baseY - 14 * scale, width: cellWidth, height: rowPitch * scale)
            return Placement(note: note, slot: slot, cell: cell,
                bubble: CGRect(x: centerX - bubbleWidth / 2, y: baseY + (spriteHeight + bubbleGap) * scale,
                    width: bubbleWidth, height: bubbleHeight * scale),
                feet: CGPoint(x: centerX + movement.offset.x * scale, y: baseY + movement.offset.y * scale),
                spriteHeight: spriteHeight * scale, scale: scale, motion: movement,
                accent: palette[slot % palette.count],
                waitingLabel: note.waitingLabel(at: date),
                showsBubble: true, rank: ranks[note.id] ?? 0)
        }
        return people.count > maximumBubbles ? board(people, bounds: bounds, scale: scale, margin: margin) : people
    }

    /// A crowd's cards can't all hang over heads without burying each other,
    /// so they line up on a board above the crowd instead: columns follow
    /// where people stand from left to right, and inside a column the head
    /// of the queue is on top. Positions depend only on seats and ranks.
    private static func board(_ people: [Placement], bounds: CGRect, scale s: CGFloat, margin: CGFloat) -> [Placement] {
        let gap = 6 * s
        let tallest = people.map { $0.cell.minY + 14 * s + $0.spriteHeight }.max() ?? bounds.minY
        let floor = tallest + 12 * s + 18 * s + 5 * s + gap  // above every number tag, wherever they walk
        let ceiling = bounds.maxY - 44 * s                 // clear of the menu bar on the desktop
        let width = bounds.width - margin * 2
        var columns = max(1, Int((width + gap) / (190 * s + gap)))
        columns = min(columns, people.count)
        let rows = Int(ceil(Double(people.count) / Double(columns)))
        let cardWidth = min(250 * s, (width - CGFloat(columns - 1) * gap) / CGFloat(columns))
        let cardHeight = max(30 * s, min(bubbleHeight * s, (ceiling - floor - CGFloat(rows - 1) * gap) / CGFloat(rows)))
        let used = CGFloat(columns) * cardWidth + CGFloat(columns - 1) * gap
        let left = bounds.minX + margin + (width - used) / 2
        let byPosition = people.enumerated().sorted {
            ($0.element.cell.midX, $0.element.slot) < ($1.element.cell.midX, $1.element.slot) }
        var result = people
        for column in 0..<columns {
            let start = column * rows, end = min(start + rows, byPosition.count)
            guard start < end else { break }
            let stack = byPosition[start..<end].sorted { $0.element.rank < $1.element.rank }
            for (row, entry) in stack.enumerated() {
                result[entry.offset].bubble = CGRect(x: left + CGFloat(column) * (cardWidth + gap),
                    y: floor + CGFloat(rows - 1 - row) * (cardHeight + gap), width: cardWidth, height: cardHeight)
            }
        }
        return result
    }

    static func draw(in c: CGContext, bounds: CGRect, notes: [PendingNote], world: SceneWorld,
                     at date: Date, reduceMotion: Bool) {
        let visitors = placements(notes: notes, bounds: bounds, at: date, reduceMotion: reduceMotion)
        guard !visitors.isEmpty else { return }
        let crowded = visitors.count > maximumBubbles
        let darkness = CGFloat(world.environment(at: date).darkness)
        let underwater = world.theme == .underwater
        c.saveGState(); c.clip(to: bounds); c.setShouldAntialias(false); c.interpolationQuality = .none
        // Far feet first, like the rest of the game's flat foreground layers.
        for visitor in visitors.sorted(by: { $0.feet.y > $1.feet.y }) {
            let s = visitor.scale
            var feet = visitor.feet
            if underwater {
                let seconds = date.timeIntervalSinceReferenceDate
                let phase = reduceMotion || !seconds.isFinite ? 0 : seconds
                let bob = sin(phase * 1.6 + Double(visitor.slot)) * 7
                feet.y += (16 + bob) * s
            } else {
                c.setFillColor(WorldAtmosphere.color(0x29372B, alpha: 0.25).cgColor)
                c.fill(CGRect(x: feet.x - 25 * s, y: feet.y - 2 * s,
                              width: 50 * s, height: 6 * s).integral)
            }
            // Limit the tinted backing surface to the visitor and equipment.
            let layerBounds = CGRect(x: feet.x - visitor.spriteHeight, y: feet.y - 4 * s,
                                     width: visitor.spriteHeight * 2, height: visitor.spriteHeight + 8 * s).integral
            c.saveGState(); c.beginTransparencyLayer(in: layerBounds, auxiliaryInfo: nil)
            let drawn = PendingVisitorSprites.draw(in: c, variant: visitor.slot,
                direction: visitor.motion.direction, distance: visitor.motion.distance,
                isMoving: visitor.motion.isMoving, feet: feet, targetHeight: visitor.spriteHeight)
            if !drawn { fallbackVisitor(in: c, visitor: visitor, feet: feet) }
            if underwater {
                let rear = visitor.motion.direction == .up
                UnderwaterWorkplaceScene.gear(in: c, feet: feet, height: visitor.spriteHeight * 0.83,
                                              tank: rear, scale: s * 0.56, visor: !rear)
            }
            if darkness > 0.001 {
                c.setBlendMode(.sourceAtop)
                c.setFillColor(WorldAtmosphere.color(0x324562, alpha: darkness * 0.38).cgColor)
                c.fill(visitor.spriteBounds.offsetBy(dx: 0, dy: feet.y - visitor.feet.y))
            }
            c.endTransparencyLayer(); c.restoreGState()
            // Up to eight visitors never overlap, so each card is drawn with its owner.
            if !crowded { drawBubble(in: c, visitor: visitor) }
            else { drawTag(in: c, visitor: visitor, feet: feet) }
        }
        if crowded {
            // The board: one card per visitor, numbered like the tags below.
            for visitor in visitors { drawBubble(in: c, visitor: visitor, tail: false) }
        }
        c.restoreGState()
    }

    private static func fallbackVisitor(in c: CGContext, visitor: Placement, feet: CGPoint) {
        let s = visitor.spriteHeight / 88, x = feet.x, y = feet.y
        c.setFillColor(WorldAtmosphere.color(0x342B25).cgColor)
        c.fill(CGRect(x: x - 14 * s, y: y, width: 10 * s, height: 28 * s))
        c.fill(CGRect(x: x + 4 * s, y: y, width: 10 * s, height: 28 * s))
        c.setFillColor(WorldAtmosphere.color(visitor.accent).cgColor)
        c.fill(CGRect(x: x - 18 * s, y: y + 24 * s, width: 36 * s, height: 34 * s))
        c.setFillColor(WorldAtmosphere.color(0x8B6041).cgColor)
        c.fill(CGRect(x: x - 15 * s, y: y + 56 * s, width: 30 * s, height: 30 * s))
    }

    static func summary(_ text: String) -> String {
        // Links are for the panel's button; on a two-line card they are only noise.
        let compact = text.split(whereSeparator: \.isWhitespace)
            .filter { !$0.hasPrefix("https://") && !$0.hasPrefix("http://") }.joined(separator: " ")
        return compact.count > 56 ? String(compact.prefix(55)) + "…" : compact
    }

    private struct BubbleKey: Hashable {
        let id: String, text: String, waiting: String
        let slot: Int, width: Int, height: Int, scale: Int
        let accent: UInt32
        let rank: Int, priority: Int, heat: Int
    }
    private static let frameColor: UInt32 = 0x51412F, urgentColor: UInt32 = 0xB23A2E

    private static let bubbleLock = NSLock()
    /// One rendered card per visitor and size. The waiting label changes every
    /// minute, so caching by full content would grow without bound; a newer
    /// card for the same visitor simply replaces the old one.
    private struct BubbleSlot: Hashable { let id: String; let width: Int, height: Int, scale: Int }
    private static var bubbleImages: [BubbleSlot: (key: BubbleKey, image: CGImage)] = [:]

    private static func drawBubble(in c: CGContext, visitor: Placement, tail drawsTail: Bool = true) {
        let r = visitor.bubble, s = visitor.scale
        guard drawsTail else { if let image = bubbleImage(visitor) { c.draw(image, in: r) }; return }
        let tail = CGMutablePath()
        tail.addLines(between: [CGPoint(x: visitor.feet.x - 5 * s, y: r.minY + 2 * s),
            CGPoint(x: visitor.feet.x + 5 * s, y: r.minY + 2 * s),
            CGPoint(x: visitor.feet.x, y: r.minY - 7 * s)])
        tail.closeSubpath(); c.addPath(tail)
        let urgent = visitor.note.priorityLevel == PendingNote.highPriority
        c.setFillColor(WorldAtmosphere.color(urgent ? urgentColor : frameColor).cgColor); c.fillPath()
        if let image = bubbleImage(visitor) { c.draw(image, in: r) }
    }

    private struct TagKey: Hashable { let number: Int, scale: Int; let accent: UInt32; let lark: Bool }
    private static var tagImages: [TagKey: CGImage] = [:]

    /// A numbered ticket above the head of a crowd member without a card.
    private static func drawTag(in c: CGContext, visitor: Placement, feet: CGPoint) {
        let s = visitor.scale
        let label = String(visitor.rank + 1)
        let size = CGSize(width: CGFloat(14 + 8 * label.count) * s, height: 18 * s)
        let key = TagKey(number: visitor.rank + 1, scale: Int((s * 10_000).rounded()), accent: visitor.accent,
                         lark: visitor.note.isFromLark)
        bubbleLock.lock()
        var image = tagImages[key]
        if image == nil, let t = CGContext(data: nil, width: max(1, Int(ceil(size.width * 2))),
            height: max(1, Int(ceil(size.height * 2))), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) {
            t.scaleBy(x: 2, y: 2); t.setShouldAntialias(false)
            let body = CGRect(origin: .zero, size: size)
            t.setFillColor(WorldAtmosphere.color(0x51412F).cgColor); t.fill(body)
            t.setFillColor(WorldAtmosphere.color(key.lark ? 0x3370FF : visitor.accent).cgColor)
            t.fill(body.insetBy(dx: 2 * s, dy: 2 * s))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: t, flipped: false)
            t.setShouldAntialias(true)
            let centered = NSMutableParagraphStyle(); centered.alignment = .center
            (label as NSString).draw(in: CGRect(x: 0, y: 2 * s, width: size.width, height: 14 * s),
                withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 * s, weight: .bold),
                                 .foregroundColor: NSColor.white, .paragraphStyle: centered])
            NSGraphicsContext.restoreGraphicsState()
            image = t.makeImage()
            if tagImages.count >= 2048 { tagImages.removeAll(keepingCapacity: true) }
            tagImages[key] = image
        }
        bubbleLock.unlock()
        guard let image else { return }
        c.draw(image, in: CGRect(x: feet.x - size.width / 2, y: feet.y + visitor.spriteHeight + 5 * s,
                                 width: size.width, height: size.height).integral)
    }

    private static func bubbleImage(_ visitor: Placement) -> CGImage? {
        let r = visitor.bubble, s = visitor.scale
        let key = BubbleKey(id: visitor.note.id, text: summary(visitor.note.text), waiting: visitor.waitingLabel,
            slot: visitor.slot, width: Int(ceil(r.width * 2)), height: Int(ceil(r.height * 2)),
            scale: Int((s * 10_000).rounded()), accent: visitor.accent, rank: visitor.rank,
            priority: visitor.note.priorityLevel, heat: visitor.note.discussionHeat)
        bubbleLock.lock(); defer { bubbleLock.unlock() }
        let slot = BubbleSlot(id: key.id, width: key.width, height: key.height, scale: key.scale)
        if let cached = bubbleImages[slot], cached.key == key { return cached.image }
        guard let c = CGContext(data: nil, width: max(1, key.width), height: max(1, key.height),
            bitsPerComponent: 8, bytesPerRow: max(1, key.width) * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.scaleBy(x: 2, y: 2); c.setShouldAntialias(false)
        let body = CGRect(x: 0, y: 0, width: r.width, height: r.height)
        let corner = 3 * s
        let urgent = key.priority == PendingNote.highPriority
        c.setFillColor(WorldAtmosphere.color(urgent ? urgentColor : frameColor).cgColor)
        c.fill(body.insetBy(dx: corner, dy: 0)); c.fill(body.insetBy(dx: 0, dy: corner))
        c.setFillColor(WorldAtmosphere.color(0xF7E8C8).cgColor)
        c.fill(body.insetBy(dx: (urgent ? 3 : 2) * s, dy: (urgent ? 3 : 2) * s))
        c.setFillColor(WorldAtmosphere.color(urgent ? urgentColor : visitor.accent).cgColor)
        c.fill(CGRect(x: 10 * s, y: 7 * s, width: 14 * s, height: 14 * s))
        // A lively discussion shows a small flame and its message count at the
        // right end of the footer; the waiting label gives way to it.
        let heatText = key.heat > 0 ? String(key.heat) : ""
        let heatWidth = heatText.isEmpty ? 0 : CGFloat(13 + 8 * heatText.count) * s
        if !heatText.isEmpty {
            let x = r.width - 10 * s - heatWidth
            c.setFillColor(WorldAtmosphere.color(0xD9541E).cgColor)
            c.fill(CGRect(x: x + 2 * s, y: 8 * s, width: 5 * s, height: 2 * s))
            c.fill(CGRect(x: x + 1 * s, y: 10 * s, width: 7 * s, height: 5 * s))
            c.fill(CGRect(x: x + 2 * s, y: 15 * s, width: 4 * s, height: 3 * s))
            c.fill(CGRect(x: x + 3 * s, y: 18 * s, width: 2 * s, height: 2 * s))
            c.setFillColor(WorldAtmosphere.color(0xF6C445).cgColor)
            c.fill(CGRect(x: x + 3 * s, y: 9 * s, width: 3 * s, height: 4 * s))
            c.fill(CGRect(x: x + 4 * s, y: 13 * s, width: 1 * s, height: 2 * s))
        }
        if visitor.note.isFromLark {
            // A small blue corner tab marks notes that arrived from Lark.
            c.setFillColor(WorldAtmosphere.color(0x3370FF).cgColor)
            c.fill(CGRect(x: r.width - 13 * s, y: r.height - 13 * s, width: 9 * s, height: 9 * s))
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        c.setShouldAntialias(true)
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byWordWrapping
        paragraph.minimumLineHeight = 16.5 * s; paragraph.maximumLineHeight = 16.5 * s
        (key.text as NSString).draw(with: CGRect(x: 11 * s, y: 27 * s, width: r.width - 22 * s,
                                                 height: max(17 * s, r.height - 34 * s)),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: NSFont.systemFont(ofSize: 15 * s, weight: .medium),
                         .foregroundColor: WorldAtmosphere.color(0x3B3226), .paragraphStyle: paragraph])
        let footer = NSMutableParagraphStyle(); footer.lineBreakMode = .byTruncatingTail
        if !heatText.isEmpty {
            (heatText as NSString).draw(in: CGRect(x: r.width - 10 * s - heatWidth + 10 * s, y: 6 * s,
                                                   width: heatWidth - 10 * s, height: 16 * s),
                withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12.5 * s, weight: .bold),
                                 .foregroundColor: WorldAtmosphere.color(0xB5461A)])
        }
        (key.waiting as NSString).draw(in: CGRect(x: 31 * s, y: 6 * s,
                                                  width: r.width - 42 * s - (heatText.isEmpty ? 0 : heatWidth + 4 * s),
                                                  height: 16 * s),
            withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12.5 * s, weight: .medium),
                             .foregroundColor: WorldAtmosphere.color(0x67533A), .paragraphStyle: footer])
        let badge = NSMutableParagraphStyle(); badge.alignment = .center
        (String(key.rank + 1) as NSString).draw(in: CGRect(x: 10 * s, y: 7 * s, width: 14 * s, height: 14 * s),
            withAttributes: [.font: NSFont.monospacedDigitSystemFont(
                                 ofSize: (key.rank < 9 ? 11 : key.rank < 99 ? 8.5 : 6.5) * s, weight: .bold),
                             .foregroundColor: NSColor.white, .paragraphStyle: badge])
        NSGraphicsContext.restoreGraphicsState()
        guard let image = c.makeImage() else { return nil }
        // Departed visitors leave entries behind; start over rather than track them.
        if bubbleImages.count >= 512 { bubbleImages.removeAll(keepingCapacity: true) }
        bubbleImages[slot] = (key, image)
        return image
    }
}
