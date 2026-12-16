import AppKit

enum CharacterMood { case ready, working, speaking, focused, error }

final class CompanionCharacter: NSView {
    var mood: CharacterMood = .ready
    var onClick: (() -> Void)?
    var previewTime: Double?
    var motionAmount = 1.0
    private var timer: Timer?
    private let born = Date()
    private var reactionAt = 0.0
    private var hover = false
    private var tracking: NSTrackingArea?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Desktop Companion")
        setAccessibilityHelp("Pink animated companion. Click to chat. Drag to move.")
        timer = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] _ in
            guard let self = self, self.window?.isVisible == true, !NSApp.isHidden else { return }
            self.needsDisplay = true
        }
        RunLoop.main.add(timer!, forMode: .common)
    }
    required init?(coder: NSCoder) { fatalError("Not used") }
    deinit { timer?.invalidate() }
    override var isOpaque: Bool { false }
    func react() { reactionAt = previewTime ?? Date().timeIntervalSince(born); needsDisplay = true }
    override func accessibilityPerformPress() -> Bool { react(); onClick?(); return true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking = tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hover = true; react() }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseDown(with event: NSEvent) {
        guard let window = window else { return }
        let origin = window.frame.origin
        window.performDrag(with: event)
        if hypot(window.frame.origin.x - origin.x, window.frame.origin.y - origin.y) < 3 { react(); onClick?() }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let scale = min(bounds.width / 134, bounds.height / 150)
        let transform = NSAffineTransform()
        transform.translateX(by: (bounds.width - 134 * scale) / 2, yBy: (bounds.height - 150 * scale) / 2)
        transform.scale(by: scale); transform.concat()
        let time = previewTime ?? Date().timeIntervalSince(born)
        let energy = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : motionAmount
        let reduced = energy <= 0
        let age = time - reactionAt
        let reaction = age >= 0 && age < 1.2 ? sin(age / 1.2 * .pi) : 0
        let bob = (sin(time * (mood == .working ? 4 : 2.5)) * 2 + abs(sin(age * 8)) * reaction * 7) * energy
        let origin = NSPoint(x: 67, y: 75 + bob)
        func ellipse(_ rect: NSRect, _ color: NSColor) { color.setFill(); NSBezierPath(ovalIn: rect).fill() }
        func round(_ rect: NSRect, _ radius: CGFloat, _ color: NSColor) { color.setFill(); NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill() }
        let pink = NSColor(calibratedRed: 0.91, green: 0.28, blue: 0.57, alpha: 1)
        let light = NSColor(calibratedRed: 1, green: 0.59, blue: 0.77, alpha: 1)
        let ink = NSColor(calibratedRed: 0.19, green: 0.15, blue: 0.21, alpha: 1)
        let ox = origin.x - 67, oy = origin.y - 75
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect { NSRect(x: x + ox, y: y + oy, width: w, height: h) }
        ellipse(NSRect(x: 34, y: 18, width: 66, height: 7), NSColor.black.withAlphaComponent(0.07))
        let movement = NSAffineTransform()
        movement.translateX(by: 67, yBy: 75)
        let breath = sin(time * 2.4) * 0.014 * energy
        movement.scaleX(by: 1 + breath, yBy: 1 - breath)
        movement.rotate(byDegrees: (sin(time * 1.8) * (mood == .focused ? 0.7 : (hover ? 3.4 : 2.2)) + sin(age * 14) * reaction * 3) * energy)
        movement.translateX(by: -67, yBy: -75); movement.concat()
        let step = sin(time * 3.2) * 1.6 * energy
        round(rect(36, 24 + step, 25, 14), 7, pink)
        round(rect(75, 24 - step, 25, 14), 7, pink)
        let wave = reaction * (8 + sin(age * 17) * 8) * energy
        ellipse(rect(7, 47 + (mood == .speaking && !reduced ? abs(sin(time * 6)) * 5 : 0), 33, 42), pink)
        ellipse(rect(95, 47 + wave, 33, 42), pink)
        let blob = NSBezierPath(roundedRect: rect(17, 29, 100, 89), xRadius: 40, yRadius: 40)
        for shape in [rect(27, 83, 39, 42), rect(50, 90, 39, 40), rect(77, 83, 32, 39)] {
            blob.appendOval(in: shape)
        }
        NSGradient(starting: light, ending: pink)!.draw(in: blob, angle: -90)
        ellipse(rect(35, 57, 15, 8), NSColor(calibratedRed: 0.82, green: 0.17, blue: 0.44, alpha: 0.4))
        ellipse(rect(86, 57, 15, 8), NSColor(calibratedRed: 0.82, green: 0.17, blue: 0.44, alpha: 0.4))
        let blink = !reduced && time.truncatingRemainder(dividingBy: 4.7) > 4.53
        var gazeX: CGFloat = 0, gazeY: CGFloat = 0
        if let window = window, !reduced {
            let cursor = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            gazeX = max(-2.5, min(2.5, (cursor.x - bounds.midX) / 35))
            gazeY = max(-2, min(2, (cursor.y - bounds.midY) / 40))
        }
        for x: CGFloat in [46, 88] {
            ellipse(rect(x - 17, 71, 34, 40), NSColor.white.withAlphaComponent(0.11))
            if blink || (!reduced && x == 88 && reaction > 0.8 && age < 0.8) { round(rect(x - 7, 86, 14, 3), 1.5, ink) }
            else {
                ellipse(rect(x - 7 + gazeX, 79 + gazeY, 14, 24), ink)
                ellipse(rect(x - 4 + gazeX, 94 + gazeY, 5, 7), .white)
                ellipse(rect(x + 2 + gazeX, 83 + gazeY, 2.5, 3), NSColor.white.withAlphaComponent(0.8))
            }
            let rim = NSBezierPath(ovalIn: rect(x - 17, 71, 34, 40))
            rim.lineWidth = 3.8; ink.setStroke(); rim.stroke()
            let brow = NSBezierPath(); brow.move(to: NSPoint(x: x - 10 + ox, y: 116 + oy))
            brow.curve(to: NSPoint(x: x + 8 + ox, y: 117 + oy), controlPoint1: NSPoint(x: x - 4 + ox, y: 120 + oy), controlPoint2: NSPoint(x: x + 4 + ox, y: 120 + oy))
            brow.lineWidth = 2; brow.lineCapStyle = .round; pink.blended(withFraction: 0.4, of: ink)!.setStroke(); brow.stroke()
        }
        let bridge = NSBezierPath(); bridge.move(to: NSPoint(x: 63 + ox, y: 94 + oy))
        bridge.curve(to: NSPoint(x: 71 + ox, y: 94 + oy), controlPoint1: NSPoint(x: 65 + ox, y: 97 + oy), controlPoint2: NSPoint(x: 69 + ox, y: 97 + oy))
        bridge.lineWidth = 3.5; ink.setStroke(); bridge.stroke()
        if mood == .speaking { ellipse(rect(63, 54, 8, 4 + abs(sin(time * 13)) * 6), ink) }
        else {
            let smile = NSBezierPath(); smile.move(to: NSPoint(x: 60 + ox, y: 62 + oy))
            smile.curve(to: NSPoint(x: 74 + ox, y: 62 + oy), controlPoint1: NSPoint(x: 63 + ox, y: 55 + oy), controlPoint2: NSPoint(x: 71 + ox, y: 55 + oy))
            smile.lineWidth = 2.2; smile.lineCapStyle = .round; ink.setStroke(); smile.stroke()
        }
        if mood == .working {
            for i in 0..<3 { ellipse(rect(55 + CGFloat(i * 10), 136 + (reduced ? 0 : sin(time * 4 - Double(i)) * 2), 4, 4), pink.withAlphaComponent(0.3 + abs(sin(time * 3 - Double(i))) * 0.7)) }
        }
        if !reduced && reaction > 0.2 {
            for (x, y) in [(CGFloat(22), CGFloat(126)), (CGFloat(115), CGFloat(134))] {
                let sparkle = NSBezierPath(); sparkle.move(to: NSPoint(x: x + ox - 3, y: y + oy)); sparkle.line(to: NSPoint(x: x + ox + 3, y: y + oy))
                sparkle.move(to: NSPoint(x: x + ox, y: y + oy - 3)); sparkle.line(to: NSPoint(x: x + ox, y: y + oy + 3))
                sparkle.lineWidth = 1.6; pink.withAlphaComponent(reaction).setStroke(); sparkle.stroke()
            }
        }
        if mood == .focused { ellipse(rect(111, 108, 8, 8), NSColor(calibratedRed: 0.5, green: 0.35, blue: 0.63, alpha: 1)) }
        if mood == .error { ellipse(rect(111, 108, 8, 8), .systemOrange) }
    }
}
