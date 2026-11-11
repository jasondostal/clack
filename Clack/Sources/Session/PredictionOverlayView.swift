import CoreText
import SwiftTerm
import UIKit

// Draws predicted echo over SwiftTerm's iOS TerminalView, aligned to its glyphs.
//
// SwiftTerm facts relied on (iOS, Core Graphics renderer, which is the default; read
// from its iOSTerminalView/AppleTerminalView/TerminalRenderOwner sources):
// - The view is a UIScrollView whose content holds every buffer line: line i (live
//   screen and scrollback alike) occupies y = i * cellHeight in content coordinates,
//   and its caret view is a subview placed the same way. The live screen is the last
//   `rows` lines, so its top is at contentSize.height - rows * cellHeight.
// - cellWidth = width of "W" in the normal font, rounded to the pixel grid;
//   cellHeight = ceil((ascent + descent + leading) * lineSpacing), on the pixel grid.
//   Column c starts at x = c * cellWidth. The baseline sits
//   ceil(descent + leading) + floor((cellHeight - ceil(ascent + descent + leading)) / 2)
//   above the bottom of the cell, and glyph origins are snapped to device pixels.
// - Bold text uses the base font's bold variant (from its descriptor), italic likewise.
//   Colours: inverse swaps fg/bg; bold ANSI 0-7 uses the bright 8-15; dim blends the
//   foreground 50% toward the background. Single underline: 1.2 pt below the baseline,
//   round(scale * 0.63) / scale thick (at least 0.5), antialiasing off.
// - Drawing happens on display-link frame ticks, not when bytes are fed: a tick takes
//   a snapshot of the terminal (everything fed so far), positions the caret, calls the
//   delegate's `rangeChanged` (with `notifyUpdateChanges`), updates the content size
//   and asks for display; UIKit draws it in that run-loop pass's Core Animation commit.
//   A frame frozen by synchronized output (mode 2026) does not call `rangeChanged`.
//
// So the coordinator counts a frame as drawn in `rangeChanged`, and lays out and paints
// this view just before Core Animation's commit of the same run-loop pass (a run-loop
// observer), when the caret and content size of that frame are in place: our layer
// changes and SwiftTerm's redraw reach the screen in the same frame.

/// SwiftTerm's cell grid, recomputed from the same inputs.
struct TerminalCellMetrics: Equatable {
    var cellWidth: CGFloat
    var cellHeight: CGFloat
    /// From the bottom of a cell up to the glyph baseline.
    var baselineOffset: CGFloat

    static func measure(font: UIFont, lineSpacing: CGFloat = 1, scale: CGFloat) -> TerminalCellMetrics {
        let ctFont = font as CTFont
        let ascent = CTFontGetAscent(ctFont), descent = CTFontGetDescent(ctFont), leading = CTFontGetLeading(ctFont)
        let rawHeight = ceil((ascent + descent + leading) * lineSpacing)
        let rawWidth = "W".size(withAttributes: [.font: font]).width
        let width = max(1, (rawWidth * scale).rounded() / scale)
        let height = max(min(ceil(rawHeight * scale) / scale, 8192), 1)
        let natural = ceil(ascent + descent + leading)
        let baseline = ceil(descent + leading) + floor(max(0, height - natural) / 2)
        return TerminalCellMetrics(cellWidth: width, cellHeight: height, baselineOffset: baseline)
    }

    /// A cell `width` columns wide, relative to the top-left of live row 0.
    func cellRect(row: Int, col: Int, width: Int = 1) -> CGRect {
        CGRect(x: CGFloat(col) * cellWidth, y: CGFloat(row) * cellHeight,
               width: CGFloat(max(1, width)) * cellWidth, height: cellHeight)
    }

    /// The glyph baseline of `row`, relative to the top of live row 0.
    func baselineY(row: Int) -> CGFloat { CGFloat(row + 1) * cellHeight - baselineOffset }

    func screenSize(cols: Int, rows: Int) -> CGSize {
        CGSize(width: CGFloat(cols) * cellWidth, height: CGFloat(rows) * cellHeight)
    }

    /// The grid SwiftTerm fits in `size`.
    func grid(fitting size: CGSize) -> (cols: Int, rows: Int) {
        (Int(size.width / cellWidth), Int(size.height / cellHeight))
    }
}

/// Resolves cell attributes to fonts and colours the way SwiftTerm's renderer does.
struct TerminalCellStyle {
    struct Fonts {
        var normal: UIFont
        var bold: UIFont
        var italic: UIFont
        var boldItalic: UIFont

        /// As SwiftTerm derives them from one font.
        init(base: UIFont) {
            normal = base
            func variant(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont? {
                base.fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: 0) }
            }
            bold = variant(.traitBold) ?? base
            italic = variant(.traitItalic) ?? base
            boldItalic = variant([.traitItalic, .traitBold]) ?? (italic != base ? italic : (bold != base ? bold : base))
        }
    }

    var fonts: Fonts
    /// The 256-colour palette in force.
    var palette: [UIColor]
    var defaultForeground: UIColor
    var defaultBackground: UIColor
    var useBrightColors = true
    var collapseBrightColorsToBase = true

    struct Resolved {
        var font: UIFont
        var foreground: UIColor
        var background: UIColor
    }

    func resolve(_ attribute: Attribute) -> Resolved {
        var fg = attribute.fg, bg = attribute.bg
        let style = attribute.style
        if style.contains(.inverse) {
            swap(&fg, &bg)
            if fg == .defaultColor { fg = .defaultInvertedColor }
            if bg == .defaultColor { bg = .defaultInvertedColor }
        }
        var brightNeedsBold = false
        if case .ansi256(let code) = fg { brightNeedsBold = code > 7 && !useBrightColors && collapseBrightColorsToBase }
        let bold = style.contains(.bold)
        let italic = style.contains(.italic)
        let font = (bold || brightNeedsBold) ? (italic ? fonts.boldItalic : fonts.bold) : (italic ? fonts.italic : fonts.normal)
        var foreground = color(fg, isForeground: true, isBold: bold)
        let background = color(bg, isForeground: false, isBold: false)
        if style.contains(.dim) { foreground = Self.dimmed(foreground, towards: background) }
        return Resolved(font: font, foreground: foreground, background: background)
    }

    func color(_ color: Attribute.Color, isForeground: Bool, isBold: Bool) -> UIColor {
        switch color {
        case .defaultColor:
            return isForeground ? defaultForeground : defaultBackground
        case .defaultInvertedColor:
            return (isForeground ? defaultBackground : defaultForeground).withAlphaComponent(1)
        case .ansi256(let code):
            let index: Int
            if useBrightColors {
                index = code < 8 ? Int(code) + (isBold ? 8 : 0) : Int(code)
            } else {
                index = collapseBrightColorsToBase && code > 7 ? Int(code) - 8 : Int(code)
            }
            guard index >= 0, index < palette.count else { return isForeground ? defaultForeground : defaultBackground }
            return palette[index]
        case .trueColor(let r, let g, let b):
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        }
    }

    static func uiColor(_ color: SwiftTerm.Color) -> UIColor {
        UIColor(red: CGFloat(color.red) / 65535, green: CGFloat(color.green) / 65535,
                blue: CGFloat(color.blue) / 65535, alpha: 1)
    }

    static func dimmed(_ fg: UIColor, towards bg: UIColor) -> UIColor {
        var fr: CGFloat = 0, fgr: CGFloat = 0, fb: CGFloat = 0, fa: CGFloat = 1
        var br: CGFloat = 0, bgr: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 1
        fg.getRed(&fr, green: &fgr, blue: &fb, alpha: &fa)
        bg.getRed(&br, green: &bgr, blue: &bb, alpha: &ba)
        return UIColor(red: (fr + br) * 0.5, green: (fgr + bgr) * 0.5, blue: (fb + bb) * 0.5, alpha: fa)
    }
}

/// What the overlay paints, in live-screen coordinates (origin = top-left of row 0).
struct PredictionPaint {
    struct Cell {
        var rect: CGRect
        var baselineY: CGFloat
        var text: String
        var font: UIFont
        var foreground: UIColor
        var background: UIColor
        var underline: Bool
    }

    struct Cursor {
        var rect: CGRect
        var baselineY: CGFloat
        var color: UIColor
        /// Drawn inside a filled block, in `textColor`.
        var text: String
        var textColor: UIColor
        var font: UIFont
        /// Hollow when the terminal does not have the keyboard, as SwiftTerm draws it.
        var filled: Bool
    }

    var cells: [Cell] = []
    var cursor: Cursor?

    /// Builds the paint for `prediction` over `screen` (the live rows, row 0 first).
    /// A typed character takes the attributes of the cell to its left (the cell itself
    /// at column 0); a character shifted along the line by a mid-line insertion or
    /// deletion keeps those of the cell it came from (`styleFrom`), as the predicting
    /// transport asks. Every cell is painted over whatever the terminal shows there
    /// (its background first), so a predicted cell can replace a visible character,
    /// and " " paints the cell blank.
    static func make(_ prediction: EchoPrediction, screen: [[TerminalCellSnapshot]],
                     metrics: TerminalCellMetrics, style: TerminalCellStyle,
                     caretColor: UIColor, caretTextColor: UIColor, focused: Bool) -> PredictionPaint {
        func attribute(row: Int, col: Int) -> Attribute {
            guard row >= 0, row < screen.count else { return Attribute.empty }
            let line = screen[row]
            guard col >= 0, col < line.count else { return Attribute.empty }
            return line[col].attribute
        }
        func source(of cell: EchoPrediction.Cell) -> Attribute {
            if let from = cell.styleFrom { return attribute(row: from.row, col: from.col) }
            return attribute(row: cell.row, col: cell.col > 0 ? cell.col - 1 : cell.col)
        }
        var paint = PredictionPaint()
        var predictedText: [Int: [Int: String]] = [:]
        for cell in prediction.cells {
            let resolved = style.resolve(source(of: cell))
            paint.cells.append(Cell(rect: metrics.cellRect(row: cell.row, col: cell.col),
                                    baselineY: metrics.baselineY(row: cell.row),
                                    text: cell.text, font: resolved.font,
                                    foreground: resolved.foreground, background: resolved.background,
                                    underline: cell.flagged))
            predictedText[cell.row, default: [:]][cell.col] = cell.text
        }
        if let at = prediction.cursor {
            var text = predictedText[at.row]?[at.col] ?? " "
            var font = style.fonts.normal
            if predictedText[at.row]?[at.col] == nil, at.row < screen.count, at.col < screen[at.row].count {
                let real = screen[at.row][at.col]
                // Only a plain one-column character goes inside the block.
                if real.width == 1, !real.isBlank { text = real.text }
                font = style.resolve(real.attribute).font
            }
            paint.cursor = Cursor(rect: metrics.cellRect(row: at.row, col: at.col),
                                  baselineY: metrics.baselineY(row: at.row),
                                  color: caretColor, text: text, textColor: caretTextColor, font: font,
                                  filled: focused)
        }
        return paint
    }
}

/// The layer itself: plain Core Graphics, no hit testing.
final class PredictionOverlayView: UIView {
    var paint = PredictionPaint() {
        didSet { setNeedsDisplay() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
        isAccessibilityElement = false
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull()]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        for cell in paint.cells {
            context.setFillColor(cell.background.cgColor)
            context.fill(cell.rect)
            Self.drawGlyph(cell.text, font: cell.font, color: cell.foreground,
                           x: cell.rect.minX, baselineY: cell.baselineY, in: context)
            if cell.underline {
                let thickness = max((scale * 0.63).rounded() / scale, 0.5)
                let y = cell.baselineY + 1.2
                context.saveGState()
                context.setShouldAntialias(false)
                context.setStrokeColor(cell.foreground.cgColor)
                context.setLineWidth(thickness)
                context.move(to: CGPoint(x: cell.rect.minX, y: y))
                context.addLine(to: CGPoint(x: cell.rect.minX + ceil(cell.rect.width), y: y))
                context.strokePath()
                context.restoreGState()
            }
        }
        if let cursor = paint.cursor {
            if cursor.filled {
                context.setFillColor(cursor.color.cgColor)
                context.fill(cursor.rect)
                Self.drawGlyph(cursor.text, font: cursor.font, color: cursor.textColor,
                               x: cursor.rect.minX, baselineY: cursor.baselineY, in: context)
            } else {
                context.setStrokeColor(cursor.color.cgColor)
                context.setLineWidth(1)
                context.stroke(cursor.rect.insetBy(dx: 0.5, dy: 0.5))
            }
        }
    }

    /// One character at a cell's origin on the baseline, glyph origin snapped to device
    /// pixels, as SwiftTerm draws its cells. A character the font lacks goes through
    /// CoreText's font fallback.
    static func drawGlyph(_ text: String, font: UIFont, color: UIColor, x: CGFloat, baselineY: CGFloat,
                          in context: CGContext) {
        guard !text.isEmpty, text != " " else { return }
        let ctFont = font as CTFont
        context.saveGState()
        context.textMatrix = .identity
        // CoreText draws in a y-up space: flip about the baseline.
        context.translateBy(x: 0, y: baselineY)
        context.scaleBy(x: 1, y: -1)
        let device = context.convertToDeviceSpace(CGPoint(x: x, y: 0))
        let origin = context.convertToUserSpace(CGPoint(x: device.x.rounded(), y: device.y.rounded()))
        context.setFillColor(color.cgColor)
        let utf16 = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        if utf16.count == 1, CTFontGetGlyphsForCharacters(ctFont, utf16, &glyphs, 1), glyphs[0] != 0 {
            var position = origin
            CTFontDrawGlyphs(ctFont, glyphs, &position, 1, context)
        } else {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: color,
            ]))
            context.textPosition = origin
            CTLineDraw(line, context)
        }
        context.restoreGState()
    }
}
