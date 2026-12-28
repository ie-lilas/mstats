import AppKit

final class SpeedView: NSView {
    static let width: CGFloat = 60
    private var rates = Traffic().rates
    private var up = Traffic.speed(0)
    private var down = Traffic.speed(0)

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // Only secondary clicks should temporarily attach a menu to the status item.
    static func contextMenu(for event: NSEvent) -> NSMenu? {
        guard event.type == .rightMouseUp ||
                (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "退出 mstats", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            .target = NSApp
        return menu
    }

    @discardableResult
    func update(_ speed: Traffic) -> Bool {
        let labels = speed.rates
        guard rates != labels else { return false }
        if rates.up != labels.up { up = labels.up.text }
        if rates.down != labels.down { down = labels.down.text }
        rates = labels
        needsDisplay = true
        return true
    }

    var descriptionForAccessibility: String { "上传 \(up)，下载 \(down)" }

    // Rates use only ASCII digits, separators and byte units. Cache the font's
    // glyphs once, then position two short rows without a text layout manager.
    private struct RateFont {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular) as CTFont
        let glyphs: [CGGlyph]
        let advances: [CGSize]

        init() {
            let characters = Array(UniChar(0)...127)
            var glyphs = [CGGlyph](repeating: 0, count: characters.count)
            var advances = [CGSize](repeating: .zero, count: characters.count)
            CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count)
            CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
            self.glyphs = glyphs
            self.advances = advances
        }

        func draw(_ text: String, right: CGFloat, center: CGFloat, in context: CGContext) {
            let count = text.utf8.count
            withUnsafeTemporaryAllocation(of: CGGlyph.self, capacity: count) { ids in
                withUnsafeTemporaryAllocation(of: CGPoint.self, capacity: count) { positions in
                    var width: CGFloat = 0
                    for (i, byte) in text.utf8.enumerated() {
                        ids[i] = glyphs[Int(byte)]
                        positions[i] = CGPoint(x: width, y: 0)
                        width += advances[Int(byte)].width
                    }
                    let scale = min(1, (right - 12) / width)
                    context.saveGState()
                    context.translateBy(x: right - width * scale, y: center - CTFontGetCapHeight(font) * scale / 2)
                    context.scaleBy(x: scale, y: scale)
                    context.setFillColor(NSColor.labelColor.cgColor)
                    CTFontDrawGlyphs(font, ids.baseAddress!, positions.baseAddress!, count, context)
                    context.restoreGState()
                }
            }
        }
    }

    private static let rateFont = RateFont()

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        func drawRow(_ text: String, color: NSColor, y: CGFloat) {
            context.setFillColor(color.cgColor)
            context.fillEllipse(in: CGRect(x: 3, y: y - 3, width: 6, height: 6))
            Self.rateFont.draw(text, right: bounds.maxX - 3, center: y, in: context)
        }
        drawRow(up, color: rates.up.digits == 0 ? .white : .systemRed, y: bounds.midY + 4.75)
        drawRow(down, color: rates.down.digits == 0 ? .white : .systemBlue, y: bounds.midY - 4.75)
    }
}
