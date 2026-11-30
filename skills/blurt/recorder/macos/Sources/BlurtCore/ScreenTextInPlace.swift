// In-place display mode for ⌥T screen text translation:
// structured OCR layout geometry (blocks, segments, table cells), translation alignment
// (1:1 blocks/lines/cells with graceful fallbacks when a model merges or splits lines),
// RGB background/foreground sampling with WCAG contrast floor, and pixel → point mapping.
// Pure BlurtCore logic with no AppKit window dependencies so every stage is unit-tested.
import CoreGraphics
import Foundation

/// How ⌥T presents a translation: the default copies (and pastes when a text field is focused),
/// `.inPlace` draws the translation directly over the selected area without touching the clipboard or history.
public enum ScreenTranslateDisplayMode: String, CaseIterable, Hashable {
    case copy
    case inPlace = "in_place"
}

/// Interactive display state of an open in-place translation overlay.
public enum ScreenTextOverlayMode: String, CaseIterable, Hashable {
    /// Translated text rendered directly in place over the original selection.
    case translated
    /// Pure original screenshot crop for quick side-by-side mental comparison.
    case original
    /// Stacked comparison card: original screenshot above, full readable translation below.
    case compare
}

/// Geometry of the stacked compare panel (original above, translation below) in AppKit screen coordinates (y up).
public struct ScreenTextCompareLayout: Equatable {
    public var panelFrame: CGRect
    public var headerHeight: CGFloat
    public var topContentHeight: CGFloat
    public var dividerHeight: CGFloat
    public var bottomContentHeight: CGFloat
    public var topScrolls: Bool
    public var bottomScrolls: Bool

    public init(panelFrame: CGRect, headerHeight: CGFloat, topContentHeight: CGFloat,
                dividerHeight: CGFloat, bottomContentHeight: CGFloat, topScrolls: Bool, bottomScrolls: Bool) {
        self.panelFrame = panelFrame
        self.headerHeight = headerHeight
        self.topContentHeight = topContentHeight
        self.dividerHeight = dividerHeight
        self.bottomContentHeight = bottomContentHeight
        self.topScrolls = topScrolls
        self.bottomScrolls = bottomScrolls
    }
}

/// One column inside a multi-column row (a table cell, or one side of a key-value row).
/// Coordinates are image pixels, top-left origin.
public struct ScreenTextCell: Equatable {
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
public struct ScreenTextSegment: Equatable {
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
public struct ScreenTextBlock: Equatable {
    public enum Kind: String, Equatable {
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
public struct ScreenTextDocument: Equatable {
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
            let dists = varianceSource.map { p -> CGFloat in
                let dr = CGFloat(p.0) - bg.r * 255
                let dg = CGFloat(p.1) - bg.g * 255
                let db = CGFloat(p.2) - bg.b * 255
                return sqrt(dr * dr + dg * dg + db * db)
            }.sorted()
            let keep = max(1, Int(Double(dists.count) * 0.85))
            let meanSq = dists.prefix(keep).reduce(CGFloat(0)) { $0 + $1 * $1 } / CGFloat(keep)
            let ringRMS = sqrt(meanSq)
            return ringRMS > 22 && interiorBgShare < 0.62
        }()

        // 2. Foreground ink: interior pixels far enough from background; keep the strongest 35%
        //    (core glyph strokes, excluding grey anti-aliased fringe) and take their mode color.
        let bgR = bg.r * 255, bgG = bg.g * 255, bgB = bg.b * 255
        var inkCandidates: [(p: (Int, Int, Int), dist: CGFloat)] = []
        inkCandidates.reserveCapacity(interior.count / 3)
        for p in interior {
            let dr = CGFloat(p.0) - bgR, dg = CGFloat(p.1) - bgG, db = CGFloat(p.2) - bgB
            let d = sqrt(dr * dr + dg * dg + db * db)
            if d >= 38 { inkCandidates.append((p, d)) }
        }

        let rawInk: ScreenTextColor? = {
            guard !inkCandidates.isEmpty else { return nil }
            inkCandidates.sort { $0.dist > $1.dist }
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
        let bestNeutral: ScreenTextColor = bg.contrast(with: .darkInk) >= bg.contrast(with: .lightInk) ? .darkInk : .lightInk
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
            else if bg.contrast(with: ScreenTextColor(r: 0, g: 0, b: 0)) >= minContrast { target = ScreenTextColor(r: 0, g: 0, b: 0) }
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
        let flatLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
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

    /// Full pipeline: align translated text, compute non-overlapping expansion bounds, and sample RGB colors from `image`.
    public static func buildPatches(document: ScreenTextDocument, image: CGImage, translated: String) -> [ScreenTextPatch] {
        let items = align(document: document, translated: translated)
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

        // Single-segment block (e.g., a paragraph the model split into two lines): keep all translated lines inside segment box.
        if block.segments.count == 1, let seg = block.segments.first {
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
                    let same = isUnchanged(source: srcCell.text, translated: trimmed)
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

    private static func splitTableCells(_ line: String, expectedCount: Int) -> [String] {
        let byTab = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        if byTab.count == expectedCount { return byTab }
        // Some models occasionally turn tabs into runs of 2+ spaces: trim outer padding first, and accept only
        // if splitting yields the exact column count.
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if byTab.count == 1, !trimmed.isEmpty, let regex = try? NSRegularExpression(pattern: #" {2,}"#) {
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

    /// Merges lines that do not start with a list marker onto the preceding list item.
    private static func regroupListLines(_ lines: [String]) -> [String] {
        var out: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let startsItem = ScreenText.marker(trimmed) != nil
            if let last = out.last, !startsItem {
                let sep: String = {
                    guard let a = last.last, let b = trimmed.first else { return " " }
                    return (ScreenText.isCJK(a) && ScreenText.isCJK(b)) ? "" : " "
                }()
                out[out.count - 1] = last + sep + trimmed
            } else {
                out.append(line)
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

    // MARK: - Compare view & floating toolbar geometry (AppKit screen coordinates, y up)

    /// Minimum comfortable width for the stacked compare card (clamped to screen width).
    public static let compareMinWidth: CGFloat = 320
    /// Compact section header bar height ("Original" / "Translation").
    public static let compareHeaderHeight: CGFloat = 24
    /// Horizontal divider thickness between original and translation sections.
    public static let compareDividerHeight: CGFloat = 1

    /// Computes the compare card width for `selectionFrame` inside `screenVisibleFrame`.
    public static func compareWidth(selectionFrame: CGRect, screenVisibleFrame: CGRect, margin: CGFloat = 8) -> CGFloat {
        let maxW = max(120, screenVisibleFrame.width - margin * 2)
        return min(maxW, max(selectionFrame.width, min(compareMinWidth, maxW)))
    }

    /// Computes a screen-clamped stacked compare layout (original screenshot above, full translation below).
    /// Anchors the top edge to `selectionFrame.maxY` when space permits so the original stays right in place,
    /// shifting upward cleanly when the bottom translation would otherwise cross `screenVisibleFrame.minY`.
    public static func compareLayout(selectionFrame: CGRect, screenVisibleFrame: CGRect,
                                     translationContentHeight: CGFloat, toolbarReserve: CGFloat = 44,
                                     margin: CGFloat = 8) -> ScreenTextCompareLayout {
        let headerH = compareHeaderHeight
        let divH = compareDividerHeight
        let chromeH = headerH * 2 + divH
        let width = compareWidth(selectionFrame: selectionFrame, screenVisibleFrame: screenVisibleFrame, margin: margin)

        let rawOrigH = max(24, selectionFrame.height)
        let rawTransH = max(36, translationContentHeight)
        let maxTotalH = max(chromeH + 80, screenVisibleFrame.height - margin * 2 - toolbarReserve)
        let availableContentH = max(80, maxTotalH - chromeH)

        let topH: CGFloat
        let bottomH: CGFloat
        if rawOrigH + rawTransH <= availableContentH {
            topH = rawOrigH
            bottomH = rawTransH
        } else {
            // Keep both halves legible: cap the taller half while letting a compact half keep its natural height.
            let halfBudget = floor(availableContentH * 0.48)
            if rawOrigH <= halfBudget {
                topH = rawOrigH
                bottomH = max(48, availableContentH - topH)
            } else if rawTransH <= availableContentH - halfBudget {
                bottomH = rawTransH
                topH = max(48, availableContentH - bottomH)
            } else {
                topH = max(48, halfBudget)
                bottomH = max(48, availableContentH - topH)
            }
        }

        let totalH = min(maxTotalH, chromeH + topH + bottomH)
        let minX = screenVisibleFrame.minX + margin
        let maxX = max(minX, screenVisibleFrame.maxX - margin - width)
        let x = min(max(selectionFrame.minX, minX), maxX)

        // Anchor the top of the original image close to `selectionFrame.maxY` (accounting for the top header bar).
        let idealMaxY = min(screenVisibleFrame.maxY - margin, selectionFrame.maxY + headerH)
        let minAllowedMinY = screenVisibleFrame.minY + margin + toolbarReserve
        let idealMinY = idealMaxY - totalH
        let y: CGFloat
        if idealMinY >= minAllowedMinY {
            y = idealMinY
        } else {
            // Shift upward to keep the entire compare card + below-docked toolbar inside the visible display.
            let maxYLimit = screenVisibleFrame.maxY - margin
            y = max(screenVisibleFrame.minY + margin, min(minAllowedMinY, maxYLimit - totalH))
        }

        let frame = CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: totalH.rounded())
        return ScreenTextCompareLayout(
            panelFrame: frame,
            headerHeight: headerH,
            topContentHeight: topH.rounded(),
            dividerHeight: divH,
            bottomContentHeight: max(24, frame.height - chromeH - topH.rounded()),
            topScrolls: rawOrigH > topH + 1,
            bottomScrolls: rawTransH > (frame.height - chromeH - topH.rounded()) + 1
        )
    }

    /// Places the compact overlay toolbar cleanly outside `overlayFrame` using `StripDock`.
    public static func toolbarFrame(toolbarSize: CGSize, around overlayFrame: CGRect,
                                    screenVisibleFrame: CGRect, gap: CGFloat = 8, margin: CGFloat = 8) -> CGRect {
        let origin = StripDock.place(strip: toolbarSize, selection: overlayFrame, screen: screenVisibleFrame,
                                     gap: gap, margin: margin)
        return CGRect(x: origin.x.rounded(), y: origin.y.rounded(),
                      width: toolbarSize.width.rounded(), height: toolbarSize.height.rounded())
    }
}
