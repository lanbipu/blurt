// In-place display mode for ⌥T screen text translation:
// structured OCR layout geometry (blocks, segments, table cells), translation alignment
// (1:1 blocks/lines/cells with graceful fallbacks when a model merges or splits lines),
// RGB background/foreground sampling with WCAG contrast floor, and pixel → point mapping.
// Pure BlurtCore logic with no AppKit window dependencies so every stage is unit-tested.
import CoreGraphics
import Foundation
import NaturalLanguage

/// How ⌥T presents a translation: the default copies (and pastes when a text field is focused),
/// `.inPlace` draws the translation directly over the selected area without touching the clipboard or history.
public enum ScreenTranslateDisplayMode: String, CaseIterable, Hashable {
    case copy
    case inPlace = "in_place"
}

/// Which engine ⌥T uses to translate screen text:
/// - `.model` (default): the model configured in Settings → Models (cloud via native HTTP/2 concurrent/streaming fast path, or local model).
/// - `.apple`: macOS 15+ Apple on-device neural machine translation (~100–250 ms offline; falls back cleanly to `.model` if pack unavailable).
public enum ScreenTranslateEngine: String, CaseIterable, Hashable {
    case model
    case apple
}

/// Interactive display state of an open in-place translation overlay.
public enum ScreenTextOverlayMode: String, CaseIterable, Hashable {
    /// Translated text rendered directly in place over the original selection.
    case translated
    /// Pure original screenshot crop for quick side-by-side mental comparison.
    case original
    /// Interleaved line/segment bilingual compare inside the exact original selection rect (original line above, translation below).
    case compare
}

/// One interleaved bilingual unit (original line/segment above, translated line/segment directly below)
/// rendered inside the unchanged selection frame when `mode == .compare`.
public struct ScreenTextBilingualPair: Equatable {
    public var kind: ScreenTextBlock.Kind
    public var original: String
    public var translation: String
    public var monospaced: Bool
    /// True when the line did not change (e.g. pure code/identifiers): compare view shows it once cleanly.
    public var unchanged: Bool
    public var lineHeight: CGFloat

    public init(kind: ScreenTextBlock.Kind, original: String, translation: String,
                monospaced: Bool = false, unchanged: Bool = false, lineHeight: CGFloat = 24) {
        self.kind = kind
        self.original = original
        self.translation = translation
        self.monospaced = monospaced
        self.unchanged = unchanged
        self.lineHeight = lineHeight
    }
}

/// One column inside a multi-column row (a table cell, or one side of a key-value row).
/// Coordinates are image pixels, top-left origin.
public struct ScreenTextCell: Equatable, Codable {
    public var text: String
    public var box: CGRect

    public init(text: String, box: CGRect) {
        self.text = text
        self.box = box
    }
}

/// One logical line inside a `ScreenTextBlock`:
/// - paragraph block: one wrapped paragraph (its `box` is the union of its visual rows)
/// - list block: one list item (including its wrapped continuation rows)
/// - table block: one table row (with per-column `cells`)
/// - preformatted block: one visual line of code / terminal text
public struct ScreenTextSegment: Equatable, Codable {
    public var text: String
    public var box: CGRect
    /// Typical line height of the visual rows in this segment (image pixels).
    public var lineHeight: CGFloat
    /// Extra x offset of the first row relative to `box.minX` (paragraph first-line indent, pixels).
    public var firstLineIndent: CGFloat
    /// Extra x offset of continuation rows relative to `box.minX` (wrapped list item indent, pixels).
    public var hangingIndent: CGFloat
    /// Leading spaces synthesized by `ScreenText.layout` for clipboard indentation (`box.minX` is already indented).
    public var syntheticIndentSpaces: Int
    public var monospaced: Bool
    /// Populated when this row had multiple tab-separated columns (`cols > 1`).
    public var cells: [ScreenTextCell]
    /// Number of visual OCR rows merged into this segment.
    public var rowCount: Int

    public init(text: String, box: CGRect, lineHeight: CGFloat, firstLineIndent: CGFloat = 0,
                hangingIndent: CGFloat = 0, syntheticIndentSpaces: Int = 0, monospaced: Bool = false,
                cells: [ScreenTextCell] = [], rowCount: Int = 1) {
        self.text = text
        self.box = box
        self.lineHeight = lineHeight
        self.firstLineIndent = firstLineIndent
        self.hangingIndent = hangingIndent
        self.syntheticIndentSpaces = syntheticIndentSpaces
        self.monospaced = monospaced
        self.cells = cells
        self.rowCount = max(1, rowCount)
    }
}

/// One geometric block produced by `ScreenText.layoutDocument`, separated by `\n\n` in `ScreenTextDocument.text`.
public struct ScreenTextBlock: Equatable, Codable {
    public enum Kind: String, Equatable, Codable {
        case paragraph
        case list
        case table
        case preformatted
    }

    public var kind: Kind
    public var box: CGRect
    public var segments: [ScreenTextSegment]

    public init(kind: Kind, box: CGRect, segments: [ScreenTextSegment]) {
        self.kind = kind
        self.box = box
        self.segments = segments
    }

    public var text: String { segments.map(\.text).joined(separator: "\n") }
}

/// Structured output of `ScreenText.layoutDocument`: its `.text` is guaranteed identical to `ScreenText.layout`.
public struct ScreenTextDocument: Equatable, Codable {
    public var imageSize: CGSize
    public var text: String
    public var blocks: [ScreenTextBlock]

    public init(imageSize: CGSize, text: String, blocks: [ScreenTextBlock]) {
        self.imageSize = imageSize
        self.text = text
        self.blocks = blocks
    }

    public var unionBox: CGRect {
        guard let first = blocks.first?.box else { return .zero }
        return blocks.dropFirst().reduce(first) { $0.union($1.box) }
    }
}

/// Normalized sRGB color (0…1 per channel), independent of AppKit.
public struct ScreenTextColor: Equatable {
    public var r: CGFloat
    public var g: CGFloat
    public var b: CGFloat

    public init(r: CGFloat, g: CGFloat, b: CGFloat) {
        self.r = min(1, max(0, r))
        self.g = min(1, max(0, g))
        self.b = min(1, max(0, b))
    }

    public init(r8: Int, g8: Int, b8: Int) {
        self.init(r: CGFloat(r8) / 255, g: CGFloat(g8) / 255, b: CGFloat(b8) / 255)
    }

    public static let darkInk = ScreenTextColor(r8: 20, g8: 20, b8: 22)
    public static let lightInk = ScreenTextColor(r8: 244, g8: 244, b8: 247)
    public static let white = ScreenTextColor(r: 1, g: 1, b: 1)

    /// WCAG 2.1 relative luminance.
    public var luminance: CGFloat {
        func linear(_ c: CGFloat) -> CGFloat {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// WCAG 2.1 contrast ratio (1…21).
    public func contrast(with other: ScreenTextColor) -> CGFloat {
        let l1 = luminance, l2 = other.luminance
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    /// Euclidean distance in 0…255 RGB space.
    public func distance255(to other: ScreenTextColor) -> CGFloat {
        let dr = (r - other.r) * 255, dg = (g - other.g) * 255, db = (b - other.b) * 255
        return sqrt(dr * dr + dg * dg + db * db)
    }

    /// Linear blend toward `other` (`t = 0` → self, `t = 1` → other).
    public func blended(toward other: ScreenTextColor, t: CGFloat) -> ScreenTextColor {
        let k = min(1, max(0, t))
        return ScreenTextColor(r: r + (other.r - r) * k, g: g + (other.g - g) * k, b: b + (other.b - b) * k)
    }

    /// HSV saturation (0…1), used to distinguish colored UI buttons/badges from neutral surfaces.
    public var saturation: CGFloat {
        let hi = max(r, max(g, b)), lo = min(r, min(g, b))
        return hi > 0.001 ? (hi - lo) / hi : 0
    }
}

/// Sampled background and ink colors for one patch, with WCAG contrast already enforced.
public struct SampledColors: Equatable {
    public var background: ScreenTextColor
    public var foreground: ScreenTextColor
    /// True when the area around the box has high variance (a photo, gradient or patterned card).
    public var isComplexBackground: Bool
    public var contrastRatio: CGFloat

    public init(background: ScreenTextColor, foreground: ScreenTextColor, isComplexBackground: Bool) {
        self.background = background
        self.foreground = foreground
        self.isComplexBackground = isComplexBackground
        self.contrastRatio = background.contrast(with: foreground)
    }
}

/// One decoded 8-bit sRGB RGBA image buffer for fast repeated color sampling across patches.
public struct ScreenTextPixelBuffer {
    public let width: Int
    public let height: Int
    private let rgba: [UInt8]

    public init?(_ image: CGImage) {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        var buf = [UInt8](repeating: 255, count: w * h * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: colorSpace, bitmapInfo: bitmapInfo)
            else { return false }
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.width = w
        self.height = h
        self.rgba = buf
    }

    @inline(__always)
    private func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let idx = (y * width + x) * 4
        return (Int(rgba[idx]), Int(rgba[idx + 1]), Int(rgba[idx + 2]))
    }

    /// Samples background and foreground ink colors around and inside `box` (pixels, top-left origin).
    public func sampleColors(for box: CGRect, minContrast: CGFloat = 4.5) -> SampledColors {
        let x0 = max(0, min(width - 1, Int(floor(box.minX))))
        let y0 = max(0, min(height - 1, Int(floor(box.minY))))
        let x1 = max(x0, min(width - 1, Int(ceil(box.maxX))))
        let y1 = max(y0, min(height - 1, Int(ceil(box.maxY))))
        let bw = max(1, x1 - x0 + 1)
        let bh = max(1, y1 - y0 + 1)

        // 1. Collect border ring pixels (2–3 px outside box) plus a coarse interior sample.
        //    Text glyphs occupy only ~15–35% of a text box, so the dominant color bin across
        //    ring + interior reliably recovers the true background even on tightly packed lines or zebra rows.
        var ring: [(Int, Int, Int)] = []
        let ringStepX = max(1, bw / 48)
        let ringStepY = max(1, bh / 24)
        for d in [1, 2, 3] {
            let topY = y0 - d
            if topY >= 0 {
                var x = x0
                while x <= x1 { ring.append(rgb(x, topY)); x += ringStepX }
            }
            let botY = y1 + d
            if botY < height {
                var x = x0
                while x <= x1 { ring.append(rgb(x, botY)); x += ringStepX }
            }
            let leftX = x0 - d
            if leftX >= 0 {
                var y = y0
                while y <= y1 { ring.append(rgb(leftX, y)); y += ringStepY }
            }
            let rightX = x1 + d
            if rightX < width {
                var y = y0
                while y <= y1 { ring.append(rgb(rightX, y)); y += ringStepY }
            }
        }

        // Interior samples (used for both background confirmation and ink extraction)
        let area = bw * bh
        let step = max(1, Int(sqrt(Double(area) / 2500.0)))
        var interior: [(Int, Int, Int)] = []
        interior.reserveCapacity(min(area, 3000))
        var y = y0
        while y <= y1 {
            var x = x0
            while x <= x1 {
                interior.append(rgb(x, y))
                x += step
            }
            y += step
        }

        // Background color: inside a text box, background typically occupies 65–85% of pixels and never crosses
        // outside a button pill, badge, or bordered table cell. Use interior mode when it forms a clear majority;
        // otherwise combine border ring + uniformly strided interior (tiny or ultra-dense glyph boxes).
        let interiorMode = Self.modeCluster(interior)
        let bg: ScreenTextColor
        if let im = interiorMode, interior.count >= 64, im.share >= 0.45 {
            bg = im.color
        } else if ring.isEmpty {
            bg = interiorMode?.color ?? .white
        } else {
            let strideStep = max(1, interior.count / max(1, ring.count))
            var strided: [(Int, Int, Int)] = []
            strided.reserveCapacity(ring.count)
            var idx = 0
            while idx < interior.count { strided.append(interior[idx]); idx += strideStep }
            bg = Self.modeColor(ring + strided) ?? .white
        }

        // Background complexity: RMS distance of border ring pixels from `bg` (ignoring the furthest 15% which could be
        // adjacent lines). A solid colored button/pill on a contrasting page has high ring RMS at the button edge,
        // yet its interior is dominated (>= 62%) by one uniform background cluster — not a complex photo/gradient.
        let varianceSource = ring.count >= 12 ? ring : interior
        let interiorBgShare: Double = {
            guard !interior.isEmpty else { return 1.0 }
            let br = Int((bg.r * 255).rounded()), bgG = Int((bg.g * 255).rounded()), bb = Int((bg.b * 255).rounded())
            var near = 0
            for (r, g, b) in interior {
                let dr = r - br, dg = g - bgG, db = b - bb
                if dr * dr + dg * dg + db * db <= 24 * 24 { near += 1 }
            }
            return Double(near) / Double(interior.count)
        }()
        let isComplex: Bool = {
            guard !varianceSource.isEmpty else { return false }
            let bgR = bg.r * 255, bgG = bg.g * 255, bgB = bg.b * 255
            let sqDists = varianceSource.map { p -> CGFloat in
                let dr = CGFloat(p.0) - bgR
                let dg = CGFloat(p.1) - bgG
                let db = CGFloat(p.2) - bgB
                return dr * dr + dg * dg + db * db
            }.sorted()
            let keep = max(1, Int(Double(sqDists.count) * 0.85))
            let meanSq = sqDists.prefix(keep).reduce(CGFloat(0), +) / CGFloat(keep)
            let ringRMS = sqrt(meanSq)
            return ringRMS > 22 && interiorBgShare < 0.62
        }()

        // 2. Foreground ink: interior pixels far enough from background; keep the strongest 35%
        //    (core glyph strokes, excluding grey anti-aliased fringe) and take their mode color.
        let bgR = bg.r * 255, bgG = bg.g * 255, bgB = bg.b * 255
        let minInkDistSq: CGFloat = 38 * 38
        var inkCandidates: [(p: (Int, Int, Int), distSq: CGFloat)] = []
        inkCandidates.reserveCapacity(interior.count / 3)
        for p in interior {
            let dr = CGFloat(p.0) - bgR, dg = CGFloat(p.1) - bgG, db = CGFloat(p.2) - bgB
            let sq = dr * dr + dg * dg + db * db
            if sq >= minInkDistSq { inkCandidates.append((p, sq)) }
        }

        let rawInk: ScreenTextColor? = {
            guard !inkCandidates.isEmpty else { return nil }
            inkCandidates.sort { $0.distSq > $1.distSq }
            let strongCount = max(1, Int(ceil(Double(inkCandidates.count) * 0.35)))
            let strong = inkCandidates.prefix(strongCount).map(\.p)
            return Self.modeColor(strong)
        }()

        // Saturated colored UI buttons/badges (e.g. Apple #007AFF blue with crisp white text, contrast ~3.96:1):
        // preserve white-on-color polarity instead of inverting white button labels into black.
        let fg: ScreenTextColor
        if let ink = rawInk, ink.luminance >= 0.80, bg.saturation >= 0.40,
           bg.contrast(with: .white) >= 3.2, bg.contrast(with: .white) < minContrast {
            fg = .white
        } else {
            fg = Self.ensureContrast(ink: rawInk, against: bg, minContrast: minContrast)
        }
        return SampledColors(background: bg, foreground: fg, isComplexBackground: isComplex)
    }

    /// Finds the first vertical divider line (e.g. a table column border) strictly between `xStart` and `xEnd`.
    public func firstVerticalDivider(from xStart: CGFloat, to xEnd: CGFloat, yMin: CGFloat, yMax: CGFloat,
                                     background bg: ScreenTextColor) -> CGFloat? {
        let sx = max(0, Int(ceil(xStart)))
        let ex = min(width - 1, Int(floor(xEnd)))
        guard sx <= ex else { return nil }
        let sy = max(0, Int(floor(yMin)) - 4)
        let ey = min(height - 1, Int(ceil(yMax)) + 4)
        let span = ey - sy + 1
        guard span >= 8 else { return nil }
        let stepY = max(1, span / 24)
        let bgR = bg.r * 255, bgG = bg.g * 255, bgB = bg.b * 255
        for x in sx...ex {
            var hits = 0, total = 0
            var y = sy
            while y <= ey {
                let (r, g, b) = rgb(x, y)
                let dr = CGFloat(r) - bgR, dg = CGFloat(g) - bgG, db = CGFloat(b) - bgB
                if dr * dr + dg * dg + db * db >= 18 * 18 { hits += 1 }
                total += 1
                y += stepY
            }
            if total > 0 && Double(hits) / Double(total) >= 0.70 { return CGFloat(x) }
        }
        return nil
    }

    /// Finds the first horizontal divider line (e.g. a table row border) strictly between `yStart` and `yEnd`.
    public func firstHorizontalDivider(from yStart: CGFloat, to yEnd: CGFloat, xMin: CGFloat, xMax: CGFloat,
                                       background bg: ScreenTextColor) -> CGFloat? {
        let sy = max(0, Int(ceil(yStart)))
        let ey = min(height - 1, Int(floor(yEnd)))
        guard sy <= ey else { return nil }
        let sx = max(0, Int(floor(xMin)))
        let ex = min(width - 1, Int(ceil(xMax)))
        let span = ex - sx + 1
        guard span >= 16 else { return nil }
        let stepX = max(1, span / 32)
        let bgR = bg.r * 255, bgG = bg.g * 255, bgB = bg.b * 255
        for y in sy...ey {
            var hits = 0, total = 0
            var x = sx
            while x <= ex {
                let (r, g, b) = rgb(x, y)
                let dr = CGFloat(r) - bgR, dg = CGFloat(g) - bgG, db = CGFloat(b) - bgB
                if dr * dr + dg * dg + db * db >= 18 * 18 { hits += 1 }
                total += 1
                x += stepX
            }
            if total > 0 && Double(hits) / Double(total) >= 0.70 { return CGFloat(y) }
        }
        return nil
    }

    /// Quantizes RGB samples into 8-wide bins, finds the dominant cluster, and returns its average color and sample share.
    private static func modeCluster(_ samples: [(Int, Int, Int)]) -> (color: ScreenTextColor, share: Double)? {
        guard !samples.isEmpty else { return nil }
        var counts: [Int: Int] = [:]
        var bestBin = 0, bestCount = 0
        for (r, g, b) in samples {
            let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
            let c = (counts[key] ?? 0) + 1
            counts[key] = c
            if c > bestCount { bestCount = c; bestBin = key }
        }
        let cr = ((bestBin >> 10) & 31) * 8 + 4
        let cg = ((bestBin >> 5) & 31) * 8 + 4
        let cb = (bestBin & 31) * 8 + 4
        var sr = 0, sg = 0, sb = 0, n = 0
        for (r, g, b) in samples {
            let dr = r - cr, dg = g - cg, db = b - cb
            if dr * dr + dg * dg + db * db <= 24 * 24 {
                sr += r; sg += g; sb += b; n += 1
            }
        }
        let color = n > 0 ? ScreenTextColor(r8: sr / n, g8: sg / n, b8: sb / n) : ScreenTextColor(r8: cr, g8: cg, b8: cb)
        return (color, Double(n) / Double(samples.count))
    }

    /// Quantizes RGB samples into 8-wide bins, finds the dominant cluster, and averages pixels near that bin.
    private static func modeColor(_ samples: [(Int, Int, Int)]) -> ScreenTextColor? {
        modeCluster(samples)?.color
    }

    /// Guarantees `contrast(fg, bg) >= minContrast` by nudging `ink` toward dark/light ink while preserving hue & polarity when possible.
    public static func ensureContrast(ink: ScreenTextColor?, against bg: ScreenTextColor, minContrast: CGFloat = 4.5) -> ScreenTextColor {
        let pureBlack = ScreenTextColor(r: 0, g: 0, b: 0)
        let darkContrast = bg.contrast(with: .darkInk)
        let lightContrast = bg.contrast(with: .lightInk)
        let bestNeutral: ScreenTextColor = {
            if max(darkContrast, lightContrast) >= minContrast {
                return darkContrast >= lightContrast ? .darkInk : .lightInk
            }
            // Mid-gray backgrounds where neither darkInk nor lightInk reaches minContrast: pure black / white
            // mathematically achieves >= sqrt(21) (~4.58:1) against every sRGB surface.
            return bg.contrast(with: pureBlack) >= bg.contrast(with: .white) ? pureBlack : .white
        }()
        guard let ink = ink else { return bestNeutral }
        if bg.contrast(with: ink) >= minContrast { return ink }
        // Prefer preserving the original ink's polarity (light-on-dark vs dark-on-light) when that extreme meets minContrast.
        let target: ScreenTextColor
        if ink.luminance > bg.luminance {
            if bg.contrast(with: .lightInk) >= minContrast { target = .lightInk }
            else if bg.contrast(with: .white) >= minContrast { target = .white }
            else { target = bestNeutral }
        } else {
            if bg.contrast(with: .darkInk) >= minContrast { target = .darkInk }
            else if bg.contrast(with: pureBlack) >= minContrast { target = pureBlack }
            else { target = bestNeutral }
        }
        // Binary search the smallest blend factor toward `target` that reaches `minContrast`.
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<10 {
            let mid = (lo + hi) / 2
            if bg.contrast(with: ink.blended(toward: target, t: mid)) >= minContrast { hi = mid } else { lo = mid }
        }
        return ink.blended(toward: target, t: hi)
    }
}

/// Intermediate pure alignment output before image color sampling (directly unit-testable without a CGImage).
public struct ScreenTextAlignedItem: Equatable {
    public var kind: ScreenTextBlock.Kind
    public var sourceText: String
    public var translatedText: String
    public var box: CGRect
    public var blockBox: CGRect
    public var lineHeight: CGFloat
    public var firstLineIndent: CGFloat
    public var hangingIndent: CGFloat
    public var monospaced: Bool
    public var unchanged: Bool
    public var isTableCell: Bool
    /// When `isTableCell` is true, identifies the owning row and column for neighbor-clamped expansion.
    public var rowGroupID: Int
    public var columnIndex: Int
    public var isSingleLineHint: Bool

    public init(kind: ScreenTextBlock.Kind, sourceText: String, translatedText: String, box: CGRect,
                blockBox: CGRect, lineHeight: CGFloat, firstLineIndent: CGFloat = 0, hangingIndent: CGFloat = 0,
                monospaced: Bool = false, unchanged: Bool = false, isTableCell: Bool = false,
                rowGroupID: Int = -1, columnIndex: Int = 0, isSingleLineHint: Bool = false) {
        self.kind = kind
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.box = box
        self.blockBox = blockBox
        self.lineHeight = lineHeight
        self.firstLineIndent = firstLineIndent
        self.hangingIndent = hangingIndent
        self.monospaced = monospaced
        self.unchanged = unchanged
        self.isTableCell = isTableCell
        self.rowGroupID = rowGroupID
        self.columnIndex = columnIndex
        self.isSingleLineHint = isSingleLineHint
    }
}

/// Final render-ready patch for `ScreenTextOverlay`, in image pixel coordinates (top-left origin).
public struct ScreenTextPatch: Equatable {
    public var kind: ScreenTextBlock.Kind
    public var sourceText: String
    public var translatedText: String
    /// Original OCR bounding box (image pixels, top-left origin).
    public var box: CGRect
    /// Maximum safe box this patch may expand into without colliding with neighboring columns/segments or image edges.
    public var availableBox: CGRect
    public var lineHeight: CGFloat
    public var firstLineIndent: CGFloat
    public var hangingIndent: CGFloat
    public var monospaced: Bool
    /// True when translated text equals source text: renderer skips painting to preserve crisp original pixels.
    public var unchanged: Bool
    public var isTableCell: Bool
    public var isSingleLineHint: Bool
    public var colors: SampledColors

    public init(kind: ScreenTextBlock.Kind, sourceText: String, translatedText: String, box: CGRect,
                availableBox: CGRect, lineHeight: CGFloat, firstLineIndent: CGFloat = 0,
                hangingIndent: CGFloat = 0, monospaced: Bool = false, unchanged: Bool = false,
                isTableCell: Bool = false, isSingleLineHint: Bool = false, colors: SampledColors) {
        self.kind = kind
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.box = box
        self.availableBox = availableBox
        self.lineHeight = lineHeight
        self.firstLineIndent = firstLineIndent
        self.hangingIndent = hangingIndent
        self.monospaced = monospaced
        self.unchanged = unchanged
        self.isTableCell = isTableCell
        self.isSingleLineHint = isSingleLineHint
        self.colors = colors
    }
}

public enum ScreenTextInPlace {
    /// Aligns `translated` back onto the structured `document` blocks, segments and table cells.
    /// Alignment ladder (never drops text, never crashes):
    /// 1. Exact block count (`\n\n`) → per-block exact line count (`\n`) → per-cell (`\t`, or multi-space if exact).
    /// 2. If block counts differ (e.g. model dropped or added blank lines), exact flat non-empty line count across all segments.
    /// 3. For a list block whose line count grew because the model wrapped an item, regroup continuation lines by list marker.
    /// 4. Per-block fallback (`block.box`), or document-wide `unionBox` fallback if nothing else matches.
    public static func align(document: ScreenTextDocument, translated: String) -> [ScreenTextAlignedItem] {
        let normalized = normalizeNewlines(translated).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !document.blocks.isEmpty, !normalized.isEmpty else { return [] }

        let dstBlocks = splitBlocks(normalized)
        var nextRowGroup = 0

        // Pass 1: exact block count match
        if dstBlocks.count == document.blocks.count {
            var items: [ScreenTextAlignedItem] = []
            for (srcBlock, dstBlock) in zip(document.blocks, dstBlocks) {
                items += alignBlock(srcBlock, translatedBlock: dstBlock, nextRowGroup: &nextRowGroup)
            }
            return items
        }

        // Pass 2: block counts differ (model dropped/inserted blank lines), check flat non-empty line match
        let allSegments: [(block: ScreenTextBlock, segment: ScreenTextSegment)] = document.blocks.flatMap { b in
            b.segments.map { (b, $0) }
        }
        var flatLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if flatLines.count > allSegments.count && document.blocks.contains(where: { $0.kind == .list }) {
            let regrouped = regroupListLines(flatLines)
            if regrouped.count == allSegments.count { flatLines = regrouped }
        }
        if flatLines.count == allSegments.count {
            var items: [ScreenTextAlignedItem] = []
            for ((block, seg), dstLine) in zip(allSegments, flatLines) {
                items += alignSegment(seg, in: block, translatedLine: dstLine, nextRowGroup: &nextRowGroup)
            }
            return items
        }

        // Pass 3: single-block document → map whole translation to that block's box
        if document.blocks.count == 1, let only = document.blocks.first {
            return alignBlock(only, translatedBlock: normalized, nextRowGroup: &nextRowGroup)
        }

        // Pass 4: document-wide fallback onto unionBox so nothing is ever lost
        let fallbackLineH = medianLineHeight(of: document)
        let box = document.unionBox
        let same = isUnchanged(source: document.text, translated: normalized)
        return [ScreenTextAlignedItem(kind: .paragraph, sourceText: document.text, translatedText: normalized,
                                      box: box, blockBox: box, lineHeight: fallbackLineH,
                                      unchanged: same, isSingleLineHint: false)]
    }

    /// Builds render-ready patches from pre-aligned items (so callers computing both patches and bilingual pairs run `align` only once).
    public static func buildPatches(from items: [ScreenTextAlignedItem], image: CGImage) -> [ScreenTextPatch] {
        guard !items.isEmpty else { return [] }
        let buffer = ScreenTextPixelBuffer(image)
        let imageBounds = CGRect(origin: .zero, size: CGSize(width: CGFloat(image.width), height: CGFloat(image.height)))
        let availableBoxes = computeAvailableBoxes(for: items, imageBounds: imageBounds)
        return zip(items, availableBoxes).map { item, rawAvail in
            let colors = buffer?.sampleColors(for: item.box)
                ?? SampledColors(background: .white, foreground: .darkInk, isComplexBackground: false)
            var avail = rawAvail
            // For bordered table cells, stop strictly before any visible vertical/horizontal gridline so translated
            // text never paints over cell borders.
            if item.isTableCell, let buf = buffer {
                if avail.maxX > item.box.maxX + 4,
                   let vx = buf.firstVerticalDivider(from: item.box.maxX + 2, to: avail.maxX,
                                                     yMin: item.box.minY, yMax: item.box.maxY,
                                                     background: colors.background) {
                    let clampedMaxX = max(item.box.maxX, vx - 4)
                    avail.size.width = max(1, clampedMaxX - avail.minX)
                }
                if avail.maxY > item.box.maxY + 4,
                   let hy = buf.firstHorizontalDivider(from: item.box.maxY + 2, to: avail.maxY,
                                                       xMin: item.box.minX, xMax: min(avail.maxX, max(item.box.maxX, item.box.minX + 80)),
                                                       background: colors.background) {
                    let clampedMaxY = max(item.box.maxY, hy - 4)
                    avail.size.height = max(1, clampedMaxY - avail.minY)
                }
            }
            return ScreenTextPatch(kind: item.kind, sourceText: item.sourceText, translatedText: item.translatedText,
                                   box: item.box, availableBox: avail, lineHeight: item.lineHeight,
                                   firstLineIndent: item.firstLineIndent, hangingIndent: item.hangingIndent,
                                   monospaced: item.monospaced, unchanged: item.unchanged,
                                   isTableCell: item.isTableCell, isSingleLineHint: item.isSingleLineHint,
                                   colors: colors)
        }
    }

    /// Full pipeline: align translated text, compute non-overlapping expansion bounds, and sample RGB colors from `image`.
    public static func buildPatches(document: ScreenTextDocument, image: CGImage, translated: String) -> [ScreenTextPatch] {
        buildPatches(from: align(document: document, translated: translated), image: image)
    }

    /// Converts an image-pixel rect (top-left origin) into overlay view points (top-left origin).
    public static func pixelToPoint(_ rect: CGRect, imageSize: CGSize, overlaySize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, overlaySize.width > 0, overlaySize.height > 0 else { return .zero }
        let sx = overlaySize.width / imageSize.width
        let sy = overlaySize.height / imageSize.height
        return CGRect(x: rect.minX * sx, y: rect.minY * sy, width: rect.width * sx, height: rect.height * sy)
    }

    /// Computes non-overlapping safe expansion bounds (`availableBox`) for each aligned item in image pixel coordinates.
    public static func computeAvailableBoxes(for items: [ScreenTextAlignedItem], imageBounds: CGRect) -> [CGRect] {
        guard !items.isEmpty else { return [] }
        let gutterX: CGFloat = 6
        let gutterY: CGFloat = 2

        return items.indices.map { i in
            let item = items[i]
            let b = item.box
            let minX = max(imageBounds.minX, b.minX)
            let minY = max(imageBounds.minY, b.minY)

            // Horizontal right bound:
            // - stop before any item on the same horizontal band to the right (table cells, side-by-side columns)
            // - otherwise allow expanding into unused margin inside the selection (so short labels like "保存更改" → "Save Changes" stay on one line)
            var rightLimit = imageBounds.maxX - 4
            for (j, other) in items.enumerated() where j != i {
                let sameRow = item.isTableCell && other.isTableCell && other.rowGroupID == item.rowGroupID && other.columnIndex > item.columnIndex
                let overlapsY = other.box.minY < b.maxY - 1 && other.box.maxY > b.minY + 1
                if (sameRow || overlapsY) && other.box.minX >= b.maxX - 2 {
                    rightLimit = min(rightLimit, other.box.minX - gutterX)
                }
            }
            var maxX: CGFloat
            let wideBlock = item.blockBox.width >= imageBounds.width * 0.55
            if item.isTableCell || item.kind == .preformatted || (item.isSingleLineHint && !wideBlock) {
                maxX = max(b.maxX, rightLimit)
            } else {
                // Full-width paragraphs/lists (including 1-line sibling items inside a wide list) stay within the
                // original block column width so right margins line up cleanly.
                let preferred = !wideBlock ? rightLimit : min(rightLimit, max(item.blockBox.maxX, b.maxX))
                maxX = max(b.maxX, preferred)
            }
            maxX = min(imageBounds.maxX, max(minX + 1, maxX))

            // Vertical bottom bound: stop cleanly before the nearest item below that overlaps horizontally.
            var maxY = imageBounds.maxY
            for (j, other) in items.enumerated() where j != i {
                // Only consider items strictly below this item's top (allowing tiny baseline jitter)
                guard other.box.minY >= b.maxY - min(4, b.height * 0.25) else { continue }
                let overlapsX = other.box.minX < maxX - 1 && other.box.maxX > minX + 1
                guard overlapsX else { continue }
                maxY = min(maxY, max(b.maxY, other.box.minY - gutterY))
            }
            maxY = min(imageBounds.maxY, max(b.maxY, maxY))
            return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
        }
    }

    // MARK: - Block & segment alignment helpers

    private static func alignBlock(_ block: ScreenTextBlock, translatedBlock: String, nextRowGroup: inout Int) -> [ScreenTextAlignedItem] {
        var dstLines = translatedBlock.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        if dstLines.count != block.segments.count && block.kind == .list && dstLines.count > block.segments.count {
            dstLines = regroupListLines(dstLines)
        }

        if dstLines.count == block.segments.count {
            var items: [ScreenTextAlignedItem] = []
            for (seg, dstLine) in zip(block.segments, dstLines) {
                items += alignSegment(seg, in: block, translatedLine: dstLine, nextRowGroup: &nextRowGroup)
            }
            return items
        }

        // Single-segment block (e.g., a paragraph the model split into two lines, or a 1-row key-value pair where the
        // model replaced tabs with newlines): recover per-cell alignment when line count matches cells without tabs.
        if block.segments.count == 1, let seg = block.segments.first {
            if seg.cells.count > 1, dstLines.count == seg.cells.count, dstLines.allSatisfy({ !$0.contains("\t") }) {
                return alignSegment(seg, in: block, translatedLine: dstLines.joined(separator: "\t"), nextRowGroup: &nextRowGroup)
            }
            let display = stripSyntheticIndent(translatedBlock, spaces: seg.syntheticIndentSpaces)
            let same = isUnchanged(source: seg.text, translated: translatedBlock)
            return [ScreenTextAlignedItem(kind: block.kind, sourceText: seg.text, translatedText: display,
                                          box: seg.box, blockBox: block.box, lineHeight: seg.lineHeight,
                                          firstLineIndent: seg.firstLineIndent, hangingIndent: seg.hangingIndent,
                                          monospaced: seg.monospaced, unchanged: same,
                                          isTableCell: false, isSingleLineHint: false)]
        }

        // Multi-segment block with mismatched line count → gracefully fall back to the block's overall bounding box.
        let medianH = medianLineHeight(of: block.segments)
        let same = isUnchanged(source: block.text, translated: translatedBlock)
        return [ScreenTextAlignedItem(kind: block.kind, sourceText: block.text, translatedText: translatedBlock,
                                      box: block.box, blockBox: block.box, lineHeight: medianH,
                                      monospaced: block.kind == .preformatted, unchanged: same,
                                      isTableCell: false, isSingleLineHint: false)]
    }

    private static func alignSegment(_ seg: ScreenTextSegment, in block: ScreenTextBlock,
                                     translatedLine: String, nextRowGroup: inout Int) -> [ScreenTextAlignedItem] {
        if seg.cells.count > 1 {
            let rowID = nextRowGroup
            nextRowGroup += 1
            let dstCells = splitTableCells(translatedLine, expectedCount: seg.cells.count)
            if dstCells.count == seg.cells.count {
                return zip(seg.cells.indices, zip(seg.cells, dstCells)).map { colIdx, pair in
                    let (srcCell, dstCell) = pair
                    let trimmed = dstCell.trimmingCharacters(in: .whitespaces)
                    let same = trimmed.isEmpty || isUnchanged(source: srcCell.text, translated: trimmed)
                    return ScreenTextAlignedItem(kind: block.kind, sourceText: srcCell.text,
                                                 translatedText: trimmed.isEmpty ? srcCell.text : trimmed,
                                                 box: srcCell.box, blockBox: block.box, lineHeight: seg.lineHeight,
                                                 monospaced: seg.monospaced, unchanged: same,
                                                 isTableCell: true, rowGroupID: rowID, columnIndex: colIdx,
                                                 isSingleLineHint: true)
                }
            }
            // Column count mismatch → render whole row inside segment box rather than dropping cells.
            let rowText = translatedLine.replacingOccurrences(of: "\t", with: "   ").trimmingCharacters(in: .whitespaces)
            let same = isUnchanged(source: seg.text, translated: translatedLine)
            return [ScreenTextAlignedItem(kind: block.kind, sourceText: seg.text, translatedText: rowText,
                                          box: seg.box, blockBox: block.box, lineHeight: seg.lineHeight,
                                          monospaced: seg.monospaced, unchanged: same,
                                          isTableCell: false, isSingleLineHint: true)]
        }

        let display = stripSyntheticIndent(translatedLine, spaces: seg.syntheticIndentSpaces)
        let same = isUnchanged(source: seg.text, translated: translatedLine)
        let singleHint = block.kind == .preformatted || seg.rowCount == 1
        return [ScreenTextAlignedItem(kind: block.kind, sourceText: seg.text, translatedText: display,
                                      box: seg.box, blockBox: block.box, lineHeight: seg.lineHeight,
                                      firstLineIndent: seg.firstLineIndent, hangingIndent: seg.hangingIndent,
                                      monospaced: seg.monospaced, unchanged: same,
                                      isTableCell: false, isSingleLineHint: singleHint)]
    }

    private static func normalizeNewlines(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func splitBlocks(_ s: String) -> [String] {
        var blocks: [String] = []
        var current: [String] = []
        for raw in s.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty {
                    blocks.append(current.joined(separator: "\n"))
                    current.removeAll()
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { blocks.append(current.joined(separator: "\n")) }
        return blocks
    }

    private static let multiSpaceRegex = try? NSRegularExpression(pattern: #" {2,}"#)

    private static func splitTableCells(_ line: String, expectedCount: Int) -> [String] {
        let byTab = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        if byTab.count == expectedCount { return byTab }
        // Some models occasionally turn tabs into runs of 2+ spaces: trim outer padding first, and accept only
        // if splitting yields the exact column count.
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if byTab.count == 1, !trimmed.isEmpty, let regex = multiSpaceRegex {
            let ns = trimmed as NSString
            let matches = regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length))
            if matches.count == expectedCount - 1 {
                var parts: [String] = []
                var loc = 0
                for m in matches {
                    parts.append(ns.substring(with: NSRange(location: loc, length: m.range.location - loc)))
                    loc = m.range.location + m.range.length
                }
                parts.append(ns.substring(from: loc))
                return parts
            }
        }
        return byTab
    }

    /// Merges lines that do not start with a list marker onto a preceding list item (never gluing non-list lines together).
    private static func regroupListLines(_ lines: [String]) -> [String] {
        var out: [String] = []
        var lastIsListItem = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let startsItem = ScreenText.marker(trimmed) != nil
            if let last = out.last, lastIsListItem, !startsItem {
                let sep: String = {
                    guard let a = last.last, let b = trimmed.first else { return " " }
                    return (ScreenText.isCJK(a) && ScreenText.isCJK(b)) ? "" : " "
                }()
                out[out.count - 1] = last + sep + trimmed
            } else {
                out.append(line)
                lastIsListItem = startsItem
            }
        }
        return out
    }

    /// Strips up to `spaces` synthetic leading spaces (already represented geometrically by `segment.box.minX`).
    private static func stripSyntheticIndent(_ text: String, spaces: Int) -> String {
        guard spaces > 0 else { return text.trimmingCharacters(in: .whitespaces) }
        var s = text[...]
        var removed = 0
        while removed < spaces, let first = s.first, first == " " || first == "\t" {
            s = s.dropFirst()
            removed += 1
        }
        return String(s).trimmingCharacters(in: .whitespaces)
    }

    private static func isUnchanged(source: String, translated: String) -> Bool {
        let squash = { (s: String) in s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ") }
        let a = squash(source), b = squash(translated)
        return !a.isEmpty && a == b
    }

    private static func medianLineHeight(of segments: [ScreenTextSegment]) -> CGFloat {
        let hs = segments.map(\.lineHeight).filter { $0 > 0 }.sorted()
        return hs.isEmpty ? 24 : hs[hs.count / 2]
    }

    private static func medianLineHeight(of document: ScreenTextDocument) -> CGFloat {
        medianLineHeight(of: document.blocks.flatMap(\.segments))
    }

    // MARK: - Interleaved line/segment bilingual compare & floating toolbar geometry

    /// Builds interleaved `(original, translation)` pairs from aligned items (grouping table cells back into rows,
    /// and splitting line-matched multi-line fallbacks into per-line pairs) for in-frame bilingual comparison.
    public static func bilingualPairs(from items: [ScreenTextAlignedItem]) -> [ScreenTextBilingualPair] {
        var out: [ScreenTextBilingualPair] = []
        var i = 0
        while i < items.count {
            let item = items[i]
            if item.isTableCell && item.rowGroupID >= 0 {
                let gid = item.rowGroupID
                var group: [ScreenTextAlignedItem] = [item]
                i += 1
                while i < items.count, items[i].isTableCell, items[i].rowGroupID == gid {
                    group.append(items[i])
                    i += 1
                }
                let origRow = group.map { $0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }.joined(separator: "  |  ")
                let transRow = group.map { $0.translatedText.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }.joined(separator: "  |  ")
                if !origRow.isEmpty || !transRow.isEmpty {
                    let same = group.allSatisfy(\.unchanged) || isUnchanged(source: origRow, translated: transRow)
                    out.append(ScreenTextBilingualPair(
                        kind: item.kind,
                        original: origRow,
                        translation: transRow.isEmpty ? origRow : transRow,
                        monospaced: item.monospaced,
                        unchanged: same,
                        lineHeight: item.lineHeight
                    ))
                }
                continue
            }

            let orig = item.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            let trans = item.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !orig.isEmpty || !trans.isEmpty {
                let origLines = orig.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                let transLines = trans.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if origLines.count > 1 && origLines.count == transLines.count {
                    for (ol, tl) in zip(origLines, transLines) {
                        out.append(ScreenTextBilingualPair(
                            kind: item.kind,
                            original: ol.replacingOccurrences(of: "\t", with: "  |  "),
                            translation: tl.replacingOccurrences(of: "\t", with: "  |  "),
                            monospaced: item.monospaced,
                            unchanged: isUnchanged(source: ol, translated: tl),
                            lineHeight: item.lineHeight
                        ))
                    }
                } else if item.kind == .paragraph, !item.unchanged, !orig.isEmpty, !trans.isEmpty,
                          case let origSents = splitSentences(orig),
                          origSents.count > 1,
                          case let transSents = splitSentences(trans),
                          origSents.count == transSents.count {
                    // Multi-sentence paragraph: interleave sentence-by-sentence when sentence counts match 1:1
                    // so Compare never dumps a whole multi-sentence original above a whole translated block.
                    for (os, ts) in zip(origSents, transSents) {
                        out.append(ScreenTextBilingualPair(
                            kind: item.kind,
                            original: os.replacingOccurrences(of: "\t", with: "  |  "),
                            translation: ts.replacingOccurrences(of: "\t", with: "  |  "),
                            monospaced: item.monospaced,
                            unchanged: isUnchanged(source: os, translated: ts),
                            lineHeight: item.lineHeight
                        ))
                    }
                } else {
                    out.append(ScreenTextBilingualPair(
                        kind: item.kind,
                        original: orig.replacingOccurrences(of: "\t", with: "  |  "),
                        translation: (trans.isEmpty ? orig : trans).replacingOccurrences(of: "\t", with: "  |  "),
                        monospaced: item.monospaced,
                        unchanged: item.unchanged || isUnchanged(source: orig, translated: trans),
                        lineHeight: item.lineHeight
                    ))
                }
            }
            i += 1
        }
        return out
    }

    private static let sentenceAbbrevs: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "st.",
        "vs.", "etc.", "fig.", "no.", "vol.", "ch.", "p.", "pp.", "e.g.", "i.e.",
    ]

    /// Splits a paragraph into sentences using Apple's `NLTokenizer`, re-joining false splits after common English abbreviations.
    private static func splitSentences(_ text: String) -> [String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }
        var cleaned = lines[0]
        for next in lines.dropFirst() {
            let sep: String = {
                guard let a = cleaned.last, let b = next.first else { return " " }
                return (ScreenText.isCJK(a) && ScreenText.isCJK(b)) ? "" : " "
            }()
            cleaned += sep + next
        }
        let tok = NLTokenizer(unit: .sentence)
        tok.string = cleaned
        var raw: [String] = []
        tok.enumerateTokens(in: cleaned.startIndex..<cleaned.endIndex) { range, _ in
            let piece = cleaned[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { raw.append(piece) }
            return true
        }
        guard raw.count > 1 else { return raw }
        var merged: [String] = []
        for piece in raw {
            if let prev = merged.last {
                let lastWord = prev.split(whereSeparator: { $0.isWhitespace }).last.map { String($0).lowercased() } ?? ""
                if sentenceAbbrevs.contains(lastWord) {
                    merged[merged.count - 1] = prev + " " + piece
                    continue
                }
            }
            merged.append(piece)
        }
        return merged
    }

    /// Convenience: aligns `translated` onto `document` and returns interleaved bilingual pairs.
    public static func bilingualPairs(document: ScreenTextDocument, translated: String) -> [ScreenTextBilingualPair] {
        bilingualPairs(from: align(document: document, translated: translated))
    }

    /// Computes a visually softer secondary ink color for original lines in Compare mode while preserving a WCAG AA contrast floor.
    public static func mutedInk(foreground: ScreenTextColor, background: ScreenTextColor,
                                blend: CGFloat = 0.38, minContrast: CGFloat = 4.5) -> ScreenTextColor {
        let softened = foreground.blended(toward: background, t: blend)
        return ScreenTextPixelBuffer.ensureContrast(ink: softened, against: background, minContrast: minContrast)
    }

    /// Places the compact overlay toolbar cleanly outside `overlayFrame` using `StripDock`.
    public static func toolbarFrame(toolbarSize: CGSize, around overlayFrame: CGRect,
                                    screenVisibleFrame: CGRect, gap: CGFloat = 8, margin: CGFloat = 8) -> CGRect {
        // its own places, not the snap strip's (StripDock went over the selection's left edge in 1.5): the text is read from
        // the top left, so the bar stays under its right end, else over it, else inside along the bottom
        let w = toolbarSize.width, h = toolbarSize.height, s = screenVisibleFrame
        func clampX(_ x: CGFloat) -> CGFloat { min(max(x, s.minX + margin), s.maxX - margin - w) }
        let y = [overlayFrame.minY - gap - h, overlayFrame.maxY + gap].first { $0 >= s.minY + margin && $0 + h <= s.maxY - margin }
        let origin = y.map { CGPoint(x: clampX(overlayFrame.maxX - w), y: $0) }
            ?? CGPoint(x: clampX(overlayFrame.maxX - w - gap), y: max(s.minY + margin, overlayFrame.minY + gap))
        return CGRect(x: origin.x.rounded(), y: origin.y.rounded(), width: w.rounded(), height: h.rounded())
    }
}
