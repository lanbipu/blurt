import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import XCTest
@testable import BlurtCore

final class ScreenTextInPlaceTests: XCTestCase {
    typealias S = ScreenText

    static var fixtures: URL {
        var u = URL(fileURLWithPath: #filePath)
        for _ in 0..<7 { u.deleteLastPathComponent() }
        return u.appendingPathComponent("tests/fixtures/screen_text")
    }

    private func fixtureImage(_ name: String) throws -> CGImage {
        let d = try Data(contentsOf: Self.fixtures.appendingPathComponent(name + ".png"))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(d as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
    }

    private func solidGray(width: Int, height: Int, gray: CGFloat = 1) -> ScreenText.Gray {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: gray, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ScreenText.Gray(ctx.makeImage()!)!
    }

    private func renderTextImage(width: Int, height: Int, bg: (CGFloat, CGFloat, CGFloat),
                                 fg: (CGFloat, CGFloat, CGFloat), text: String,
                                 at origin: CGPoint, fontSize: CGFloat = 28) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(colorSpace: cs, components: [bg.0, bg.1, bg.2, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)!
        let fgColor = CGColor(colorSpace: cs, components: [fg.0, fg.1, fg.2, 1])!
        let a = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor,
        ])
        // CoreText uses bottom-left origin
        ctx.textPosition = CGPoint(x: origin.x, y: CGFloat(height) - origin.y - fontSize)
        CTLineDraw(CTLineCreateWithAttributedString(a), ctx)
        return ctx.makeImage()!
    }

    // MARK: - 1. LayoutDocument fidelity across all official fixtures

    func testLayoutDocumentMatchesLayoutOnAllFixtures() throws {
        let rows = try String(contentsOf: Self.fixtures.appendingPathComponent("cases.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        XCTAssertGreaterThanOrEqual(rows.count, 17)
        for r in rows {
            let name = r["name"] as! String
            let img = try fixtureImage(name)
            let gray = try XCTUnwrap(S.Gray(img))
            let pieces = try S.read(img)
            let legacyText = S.layout(pieces, gray)
            let doc = S.layoutDocument(pieces, gray)
            XCTAssertEqual(doc.text, legacyText, "doc.text diverged from layout on fixture \(name)")
            XCTAssertEqual(doc.blocks.map(\.text).joined(separator: "\n\n"), doc.text,
                           "blocks text join diverged on fixture \(name)")
            if !doc.text.isEmpty {
                XCTAssertFalse(doc.blocks.isEmpty, name)
                XCTAssertGreaterThan(doc.unionBox.width, 0, name)
                XCTAssertGreaterThan(doc.unionBox.height, 0, name)
                for block in doc.blocks {
                    XCTAssertFalse(block.segments.isEmpty, name)
                    for seg in block.segments {
                        XCTAssertGreaterThan(seg.box.width, 0, name)
                        XCTAssertGreaterThan(seg.box.height, 0, name)
                        XCTAssertGreaterThan(seg.lineHeight, 0, name)
                    }
                }
            }
        }
    }

    // MARK: - 2. Block/segment/cell structure for paragraph, list, table, and code

    func testLayoutDocumentCapturesParagraphListTableAndCodeGeometry() {
        let gray = solidGray(width: 800, height: 1000)

        // Paragraph with 1-em first-line indent (2 wrapped rows; indent 24 px <= 1.2 * lineH so ScreenText keeps it as paragraph)
        let p1 = S.Piece(text: "The quick brown fox jumps over the lazy", box: CGRect(x: 44, y: 20, width: 716, height: 24))
        let p2 = S.Piece(text: "dog near the river bank.", box: CGRect(x: 20, y: 50, width: 320, height: 24))

        // List with a wrapped item and a nested bullet item
        let l1 = S.Piece(text: "• First item wraps across the full width", box: CGRect(x: 20, y: 140, width: 740, height: 24))
        let l2 = S.Piece(text: "continuation of first item", box: CGRect(x: 42, y: 170, width: 340, height: 24))
        let l3 = S.Piece(text: "• Nested sub-item", box: CGRect(x: 56, y: 200, width: 260, height: 24))

        // Multi-column table (2 rows x 3 columns)
        let t1c1 = S.Piece(text: "Plan", box: CGRect(x: 20, y: 300, width: 80, height: 24))
        let t1c2 = S.Piece(text: "Price", box: CGRect(x: 240, y: 300, width: 90, height: 24))
        let t1c3 = S.Piece(text: "Status", box: CGRect(x: 500, y: 300, width: 100, height: 24))
        let t2c1 = S.Piece(text: "Pro", box: CGRect(x: 20, y: 334, width: 60, height: 24))
        let t2c2 = S.Piece(text: "$19", box: CGRect(x: 240, y: 334, width: 60, height: 24))
        let t2c3 = S.Piece(text: "Active", box: CGRect(x: 500, y: 334, width: 90, height: 24))

        // Preformatted code block with indentation
        let c1 = S.Piece(text: "func greet() {", box: CGRect(x: 20, y: 440, width: 180, height: 24))
        let c2 = S.Piece(text: "// say hello", box: CGRect(x: 68, y: 470, width: 160, height: 24))
        let c3 = S.Piece(text: "}", box: CGRect(x: 20, y: 500, width: 20, height: 24))

        let doc = S.layoutDocument([p1, p2, l1, l2, l3, t1c1, t1c2, t1c3, t2c1, t2c2, t2c3, c1, c2, c3], gray)
        XCTAssertEqual(doc.blocks.count, 4)

        // Paragraph
        XCTAssertEqual(doc.blocks[0].kind, .paragraph)
        XCTAssertEqual(doc.blocks[0].segments.count, 1)
        XCTAssertEqual(doc.blocks[0].segments[0].rowCount, 2)
        XCTAssertEqual(doc.blocks[0].segments[0].box, CGRect(x: 20, y: 20, width: 740, height: 54))
        XCTAssertEqual(doc.blocks[0].segments[0].firstLineIndent, 24, accuracy: 0.5)

        // List
        XCTAssertEqual(doc.blocks[1].kind, .list)
        XCTAssertEqual(doc.blocks[1].segments.count, 2)
        XCTAssertEqual(doc.blocks[1].segments[0].rowCount, 2)
        XCTAssertEqual(doc.blocks[1].segments[0].hangingIndent, 22, accuracy: 0.5)
        XCTAssertEqual(doc.blocks[1].segments[1].syntheticIndentSpaces, 2)

        // Table
        XCTAssertEqual(doc.blocks[2].kind, .table)
        XCTAssertEqual(doc.blocks[2].segments.count, 2)
        XCTAssertEqual(doc.blocks[2].segments[0].cells.count, 3)
        XCTAssertEqual(doc.blocks[2].segments[1].cells.map(\.text), ["Pro", "$19", "Active"])
        XCTAssertEqual(doc.blocks[2].segments[1].cells[1].box, CGRect(x: 240, y: 334, width: 60, height: 24))

        // Code
        XCTAssertEqual(doc.blocks[3].kind, .preformatted)
        XCTAssertEqual(doc.blocks[3].segments.count, 3)
        XCTAssertTrue(doc.blocks[3].segments.allSatisfy(\.monospaced))
        XCTAssertGreaterThan(doc.blocks[3].segments[1].syntheticIndentSpaces, 0)
        XCTAssertEqual(doc.blocks[3].segments[1].box.minX, 68)
    }

    // MARK: - 3. Translation alignment (happy paths, unchanged skipping, synthetic indent, fallbacks)

    func testAlignExactTableCodeListAndUnchangedSkipping() {
        let paraSeg = ScreenTextSegment(text: "Hello world.", box: CGRect(x: 20, y: 20, width: 300, height: 30), lineHeight: 24)
        let list1 = ScreenTextSegment(text: "- First item", box: CGRect(x: 20, y: 80, width: 300, height: 24), lineHeight: 24)
        let list2 = ScreenTextSegment(text: "  - Nested item", box: CGRect(x: 48, y: 110, width: 260, height: 24),
                                      lineHeight: 24, syntheticIndentSpaces: 2)
        let tableRow = ScreenTextSegment(
            text: "Plan\t$19\tActive",
            box: CGRect(x: 20, y: 180, width: 520, height: 24),
            lineHeight: 24,
            cells: [
                ScreenTextCell(text: "Plan", box: CGRect(x: 20, y: 180, width: 80, height: 24)),
                ScreenTextCell(text: "$19", box: CGRect(x: 200, y: 180, width: 60, height: 24)),
                ScreenTextCell(text: "Active", box: CGRect(x: 420, y: 180, width: 120, height: 24)),
            ]
        )
        let code1 = ScreenTextSegment(text: "func greet() {", box: CGRect(x: 20, y: 260, width: 180, height: 24),
                                      lineHeight: 24, monospaced: true)
        let code2 = ScreenTextSegment(text: "    // say hello", box: CGRect(x: 68, y: 290, width: 180, height: 24),
                                      lineHeight: 24, syntheticIndentSpaces: 4, monospaced: true)
        let code3 = ScreenTextSegment(text: "}", box: CGRect(x: 20, y: 320, width: 20, height: 24),
                                      lineHeight: 24, monospaced: true)

        let doc = ScreenTextDocument(imageSize: CGSize(width: 600, height: 400), text: "", blocks: [
            ScreenTextBlock(kind: .paragraph, box: paraSeg.box, segments: [paraSeg]),
            ScreenTextBlock(kind: .list, box: list1.box.union(list2.box), segments: [list1, list2]),
            ScreenTextBlock(kind: .table, box: tableRow.box, segments: [tableRow]),
            ScreenTextBlock(kind: .preformatted, box: code1.box.union(code2.box).union(code3.box), segments: [code1, code2, code3]),
        ])

        let translated = """
        你好世界。

        - 第一项
          - 嵌套子项

        方案\t$19\t已启用

        func greet() {
            // 打招呼
        }
        """

        let items = ScreenTextInPlace.align(document: doc, translated: translated)
        // 1 paragraph + 2 list + 3 table cells + 3 code lines = 9 items
        XCTAssertEqual(items.count, 9)

        XCTAssertEqual(items[0].translatedText, "你好世界。")
        XCTAssertFalse(items[0].unchanged)

        // Nested list item strips synthetic leading spaces (box.minX is already indented to 48)
        XCTAssertEqual(items[2].translatedText, "- 嵌套子项")
        XCTAssertEqual(items[2].box.minX, 48)

        // Table cells align 1:1 and "$19" is preserved as unchanged
        XCTAssertEqual(items[3].translatedText, "方案")
        XCTAssertTrue(items[3].isTableCell)
        XCTAssertEqual(items[4].translatedText, "$19")
        XCTAssertTrue(items[4].unchanged)
        XCTAssertEqual(items[5].translatedText, "已启用")
        XCTAssertFalse(items[5].unchanged)

        // Code block: untouched syntax lines keep unchanged == true; translated comment strips synthetic indent
        XCTAssertTrue(items[6].unchanged)
        XCTAssertFalse(items[7].unchanged)
        XCTAssertEqual(items[7].translatedText, "// 打招呼")
        XCTAssertTrue(items[7].monospaced)
        XCTAssertTrue(items[8].unchanged)
    }

    func testAlignTableMultiSpaceAndColumnMismatchFallbacks() {
        let row = ScreenTextSegment(
            text: "Name\tRole\tCity",
            box: CGRect(x: 10, y: 10, width: 400, height: 24),
            lineHeight: 24,
            cells: [
                ScreenTextCell(text: "Name", box: CGRect(x: 10, y: 10, width: 80, height: 24)),
                ScreenTextCell(text: "Role", box: CGRect(x: 150, y: 10, width: 80, height: 24)),
                ScreenTextCell(text: "City", box: CGRect(x: 300, y: 10, width: 110, height: 24)),
            ]
        )
        let doc = ScreenTextDocument(imageSize: CGSize(width: 450, height: 60), text: row.text, blocks: [
            ScreenTextBlock(kind: .table, box: row.box, segments: [row]),
        ])

        // Model used multiple spaces instead of tabs (including leading/trailing padding on a second row) → still splits cleanly!
        let row2 = ScreenTextSegment(
            text: "Pro\t$19\tActive",
            box: CGRect(x: 10, y: 44, width: 400, height: 24),
            lineHeight: 24,
            cells: [
                ScreenTextCell(text: "Pro", box: CGRect(x: 10, y: 44, width: 80, height: 24)),
                ScreenTextCell(text: "$19", box: CGRect(x: 150, y: 44, width: 80, height: 24)),
                ScreenTextCell(text: "Active", box: CGRect(x: 300, y: 44, width: 110, height: 24)),
            ]
        )
        let twoRowDoc = ScreenTextDocument(imageSize: CGSize(width: 450, height: 100), text: row.text + "\n" + row2.text, blocks: [
            ScreenTextBlock(kind: .table, box: row.box.union(row2.box), segments: [row, row2]),
        ])
        let spaced = ScreenTextInPlace.align(document: twoRowDoc, translated: "姓名   角色   城市\n  专业版   $19   已启用  ")
        XCTAssertEqual(spaced.count, 6)
        XCTAssertEqual(spaced.map(\.translatedText), ["姓名", "角色", "城市", "专业版", "$19", "已启用"])

        // Model collapsed columns into 2 tabs-less parts → graceful row-level fallback (no dropped text)
        let collapsed = ScreenTextInPlace.align(document: doc, translated: "姓名和角色\t城市")
        XCTAssertEqual(collapsed.count, 1)
        XCTAssertEqual(collapsed[0].box, row.box)
        XCTAssertTrue(collapsed[0].translatedText.contains("姓名和角色"))
        XCTAssertTrue(collapsed[0].translatedText.contains("城市"))
    }

    func testAlignFallbacksForDroppedBlankLinesSplitListAndTotalMismatch() {
        let b1 = ScreenTextBlock(kind: .paragraph, box: CGRect(x: 20, y: 20, width: 300, height: 30), segments: [
            ScreenTextSegment(text: "First paragraph.", box: CGRect(x: 20, y: 20, width: 300, height: 30), lineHeight: 24),
        ])
        let b2 = ScreenTextBlock(kind: .list, box: CGRect(x: 20, y: 80, width: 300, height: 60), segments: [
            ScreenTextSegment(text: "- Item one", box: CGRect(x: 20, y: 80, width: 300, height: 24), lineHeight: 24),
            ScreenTextSegment(text: "- Item two", box: CGRect(x: 20, y: 114, width: 300, height: 24), lineHeight: 24),
        ])
        let doc = ScreenTextDocument(imageSize: CGSize(width: 400, height: 200),
                                     text: b1.text + "\n\n" + b2.text, blocks: [b1, b2])

        // 1. Model dropped the blank line between blocks → flat line match still aligns all 3 segments 1:1
        let noBlank = ScreenTextInPlace.align(document: doc, translated: "第一段。\n- 第一项\n- 第二项")
        XCTAssertEqual(noBlank.count, 3)
        XCTAssertEqual(noBlank.map(\.translatedText), ["第一段。", "- 第一项", "- 第二项"])
        XCTAssertEqual(noBlank[0].box, b1.segments[0].box)
        XCTAssertEqual(noBlank[2].box, b2.segments[1].box)

        // 2. Model wrapped a list item across 2 lines → list regrouping recovers exact 2 items (no CJK space; space for Latin)
        let wrappedList = ScreenTextInPlace.align(document: doc, translated: "第一段。\n\n- 第一项内容\n续行补充\n- 第二项")
        XCTAssertEqual(wrappedList.count, 3)
        XCTAssertEqual(wrappedList[1].translatedText, "- 第一项内容续行补充")
        XCTAssertEqual(wrappedList[2].translatedText, "- 第二项")

        let wrappedLatin = ScreenTextInPlace.align(document: doc, translated: "First paragraph.\n\n- First item\ncontinued here\n- Second item")
        XCTAssertEqual(wrappedLatin.count, 3)
        XCTAssertEqual(wrappedLatin[1].translatedText, "- First item continued here")

        // 3. Total structural mismatch (different block count AND line count) → falls back to unionBox, zero lost text
        let scrambled = ScreenTextInPlace.align(document: doc, translated: "汇总：第一段与两项内容合并输出。")
        XCTAssertEqual(scrambled.count, 1)
        XCTAssertEqual(scrambled[0].box, doc.unionBox)
        XCTAssertEqual(scrambled[0].translatedText, "汇总：第一段与两项内容合并输出。")

        // 4. Empty inputs
        XCTAssertEqual(ScreenTextInPlace.align(document: doc, translated: "   \n "), [])
        XCTAssertEqual(ScreenTextInPlace.align(document: ScreenTextDocument(imageSize: .zero, text: "", blocks: []), translated: "Hi"), [])
    }

    // MARK: - 4. RGB color sampling & WCAG contrast floor

    func testColorSamplingLightDarkZebraAndComplexBackgrounds() throws {
        // Light mode: black text on white
        let lightImg = renderTextImage(width: 300, height: 80, bg: (1, 1, 1), fg: (0.05, 0.05, 0.05),
                                       text: "Hello World", at: CGPoint(x: 20, y: 20))
        let lightBuf = try XCTUnwrap(ScreenTextPixelBuffer(lightImg))
        let light = lightBuf.sampleColors(for: CGRect(x: 18, y: 18, width: 180, height: 36))
        XCTAssertGreaterThan(light.background.r, 0.95)
        XCTAssertLessThan(light.foreground.r, 0.25)
        XCTAssertFalse(light.isComplexBackground)
        XCTAssertGreaterThanOrEqual(light.contrastRatio, 4.5)

        // Dark IDE: green comment on #1E1E1E
        let darkImg = renderTextImage(width: 340, height: 80, bg: (30/255, 30/255, 30/255),
                                      fg: (106/255, 175/255, 95/255), text: "// Dark comment", at: CGPoint(x: 20, y: 20))
        let darkBuf = try XCTUnwrap(ScreenTextPixelBuffer(darkImg))
        let dark = darkBuf.sampleColors(for: CGRect(x: 18, y: 18, width: 230, height: 36))
        XCTAssertLessThan(dark.background.r, 0.2)
        XCTAssertGreaterThan(dark.foreground.g, dark.foreground.r)
        XCTAssertFalse(dark.isComplexBackground)
        XCTAssertGreaterThanOrEqual(dark.contrastRatio, 4.5)

        // Zebra table row: soft blue-gray band surrounded by white rows
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let zCtx = CGContext(data: nil, width: 320, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                             space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        zCtx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1])!)
        zCtx.fill(CGRect(x: 0, y: 0, width: 320, height: 120))
        // Middle zebra band y=40..80 (in CG bottom-left, also 40..80)
        zCtx.setFillColor(CGColor(colorSpace: cs, components: [0.88, 0.91, 0.96, 1])!)
        zCtx.fill(CGRect(x: 0, y: 40, width: 320, height: 40))
        let zebraBuf = try XCTUnwrap(ScreenTextPixelBuffer(zCtx.makeImage()!))
        let zebra = zebraBuf.sampleColors(for: CGRect(x: 20, y: 46, width: 200, height: 28))
        XCTAssertLessThan(zebra.background.r, 0.93)
        XCTAssertGreaterThan(zebra.background.b, zebra.background.r)
        XCTAssertGreaterThanOrEqual(zebra.contrastRatio, 4.5)

        // High-variance photo/checkered background triggers isComplexBackground
        let pCtx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                             space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for row in 0..<10 {
            for col in 0..<20 {
                let darkTile = (row + col) % 2 == 0
                let c: [CGFloat] = darkTile ? [0.15, 0.25, 0.55, 1] : [0.95, 0.78, 0.25, 1]
                pCtx.setFillColor(CGColor(colorSpace: cs, components: c)!)
                pCtx.fill(CGRect(x: col * 10, y: row * 10, width: 10, height: 10))
            }
        }
        let complexBuf = try XCTUnwrap(ScreenTextPixelBuffer(pCtx.makeImage()!))
        let complex = complexBuf.sampleColors(for: CGRect(x: 20, y: 20, width: 140, height: 40))
        XCTAssertTrue(complex.isComplexBackground)
        XCTAssertGreaterThanOrEqual(complex.contrastRatio, 4.5)

        // Low-contrast ink is automatically strengthened to >= 4.5:1
        let boosted = ScreenTextPixelBuffer.ensureContrast(ink: ScreenTextColor(r: 0.75, g: 0.75, b: 0.75),
                                                           against: .white, minContrast: 4.5)
        XCTAssertGreaterThanOrEqual(ScreenTextColor.white.contrast(with: boosted), 4.5)

        // Edge-touching / degenerate boxes never crash
        let edgeSample = lightBuf.sampleColors(for: CGRect(x: 0, y: 0, width: 0, height: 0))
        XCTAssertGreaterThanOrEqual(edgeSample.contrastRatio, 4.5)

        // Asymmetric top-RED / bottom-BLUE image verifies top-left pixel origin in ScreenTextPixelBuffer
        let asymCtx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        asymCtx.setFillColor(CGColor(colorSpace: cs, components: [1, 0, 0, 1])!)
        asymCtx.fill(CGRect(x: 0, y: 50, width: 200, height: 50)) // top half in CG
        asymCtx.setFillColor(CGColor(colorSpace: cs, components: [0, 0, 1, 1])!)
        asymCtx.fill(CGRect(x: 0, y: 0, width: 200, height: 50))  // bottom half in CG
        let asymBuf = try XCTUnwrap(ScreenTextPixelBuffer(asymCtx.makeImage()!))
        let topHalf = asymBuf.sampleColors(for: CGRect(x: 20, y: 10, width: 100, height: 20))
        let botHalf = asymBuf.sampleColors(for: CGRect(x: 20, y: 65, width: 100, height: 20))
        XCTAssertGreaterThan(topHalf.background.r, 0.9)
        XCTAssertLessThan(topHalf.background.b, 0.1)
        XCTAssertGreaterThan(botHalf.background.b, 0.9)
        XCTAssertLessThan(botHalf.background.r, 0.1)

        // Saturated colored button pill (#007AFF) with white label on white page keeps blue bg, white text, non-complex
        let btnCtx = CGContext(data: nil, width: 200, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                               space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        btnCtx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1])!)
        btnCtx.fill(CGRect(x: 0, y: 0, width: 200, height: 80))
        btnCtx.setFillColor(CGColor(colorSpace: cs, components: [0.0, 0.48, 1.0, 1.0])!)
        btnCtx.fill(CGRect(x: 50, y: 24, width: 100, height: 32))
        let btnFont = CTFontCreateUIFontForLanguage(.system, 20, nil)!
        let btnAttr = NSAttributedString(string: "Submit", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): btnFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(colorSpace: cs, components: [1, 1, 1, 1])!,
        ])
        btnCtx.textPosition = CGPoint(x: 62, y: 33)
        CTLineDraw(CTLineCreateWithAttributedString(btnAttr), btnCtx)
        let btnBuf = try XCTUnwrap(ScreenTextPixelBuffer(btnCtx.makeImage()!))
        let btnSample = btnBuf.sampleColors(for: CGRect(x: 52, y: 25, width: 96, height: 30))
        XCTAssertGreaterThan(btnSample.background.b, 0.7)
        XCTAssertLessThan(btnSample.background.r, 0.25)
        XCTAssertGreaterThan(btnSample.foreground.r, 0.9)
        XCTAssertGreaterThan(btnSample.foreground.g, 0.9)
        XCTAssertGreaterThan(btnSample.foreground.b, 0.9)
        XCTAssertFalse(btnSample.isComplexBackground)
    }

    func testBorderedTablePatchesClampBeforeGridlinesAndWideListRespectsBlockMargin() throws {
        // Real bordered table fixture: cell availableBox must stop strictly left of vertical gridlines
        // and above horizontal gridlines so translated text never erases table borders.
        let tableImg = try fixtureImage("table")
        let tableDoc = try S.document(in: tableImg).document
        let tablePatches = ScreenTextInPlace.buildPatches(
            document: tableDoc,
            image: tableImg,
            translated: "Option\tCost\tLatency\nRead-only replica\t¥1.2/hour\t<1s\nDTS AnalyticDB\t¥860/month\t~5 min"
        )
        XCTAssertEqual(tablePatches.count, 9)
        // Row 2 Col 1 ("¥860/month"): vertical border in table.png is around x≈453 px (left of col 2 at x≈472)
        let row2col1 = tablePatches[7]
        XCTAssertLessThan(row2col1.availableBox.maxX, 454, "Table cell should clamp before vertical gridline")
        // Row 0 Col 0 ("Option"): horizontal border in table.png is around y≈74 px (above row 1 at y≈96)
        let row0col0 = tablePatches[0]
        XCTAssertLessThan(row0col0.availableBox.maxY, 76, "Table cell should clamp above horizontal gridline")

        // Wide list block: a 1-line sibling item must stay within the list block's right margin (not stretch to image edge)
        let wideList = [
            ScreenTextAlignedItem(kind: .list, sourceText: "1. Long wrapped item", translatedText: "1. Long wrapped item",
                                  box: CGRect(x: 30, y: 20, width: 800, height: 60),
                                  blockBox: CGRect(x: 30, y: 20, width: 800, height: 110),
                                  lineHeight: 24, isSingleLineHint: false),
            ScreenTextAlignedItem(kind: .list, sourceText: "2. Short item", translatedText: "2. Much longer translated short item",
                                  box: CGRect(x: 30, y: 95, width: 300, height: 24),
                                  blockBox: CGRect(x: 30, y: 20, width: 800, height: 110),
                                  lineHeight: 24, isSingleLineHint: true),
        ]
        let listAvail = ScreenTextInPlace.computeAvailableBoxes(for: wideList, imageBounds: CGRect(x: 0, y: 0, width: 1000, height: 200))
        XCTAssertLessThanOrEqual(listAvail[1].maxX, 830.5, "1-line item inside wide list should align with block right edge")
    }

    // MARK: - 5. Non-overlapping available boxes & pixel → point mapping

    func testAvailableBoxesPreventColumnAndParagraphOverlap() {
        let items = [
            ScreenTextAlignedItem(kind: .table, sourceText: "Plan", translatedText: "订阅方案",
                                  box: CGRect(x: 20, y: 20, width: 60, height: 24),
                                  blockBox: CGRect(x: 20, y: 20, width: 400, height: 60),
                                  lineHeight: 24, isTableCell: true, rowGroupID: 0, columnIndex: 0),
            ScreenTextAlignedItem(kind: .table, sourceText: "Price", translatedText: "价格",
                                  box: CGRect(x: 180, y: 20, width: 60, height: 24),
                                  blockBox: CGRect(x: 20, y: 20, width: 400, height: 60),
                                  lineHeight: 24, isTableCell: true, rowGroupID: 0, columnIndex: 1),
            ScreenTextAlignedItem(kind: .paragraph, sourceText: "Next paragraph", translatedText: "下一段",
                                  box: CGRect(x: 20, y: 120, width: 380, height: 30),
                                  blockBox: CGRect(x: 20, y: 120, width: 380, height: 30),
                                  lineHeight: 24),
        ]
        let avail = ScreenTextInPlace.computeAvailableBoxes(for: items, imageBounds: CGRect(x: 0, y: 0, width: 500, height: 200))
        XCTAssertEqual(avail.count, 3)
        // Column 0 may expand toward column 1, but stops before column 1's left edge
        XCTAssertGreaterThan(avail[0].width, items[0].box.width)
        XCTAssertLessThan(avail[0].maxX, items[1].box.minX)
        // Row 0 stops cleanly above the next paragraph
        XCTAssertLessThan(avail[0].maxY, items[2].box.minY)

        // A short single-line label inside a generous selection can expand into empty right margin
        let shortLabel = [
            ScreenTextAlignedItem(kind: .paragraph, sourceText: "保存", translatedText: "Save Changes",
                                  box: CGRect(x: 20, y: 20, width: 60, height: 24),
                                  blockBox: CGRect(x: 20, y: 20, width: 60, height: 24),
                                  lineHeight: 24, isSingleLineHint: true),
        ]
        let shortAvail = ScreenTextInPlace.computeAvailableBoxes(for: shortLabel, imageBounds: CGRect(x: 0, y: 0, width: 320, height: 80))
        XCTAssertGreaterThan(shortAvail[0].width, 250)
    }

    func testPixelToPointMappingHandlesRetina1xAndZeroSizes() {
        let retina = ScreenTextInPlace.pixelToPoint(CGRect(x: 40, y: 80, width: 200, height: 60),
                                                    imageSize: CGSize(width: 800, height: 400),
                                                    overlaySize: CGSize(width: 400, height: 200))
        XCTAssertEqual(retina, CGRect(x: 20, y: 40, width: 100, height: 30))

        let oneX = ScreenTextInPlace.pixelToPoint(CGRect(x: 40, y: 80, width: 200, height: 60),
                                                  imageSize: CGSize(width: 400, height: 200),
                                                  overlaySize: CGSize(width: 400, height: 200))
        XCTAssertEqual(oneX, CGRect(x: 40, y: 80, width: 200, height: 60))

        XCTAssertEqual(ScreenTextInPlace.pixelToPoint(CGRect(x: 10, y: 10, width: 20, height: 20),
                                                      imageSize: .zero, overlaySize: CGSize(width: 100, height: 100)), .zero)
    }

    // MARK: - 6. Config serialization & SettingsCatalog search

    func testDisplayModeConfigSerializationAndSettingsSearch() {
        // Default `.copy` omits the `"display"` key for 100% compatibility with official builds
        let def = ScreenTranslateConfig()
        XCTAssertEqual(def.displayMode, .copy)
        XCTAssertNil(def.json["display"])

        // `.inPlace` round-trips cleanly
        var custom = ScreenTranslateConfig()
        custom.target = .zh
        custom.displayMode = .inPlace
        XCTAssertEqual(custom.json["display"] as? String, "in_place")
        XCTAssertEqual(ScreenTranslateConfig(json: custom.json), custom)

        // Unknown value falls back to `.copy`
        XCTAssertEqual(ScreenTranslateConfig(json: ["cloud": true, "display": "future_mode"]).displayMode, .copy)

        // SettingsCatalog search finds the new row in both English and Chinese
        defer { Loc.setting = nil }
        Loc.setting = "en"
        XCTAssertTrue(SettingsCatalog.search("in place", off: []).contains { $0.entry.id == "screentext.translate_display" })
        Loc.setting = "zh-Hans"
        XCTAssertTrue(SettingsCatalog.search("原位显示", off: []).contains { $0.entry.id == "screentext.translate_display" })
    }

    // MARK: - 7. Interleaved line-by-line bilingual pairs & toolbar docking

    func testBilingualPairsAndToolbarDocking() {
        // 1. Mixed document: paragraph + list + multi-column table + code (one unchanged line, one translated comment)
        let paraSeg = ScreenTextSegment(text: "First paragraph text.", box: CGRect(x: 0, y: 0, width: 400, height: 30), lineHeight: 24)
        let listSeg1 = ScreenTextSegment(text: "- Item one", box: CGRect(x: 0, y: 50, width: 300, height: 24), lineHeight: 24)
        let listSeg2 = ScreenTextSegment(text: "- Item two", box: CGRect(x: 0, y: 80, width: 300, height: 24), lineHeight: 24)
        let tableRow = ScreenTextSegment(
            text: "Plan\tPrice",
            box: CGRect(x: 0, y: 120, width: 400, height: 24),
            lineHeight: 24,
            cells: [
                ScreenTextCell(text: "Plan", box: CGRect(x: 0, y: 120, width: 140, height: 24)),
                ScreenTextCell(text: "Price", box: CGRect(x: 200, y: 120, width: 120, height: 24)),
            ]
        )
        let codeSeg1 = ScreenTextSegment(text: "let count = 42", box: CGRect(x: 0, y: 160, width: 220, height: 22), lineHeight: 22, monospaced: true)
        let codeSeg2 = ScreenTextSegment(text: "// Save changes", box: CGRect(x: 0, y: 190, width: 240, height: 22), lineHeight: 22, monospaced: true)

        let doc = ScreenTextDocument(
            imageSize: CGSize(width: 500, height: 240),
            text: "First paragraph text.\n\n- Item one\n- Item two\n\nPlan\tPrice\n\nlet count = 42\n// Save changes",
            blocks: [
                ScreenTextBlock(kind: .paragraph, box: paraSeg.box, segments: [paraSeg]),
                ScreenTextBlock(kind: .list, box: listSeg1.box.union(listSeg2.box), segments: [listSeg1, listSeg2]),
                ScreenTextBlock(kind: .table, box: tableRow.box, segments: [tableRow]),
                ScreenTextBlock(kind: .preformatted, box: codeSeg1.box.union(codeSeg2.box), segments: [codeSeg1, codeSeg2]),
            ]
        )
        let translated = "第一段正文。\n\n- 第一项\n- 第二项\n\n方案\t价格\n\nlet count = 42\n// 保存更改"

        let pairs = ScreenTextInPlace.bilingualPairs(document: doc, translated: translated)
        XCTAssertEqual(pairs.count, 6)
        XCTAssertEqual(pairs[0].original, "First paragraph text.")
        XCTAssertEqual(pairs[0].translation, "第一段正文。")
        XCTAssertEqual(pairs[1].original, "- Item one")
        XCTAssertEqual(pairs[1].translation, "- 第一项")
        XCTAssertEqual(pairs[2].original, "- Item two")
        XCTAssertEqual(pairs[2].translation, "- 第二项")
        // Multi-column table cells are grouped back into one row pair for clean row-by-row comparison
        XCTAssertEqual(pairs[3].original, "Plan  |  Price")
        XCTAssertEqual(pairs[3].translation, "方案  |  价格")
        // Unchanged code line is flagged unchanged so compare view renders it once cleanly
        XCTAssertTrue(pairs[4].unchanged)
        XCTAssertTrue(pairs[4].monospaced)
        XCTAssertFalse(pairs[5].unchanged)
        XCTAssertEqual(pairs[5].original, "// Save changes")
        XCTAssertEqual(pairs[5].translation, "// 保存更改")

        // 2. Toolbar docking stays outside selection and inside visible screen (flips above when near bottom)
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let barSize = CGSize(width: 280, height: 34)

        let midSel = CGRect(x: 200, y: 500, width: 480, height: 140)
        let midBar = ScreenTextInPlace.toolbarFrame(toolbarSize: barSize, around: midSel, screenVisibleFrame: screen)
        XCTAssertEqual(midBar.maxX, midSel.maxX)
        XCTAssertEqual(midBar.maxY, midSel.minY - 8)

        let bottomSel = CGRect(x: 300, y: 12, width: 400, height: 120)
        let bottomBar = ScreenTextInPlace.toolbarFrame(toolbarSize: barSize, around: bottomSel, screenVisibleFrame: screen)
        XCTAssertEqual(bottomBar.minY, bottomSel.maxY + 8)
        XCTAssertLessThanOrEqual(bottomBar.maxY, screen.maxY - 8)
    }

    // MARK: - 8. Deep-review edge cases (empty cell, Pass 2 list regroup, whitespace lines, mutedInk WCAG, preformatted cells)

    func testReviewEdgeCasesAlignmentBilingualPairsAndMutedInkContrast() throws {
        // 1. Empty translated table cell falls back to original text AND marks unchanged == true (preserves crisp original pixels)
        let row = ScreenTextSegment(
            text: "Plan\t$19\tActive",
            box: CGRect(x: 10, y: 10, width: 400, height: 24),
            lineHeight: 24,
            cells: [
                ScreenTextCell(text: "Plan", box: CGRect(x: 10, y: 10, width: 80, height: 24)),
                ScreenTextCell(text: "$19", box: CGRect(x: 150, y: 10, width: 60, height: 24)),
                ScreenTextCell(text: "Active", box: CGRect(x: 300, y: 10, width: 110, height: 24)),
            ]
        )
        let tableDoc = ScreenTextDocument(imageSize: CGSize(width: 450, height: 60), text: row.text, blocks: [
            ScreenTextBlock(kind: .table, box: row.box, segments: [row]),
        ])
        let emptyCellItems = ScreenTextInPlace.align(document: tableDoc, translated: "方案\t   \t已启用")
        XCTAssertEqual(emptyCellItems.count, 3)
        XCTAssertEqual(emptyCellItems[1].translatedText, "$19")
        XCTAssertTrue(emptyCellItems[1].unchanged)

        // 2. Pass 2: model dropped blank line between paragraph and list AND wrapped a list item across 2 lines,
        //    while two non-list lines before the list stay separate (never glued together).
        let intro1 = ScreenTextSegment(text: "Overview", box: CGRect(x: 20, y: 20, width: 300, height: 24), lineHeight: 24)
        let intro2 = ScreenTextSegment(text: "Details below:", box: CGRect(x: 20, y: 50, width: 300, height: 24), lineHeight: 24)
        let item1 = ScreenTextSegment(text: "- First item", box: CGRect(x: 20, y: 100, width: 300, height: 24), lineHeight: 24)
        let item2 = ScreenTextSegment(text: "- Second item", box: CGRect(x: 20, y: 130, width: 300, height: 24), lineHeight: 24)
        let mixedDoc = ScreenTextDocument(
            imageSize: CGSize(width: 400, height: 200),
            text: "Overview\nDetails below:\n\n- First item\n- Second item",
            blocks: [
                ScreenTextBlock(kind: .paragraph, box: intro1.box.union(intro2.box), segments: [intro1, intro2]),
                ScreenTextBlock(kind: .list, box: item1.box.union(item2.box), segments: [item1, item2]),
            ]
        )
        let droppedAndWrapped = ScreenTextInPlace.align(
            document: mixedDoc,
            translated: "概述\n详情如下：\n- 第一项内容\n续行补充\n- 第二项"
        )
        XCTAssertEqual(droppedAndWrapped.count, 4)
        XCTAssertEqual(droppedAndWrapped.map(\.translatedText), ["概述", "详情如下：", "- 第一项内容续行补充", "- 第二项"])

        // 3. bilingualPairs handles whitespace-only blank lines inside multi-line fallback items
        let fallbackItem = ScreenTextAlignedItem(
            kind: .paragraph,
            sourceText: "Line one\n   \nLine two",
            translatedText: "第一行\n\n第二行",
            box: CGRect(x: 0, y: 0, width: 300, height: 60),
            blockBox: CGRect(x: 0, y: 0, width: 300, height: 60),
            lineHeight: 24
        )
        let wsPairs = ScreenTextInPlace.bilingualPairs(from: [fallbackItem])
        XCTAssertEqual(wsPairs.count, 2)
        XCTAssertEqual(wsPairs[0].original, "Line one")
        XCTAssertEqual(wsPairs[0].translation, "第一行")
        XCTAssertEqual(wsPairs[1].original, "Line two")
        XCTAssertEqual(wsPairs[1].translation, "第二行")

        // 4. buildPatches(from:image:) matches buildPatches(document:image:translated:)
        let img = renderTextImage(width: 450, height: 60, bg: (1, 1, 1), fg: (0.08, 0.08, 0.08),
                                  text: "Plan   $19   Active", at: CGPoint(x: 10, y: 12))
        let aligned = ScreenTextInPlace.align(document: tableDoc, translated: "方案\t$19\t已启用")
        let pDirect = ScreenTextInPlace.buildPatches(document: tableDoc, image: img, translated: "方案\t$19\t已启用")
        let pFrom = ScreenTextInPlace.buildPatches(from: aligned, image: img)
        XCTAssertEqual(pDirect, pFrom)

        // 5. mutedInk preserves WCAG AA contrast (>= 4.5:1) across light, dark, muted gray, and Solarized surfaces
        let surfaces: [(ScreenTextColor, ScreenTextColor)] = [
            (.white, .darkInk),
            (ScreenTextColor(r8: 30, g8: 30, b8: 30), .lightInk),
            (ScreenTextColor(r8: 238, g8: 238, b8: 238), ScreenTextColor(r8: 85, g8: 85, b8: 85)),
            (ScreenTextColor(r8: 32, g8: 32, b8: 36), ScreenTextColor(r8: 160, g8: 160, b8: 168)),
            (ScreenTextColor(r8: 253, g8: 246, b8: 227), ScreenTextColor(r8: 101, g8: 123, b8: 131)),
        ]
        for (bg, fg) in surfaces {
            let muted = ScreenTextInPlace.mutedInk(foreground: fg, background: bg)
            XCTAssertGreaterThanOrEqual(bg.contrast(with: muted), 4.5, "mutedInk contrast dropped below WCAG AA")
        }
        // On high-contrast white/black, mutedInk is genuinely softer than full ink
        let softOnWhite = ScreenTextInPlace.mutedInk(foreground: .darkInk, background: .white)
        XCTAssertGreaterThan(softOnWhite.luminance, ScreenTextColor.darkInk.luminance + 0.05)

        // 6. Preformatted multi-column row keeps cell.text free of synthetic indent spaces
        let gray = solidGray(width: 700, height: 200)
        let codeA = S.Piece(text: "header", box: CGRect(x: 20, y: 20, width: 80, height: 22))
        let codeB1 = S.Piece(text: "key", box: CGRect(x: 76, y: 50, width: 45, height: 22))
        let codeB2 = S.Piece(text: "value", box: CGRect(x: 240, y: 50, width: 65, height: 22))
        let preDoc = S.layoutDocument([codeA, codeB1, codeB2], gray)
        XCTAssertEqual(preDoc.blocks.first?.kind, .preformatted)
        XCTAssertEqual(preDoc.blocks.first?.segments[1].cells.map(\.text), ["key", "value"])
    }

    // MARK: - 9. Mid-gray WCAG contrast, sentence-level bilingual compare, and newline-split key-value cells

    func testMidGrayContrastSentenceCompareAndNewlineSplitCells() {
        // 1. Mid-gray backgrounds where neither darkInk nor lightInk reaches 4.5:1 still guarantee WCAG AA via pure black/white.
        let midGrays = [
            ScreenTextColor(r8: 118, g8: 118, b8: 118),
            ScreenTextColor(r8: 120, g8: 120, b8: 120),
            ScreenTextColor(r8: 128, g8: 128, b8: 128),
        ]
        for bg in midGrays {
            let nilInk = ScreenTextPixelBuffer.ensureContrast(ink: nil, against: bg, minContrast: 4.5)
            XCTAssertGreaterThanOrEqual(bg.contrast(with: nilInk), 4.5, "nil ink failed WCAG AA on mid-gray")
            let lightFaint = ScreenTextPixelBuffer.ensureContrast(ink: ScreenTextColor(r8: 135, g8: 135, b8: 135), against: bg, minContrast: 4.5)
            XCTAssertGreaterThanOrEqual(bg.contrast(with: lightFaint), 4.5, "light faint ink failed WCAG AA on mid-gray")
            let darkFaint = ScreenTextPixelBuffer.ensureContrast(ink: ScreenTextColor(r8: 105, g8: 105, b8: 105), against: bg, minContrast: 4.5)
            XCTAssertGreaterThanOrEqual(bg.contrast(with: darkFaint), 4.5, "dark faint ink failed WCAG AA on mid-gray")
            let muted = ScreenTextInPlace.mutedInk(foreground: nilInk, background: bg)
            XCTAssertGreaterThanOrEqual(bg.contrast(with: muted), 4.5, "mutedInk failed WCAG AA on mid-gray")
        }

        // 2. Multi-sentence paragraph splits sentence-by-sentence in Compare (respecting abbreviations, versions, and \n-broken translations).
        let multiPara = ScreenTextAlignedItem(
            kind: .paragraph,
            sourceText: "Blurt v1.2.2 supports Dr. Smith's workflow, e.g. quick OCR. It runs locally on macOS! Does it touch the clipboard? Never.",
            translatedText: "Blurt v1.2.2 支持 Smith 博士的工作流，例如快速取字。\n它在 macOS 本地运行！\n它会改动剪贴板吗？绝不。",
            box: CGRect(x: 0, y: 0, width: 480, height: 90),
            blockBox: CGRect(x: 0, y: 0, width: 480, height: 90),
            lineHeight: 24
        )
        let sentPairs = ScreenTextInPlace.bilingualPairs(from: [multiPara])
        XCTAssertEqual(sentPairs.count, 4)
        XCTAssertEqual(sentPairs[0].original, "Blurt v1.2.2 supports Dr. Smith's workflow, e.g. quick OCR.")
        XCTAssertEqual(sentPairs[0].translation, "Blurt v1.2.2 支持 Smith 博士的工作流，例如快速取字。")
        XCTAssertEqual(sentPairs[1].original, "It runs locally on macOS!")
        XCTAssertEqual(sentPairs[1].translation, "它在 macOS 本地运行！")
        XCTAssertEqual(sentPairs[2].original, "Does it touch the clipboard?")
        XCTAssertEqual(sentPairs[2].translation, "它会改动剪贴板吗？")
        XCTAssertEqual(sentPairs[3].original, "Never.")
        XCTAssertEqual(sentPairs[3].translation, "绝不。")

        // Mismatched sentence counts (translator merged two sentences into one) gracefully stay as one aligned pair.
        let mergedPara = ScreenTextAlignedItem(
            kind: .paragraph,
            sourceText: "First sentence. Second sentence. Third sentence.",
            translatedText: "前两句合并翻译。第三句。",
            box: CGRect(x: 0, y: 0, width: 400, height: 60),
            blockBox: CGRect(x: 0, y: 0, width: 400, height: 60),
            lineHeight: 24
        )
        let mergedPairs = ScreenTextInPlace.bilingualPairs(from: [mergedPara])
        XCTAssertEqual(mergedPairs.count, 1)
        XCTAssertEqual(mergedPairs[0].original, mergedPara.sourceText)
        XCTAssertEqual(mergedPairs[0].translation, mergedPara.translatedText)

        // List items and preformatted code lines are never sentence-split mid-item.
        let multiSentList = ScreenTextAlignedItem(
            kind: .list,
            sourceText: "- Check logs. Retry once.",
            translatedText: "- 检查日志。重试一次。",
            box: CGRect(x: 0, y: 0, width: 300, height: 24),
            blockBox: CGRect(x: 0, y: 0, width: 300, height: 24),
            lineHeight: 24
        )
        XCTAssertEqual(ScreenTextInPlace.bilingualPairs(from: [multiSentList]).count, 1)

        // 3. Single-row multi-column segment where model replaced tab with newline recovers per-cell boxes.
        let kvRow = ScreenTextSegment(
            text: "Status\tActive",
            box: CGRect(x: 20, y: 20, width: 320, height: 24),
            lineHeight: 24,
            cells: [
                ScreenTextCell(text: "Status", box: CGRect(x: 20, y: 20, width: 80, height: 24)),
                ScreenTextCell(text: "Active", box: CGRect(x: 240, y: 20, width: 100, height: 24)),
            ]
        )
        let kvDoc = ScreenTextDocument(imageSize: CGSize(width: 400, height: 60), text: kvRow.text, blocks: [
            ScreenTextBlock(kind: .paragraph, box: kvRow.box, segments: [kvRow]),
        ])
        let kvItems = ScreenTextInPlace.align(document: kvDoc, translated: "状态\n已启用")
        XCTAssertEqual(kvItems.count, 2)
        XCTAssertTrue(kvItems.allSatisfy(\.isTableCell))
        XCTAssertEqual(kvItems[0].translatedText, "状态")
        XCTAssertEqual(kvItems[0].box, kvRow.cells[0].box)
        XCTAssertEqual(kvItems[1].translatedText, "已启用")
        XCTAssertEqual(kvItems[1].box, kvRow.cells[1].box)
    }

    // MARK: - 10. Fast translation core: Apple batching, SSE parsing, parallel chunking, engine config

    func testFastTranslateCoreBatchSSEChunkingAndEngineConfig() {
        // 1. Language mapping & resolution
        XCTAssertEqual(ScreenTextFastCore.appleLanguageIdentifier(for: "zh"), "zh-Hans")
        XCTAssertEqual(ScreenTextFastCore.appleLanguageIdentifier(for: "zh-Hant"), "zh-Hant")
        XCTAssertEqual(ScreenTextFastCore.appleLanguageIdentifier(for: "en|keep"), "en")

        let autoEn = ScreenTextFastCore.resolveLanguagePair(request: "auto:zh|en", detected: "en")
        XCTAssertEqual(autoEn?.source, "en")
        XCTAssertEqual(autoEn?.target, "zh")
        let autoZh = ScreenTextFastCore.resolveLanguagePair(request: "auto:zh|en", detected: "zh")
        XCTAssertEqual(autoZh?.source, "zh")
        XCTAssertEqual(autoZh?.target, "en")
        let fixedJa = ScreenTextFastCore.resolveLanguagePair(request: "ja|keep", detected: "en")
        XCTAssertEqual(fixedJa?.source, "en")
        XCTAssertEqual(fixedJa?.target, "ja")

        // 2. Apple batch plan skips pure numbers/URLs/code syntax, preserves list markers & table tabs, translates comments
        let doc = ScreenTextDocument(
            imageSize: CGSize(width: 500, height: 300),
            text: "Hello world\n\n- Check status\n  - Nested note\n\nPlan\t$19\tActive\n\nlet x = foo(bar)\n// Save changes",
            blocks: [
                ScreenTextBlock(kind: .paragraph, box: CGRect(x: 0, y: 0, width: 200, height: 24),
                                segments: [ScreenTextSegment(text: "Hello world", box: CGRect(x: 0, y: 0, width: 200, height: 24), lineHeight: 24)]),
                ScreenTextBlock(kind: .list, box: CGRect(x: 0, y: 40, width: 250, height: 60),
                                segments: [
                                    ScreenTextSegment(text: "- Check status", box: CGRect(x: 0, y: 40, width: 200, height: 24), lineHeight: 24),
                                    ScreenTextSegment(text: "  - Nested note", box: CGRect(x: 20, y: 70, width: 200, height: 24), lineHeight: 24, syntheticIndentSpaces: 2),
                                ]),
                ScreenTextBlock(kind: .table, box: CGRect(x: 0, y: 120, width: 400, height: 24),
                                segments: [ScreenTextSegment(text: "Plan\t$19\tActive", box: CGRect(x: 0, y: 120, width: 400, height: 24), lineHeight: 24, cells: [
                                    ScreenTextCell(text: "Plan", box: CGRect(x: 0, y: 120, width: 80, height: 24)),
                                    ScreenTextCell(text: "$19", box: CGRect(x: 160, y: 120, width: 60, height: 24)),
                                    ScreenTextCell(text: "Active", box: CGRect(x: 280, y: 120, width: 80, height: 24)),
                                ])]),
                ScreenTextBlock(kind: .preformatted, box: CGRect(x: 0, y: 170, width: 300, height: 55),
                                segments: [
                                    ScreenTextSegment(text: "let x = foo(bar)", box: CGRect(x: 0, y: 170, width: 200, height: 22), lineHeight: 22, monospaced: true),
                                    ScreenTextSegment(text: "// Save changes", box: CGRect(x: 0, y: 200, width: 200, height: 22), lineHeight: 22, monospaced: true),
                                ]),
            ]
        )
        let plan = ScreenTextFastCore.appleBatchPlan(for: doc)
        // Units: "Hello world", "Check status", "Nested note", "Plan", "Active", "Save changes" (skips "$19" and "let x = foo(bar)")
        XCTAssertEqual(plan.units.map(\.text), ["Hello world", "Check status", "Nested note", "Plan", "Active", "Save changes"])
        let mockTrans: [String: String] = [
            plan.units[0].id: "你好世界",
            plan.units[1].id: "检查状态",
            plan.units[2].id: "嵌套备注",
            plan.units[3].id: "方案",
            plan.units[4].id: "已启用",
            plan.units[5].id: "保存更改",
        ]
        XCTAssertEqual(plan.reassemble(with: mockTrans),
                       "你好世界\n\n- 检查状态\n  - 嵌套备注\n\n方案\t$19\t已启用\n\nlet x = foo(bar)\n// 保存更改")

        // 3. Parallel block chunking
        let bigBlocks = (0..<6).map { i in
            let s = String(repeating: "Word\(i) ", count: 15)
            return ScreenTextBlock(kind: .paragraph, box: CGRect(x: 0, y: CGFloat(i * 40), width: 400, height: 30),
                                   segments: [ScreenTextSegment(text: s, box: CGRect(x: 0, y: CGFloat(i * 40), width: 400, height: 30), lineHeight: 24)])
        }
        let bigDoc = ScreenTextDocument(imageSize: CGSize(width: 400, height: 300), text: bigBlocks.map(\.text).joined(separator: "\n\n"), blocks: bigBlocks)
        let chunks = ScreenTextFastCore.parallelBlockChunks(for: bigDoc, maxChunks: 4)
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertLessThanOrEqual(chunks.count, 4)
        XCTAssertEqual(chunks.flatMap { Array($0) }, Array(0..<6))

        // 4. Cloud request builder & SSE parsers
        let dsEndpoint = ScreenTextFastCore.CloudEndpoint(payload: [
            "base_url": "https://api.deepseek.com", "model": "deepseek-flash", "key": "test-key", "protocol": "openai",
        ])!
        let dsBody = ScreenTextFastCore.cloudRequestBody(endpoint: dsEndpoint, text: "Hello", target: "zh", stream: true)
        XCTAssertEqual(dsBody["stream"] as? Bool, true)
        XCTAssertEqual((dsBody["thinking"] as? [String: String])?["type"], "disabled")

        let dashEndpoint = ScreenTextFastCore.CloudEndpoint(payload: [
            "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1", "model": "deepseek-v4.1-flash", "key": "test-key", "protocol": "openai",
        ])!
        let dashBody = ScreenTextFastCore.cloudRequestBody(endpoint: dashEndpoint, text: "Hello", target: "zh", stream: true)
        XCTAssertEqual(dashBody["enable_thinking"] as? Bool, false)

        XCTAssertEqual(ScreenTextFastCore.parseOpenAISSELine(#"data: {"choices":[{"delta":{"content":"你好"}}]}"#), "你好")
        XCTAssertNil(ScreenTextFastCore.parseOpenAISSELine("data: [DONE]"))
        XCTAssertEqual(ScreenTextFastCore.parseAnthropicSSELine(#"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"世界"}}"#), "世界")
        XCTAssertEqual(ScreenTextFastCore.cleanModelOutput("<think>internal</think>\n你好世界"), "你好世界")

        // 5. ScreenTranslateConfig.engine serialization + SettingsCatalog search
        var cfg = ScreenTranslateConfig()
        XCTAssertEqual(cfg.engine, .model)
        XCTAssertNil(cfg.json["engine"])
        cfg.engine = .apple
        XCTAssertEqual(cfg.json["engine"] as? String, "apple")
        XCTAssertEqual(ScreenTranslateConfig(json: cfg.json).engine, .apple)

        defer { Loc.setting = nil }
        Loc.setting = "en"
        XCTAssertTrue(SettingsCatalog.search("Apple Translation", off: []).contains { $0.entry.id == "screentext.translate_engine" })
        Loc.setting = "zh-Hans"
        XCTAssertTrue(SettingsCatalog.search("系统翻译", off: []).contains { $0.entry.id == "screentext.translate_engine" })
    }
}
