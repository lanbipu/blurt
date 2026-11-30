// Minimalist in-place translation overlay for ⌥T (AGIHunt/blurt#108):
// renders translated text directly over the user's selected area in two phases:
//   1. Loading: frozen original crop + subtle 1.5 pt breathing brand border (Esc or click outside cancels).
//   2. Result:  original crop underneath (keeping icons, borders, table gridlines and unchanged code sharp)
//               + per-patch sampled-color cover & adaptive-size reflowed translation.
// Zero buttons, zero toolbars, never touches the clipboard or ScreenTextHistory, never auto-dismisses;
// closes on Esc, clicking outside the selection, a new capture, Space/display change, or app quit.
import AppKit
import BlurtCore
import Carbon.HIToolbox

final class ScreenTextOverlay {
    static let shared = ScreenTextOverlay()

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private var panel: NSPanel?
    private let view = ScreenTextOverlayView()
    private(set) var shown = false
    private var loading = false
    private var token = 0
    private var onCancel: (() -> Void)?
    private var escHeld = false
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var spaceObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    private init() {}

    deinit {
        removeMonitors()
        holdEsc(false)
    }

    /// True if the overlay is still open for the session identified by `token`.
    func isActive(token t: Int) -> Bool { shown && token == t }

    /// Phase 1: immediately freeze the selection in place with a subtle loading rim while `polish.py` translates.
    /// Returns a session token; `onCancel` runs if the user dismisses before results arrive (Esc / click outside / new capture).
    @discardableResult
    func showLoading(frame: NSRect, image: CGImage, onCancel: @escaping () -> Void) -> Int {
        if shown { close(why: "replaced", notifyCancel: loading) }
        ScreenTextCard.shared.close(why: "overlay")

        token += 1
        let myToken = token
        shown = true
        loading = true
        self.onCancel = onCancel

        let p = ensurePanel()
        p.setFrame(frame, display: false)
        view.frame = NSRect(origin: .zero, size: frame.size)
        view.showLoading(image: image)
        // Cancel any in-flight close fade-out animation before showing the panel again.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            p.animator().alphaValue = 1
        }
        p.alphaValue = 1
        p.orderFrontRegardless()
        island.orderFront()

        holdEsc(true)
        installMonitors()
        emit(["event": "translate_overlay_loading", "frame": frameDump])
        return myToken
    }

    /// Phase 2: transition smoothly from the loading border to the in-place translated patches.
    func showResult(token t: Int, patches: [ScreenTextPatch], imageSize: CGSize) {
        guard shown, token == t, let p = panel else { return }
        loading = false
        onCancel = nil
        view.showResult(patches: patches, imageSize: imageSize)
        p.orderFrontRegardless()
        island.orderFront()
        emit(["event": "translate_overlay_shown", "patches": patches.count,
              "unchanged": patches.filter(\.unchanged).count, "frame": frameDump])
    }

    /// Closes the overlay (`why`: esc | click_outside | new_capture | replaced | interrupted | space_changed | screen_changed | failed | already | no_model | quit | test).
    /// When `token` is provided, only closes if that session is still the active overlay (prevents stale flights from closing a newer overlay).
    func close(why: String, notifyCancel: Bool = false, token expectedToken: Int? = nil) {
        guard shown else { return }
        if let expectedToken = expectedToken, token != expectedToken { return }
        let wasLoading = loading
        let cancelHandler = onCancel
        shown = false
        loading = false
        onCancel = nil
        token += 1
        let closeToken = token

        holdEsc(false)
        removeMonitors()
        view.stopLoadingAnimation()
        emit(["event": "translate_overlay_closed", "why": why, "was_loading": wasLoading])

        if notifyCancel && wasLoading { cancelHandler?() }

        guard let p = panel else { return }
        let instant = ["new_capture", "replaced", "interrupted", "quit", "space_changed", "screen_changed"].contains(why) || reduceMotion
        if instant {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                p.animator().alphaValue = 0
            }
            p.orderOut(nil)
            view.clear()
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.09
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, self.token == closeToken else { return }
            p.orderOut(nil)
            self.view.clear()
        })
    }

    // MARK: - Panel & Event Monitors

    private func ensurePanel() -> NSPanel {
        if let p = panel { return p }
        let p = Panel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = false
        p.becomesKeyOnlyIfNeeded = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.sharingType = chromeSharing
        p.animationBehavior = .none
        p.setAccessibilityTitle(Loc.t("capture.text.overlay.ax", table: "Capture"))
        p.contentView = view
        panel = p
        return p
    }

    private func holdEsc(_ on: Bool) {
        guard on != escHeld else { return }
        if on {
            escHeld = registerHotkey(.translateEsc, key: kVK_Escape, mods: 0) == noErr
        } else {
            escHeld = false
            unregisterHotkey(.translateEsc)
        }
    }

    private func installMonitors() {
        removeMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.handleMouseDown()
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleMouseDown()
            return event
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.close(why: "space_changed", notifyCancel: true)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.close(why: "screen_changed", notifyCancel: true)
        }
    }

    private func removeMonitors() {
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
        if let m = localMouseMonitor { NSEvent.removeMonitor(m); localMouseMonitor = nil }
        if let o = spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); spaceObserver = nil }
        if let o = screenObserver { NotificationCenter.default.removeObserver(o); screenObserver = nil }
    }

    private func handleMouseDown() {
        guard shown, let p = panel else { return }
        if !p.frame.contains(NSEvent.mouseLocation) {
            close(why: "click_outside", notifyCancel: true)
        }
    }

    private var frameDump: [Double] {
        guard let p = panel else { return [] }
        let r = toCG(p.frame)
        return [r.minX, r.minY, r.width, r.height].map { Double($0) }
    }
}

// MARK: - Overlay Views & Typography Fitting

/// Topmost non-hit-testing view hosting the subtle loading/result border so edge-touching patches never paint over the rim.
private final class OverlayBorderView: NSView {
    let borderLayer = CAShapeLayer()
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        borderLayer.fillColor = nil
        borderLayer.lineWidth = 1.5
        borderLayer.strokeColor = BrandColor.Island.selection.cgColor
        borderLayer.opacity = 0
        layer?.addSublayer(borderLayer)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        updatePath()
    }

    func updatePath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let inset = borderLayer.lineWidth / 2
        borderLayer.frame = bounds
        borderLayer.path = CGPath(rect: bounds.insetBy(dx: inset, dy: inset), transform: nil)
        CATransaction.commit()
    }
}

private final class ScreenTextOverlayView: NSView {
    private var baseImage: CGImage?
    private let patchesView = ScreenTextPatchesView()
    private let borderView = OverlayBorderView()
    private var borderLayer: CAShapeLayer { borderView.borderLayer }
    private var isLoadingState = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true

        patchesView.wantsLayer = true
        patchesView.isHidden = true
        addSubview(patchesView)

        addSubview(borderView)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        patchesView.frame = bounds
        borderView.frame = bounds
        borderView.updatePath()
    }

    func showLoading(image: CGImage) {
        baseImage = image
        isLoadingState = true
        patchesView.clear()
        patchesView.isHidden = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            patchesView.animator().alphaValue = 0
        }
        patchesView.alphaValue = 0
        borderView.frame = bounds
        borderLayer.lineWidth = 1.5
        borderLayer.strokeColor = BrandColor.Island.selection.cgColor
        borderView.updatePath()
        borderLayer.removeAllAnimations()
        if reduceMotion {
            borderLayer.opacity = 0.78
        } else {
            borderLayer.opacity = 0.85
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.32
            pulse.toValue = 0.90
            pulse.duration = 0.95
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            borderLayer.add(pulse, forKey: "loadingPulse")
        }
        needsDisplay = true
    }

    func showResult(patches: [ScreenTextPatch], imageSize: CGSize) {
        isLoadingState = false
        borderLayer.removeAllAnimations()
        borderLayer.lineWidth = 1.0
        borderLayer.strokeColor = BrandColor.Island.selection.withAlphaComponent(0.24).cgColor
        borderLayer.opacity = 1
        borderView.frame = bounds
        borderView.updatePath()

        patchesView.frame = bounds
        patchesView.set(patches: patches, imageSize: imageSize)
        patchesView.isHidden = false
        patchesView.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduceMotion ? 0.05 : 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            patchesView.animator().alphaValue = 1
        }
        needsDisplay = true
    }

    func stopLoadingAnimation() {
        borderLayer.removeAllAnimations()
    }

    func clear() {
        baseImage = nil
        isLoadingState = false
        borderLayer.removeAllAnimations()
        borderLayer.opacity = 0
        patchesView.clear()
        patchesView.isHidden = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let img = baseImage, let ctx = NSGraphicsContext.current?.cgContext else { return }
        // `isFlipped == true`: flip CTM back so CGContext.draw renders the screenshot right-side-up.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(img, in: bounds)
        ctx.restoreGState()
    }
}

/// Renders the translated patches above the original screenshot.
private final class ScreenTextPatchesView: NSView {
    private struct RenderedPatch {
        let fillRect: CGRect
        let drawRect: CGRect
        let storage: NSTextStorage
        let layoutManager: NSLayoutManager
        let textContainer: NSTextContainer
        let colors: SampledColors
    }

    private var rendered: [RenderedPatch] = []
    private var sourcePatches: [ScreenTextPatch] = []
    private var imageSize: CGSize = .zero

    override var isFlipped: Bool { true }

    func set(patches: [ScreenTextPatch], imageSize: CGSize) {
        self.sourcePatches = patches
        self.imageSize = imageSize
        rebuildLayout()
        needsDisplay = true
    }

    func clear() {
        sourcePatches = []
        rendered = []
        imageSize = .zero
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed && !sourcePatches.isEmpty {
            rebuildLayout()
            needsDisplay = true
        }
    }

    private func rebuildLayout() {
        guard bounds.width > 0, bounds.height > 0, imageSize.width > 0, imageSize.height > 0 else {
            rendered = []
            return
        }
        let sx = bounds.width / imageSize.width
        let sy = bounds.height / imageSize.height

        // Core point rects of all patches (including unchanged ones) so background erasures never clip a neighbor.
        let coreRects: [CGRect] = sourcePatches.map {
            ScreenTextInPlace.pixelToPoint($0.box, imageSize: imageSize, overlaySize: bounds.size)
        }

        var out: [RenderedPatch] = []
        out.reserveCapacity(sourcePatches.count)

        for (idx, patch) in sourcePatches.enumerated() {
            // Unchanged code / number / identifier lines keep their sharp original pixels.
            guard !patch.unchanged else { continue }
            let text = patch.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let origRect = coreRects[idx]
            let availRect = ScreenTextInPlace.pixelToPoint(patch.availableBox, imageSize: imageSize, overlaySize: bounds.size)
                .intersection(bounds)
            guard availRect.width >= 4, availRect.height >= 4 else { continue }

            let lineHeightPt = max(9, patch.lineHeight * sy)
            let baseSize = min(64, max(10, lineHeightPt * 0.82))
            let firstIndentPt = (!patch.isTableCell && !patch.monospaced && patch.firstLineIndent > 2)
                ? min(availRect.width * 0.35, patch.firstLineIndent * sx) : 0
            let hangIndentPt = (patch.kind == .list && patch.hangingIndent > 2)
                ? min(availRect.width * 0.35, patch.hangingIndent * sx) : 0
            let fgColor = NSColor(srgbRed: patch.colors.foreground.r, green: patch.colors.foreground.g,
                                  blue: patch.colors.foreground.b, alpha: 1)

            let fit = fitText(text, origRect: origRect, availRect: availRect, baseSize: baseSize,
                              monospaced: patch.monospaced, singleLineHint: patch.isSingleLineHint,
                              firstIndent: firstIndentPt, hangIndent: hangIndentPt, color: fgColor)

            // Compute safe vertical padding for erasing original glyph ascenders/descenders without hitting neighbors.
            var padTop: CGFloat = 1.5
            var padBottom: CGFloat = 1.5
            var padLeft: CGFloat = 2.0
            var padRight: CGFloat = 2.0
            for (j, other) in coreRects.enumerated() where j != idx {
                let overlapX = other.minX < origRect.maxX + 2 && other.maxX > origRect.minX - 2
                if overlapX {
                    if other.maxY <= origRect.minY + 1 {
                        padTop = min(padTop, max(0, (origRect.minY - other.maxY) * 0.45))
                    } else if other.minY >= origRect.maxY - 1 {
                        padBottom = min(padBottom, max(0, (other.minY - origRect.maxY) * 0.45))
                    }
                }
                let overlapY = other.minY < origRect.maxY + 1 && other.maxY > origRect.minY - 1
                if overlapY {
                    if other.maxX <= origRect.minX + 1 {
                        padLeft = min(padLeft, max(0, (origRect.minX - other.maxX) * 0.45))
                    } else if other.minX >= origRect.maxX - 1 {
                        padRight = min(padRight, max(0, (other.minX - origRect.maxX) * 0.45))
                    }
                }
            }

            let eraseRect = CGRect(
                x: max(bounds.minX, origRect.minX - padLeft),
                y: max(bounds.minY, origRect.minY - padTop),
                width: min(bounds.maxX, origRect.maxX + padRight) - max(bounds.minX, origRect.minX - padLeft),
                height: min(bounds.maxY, origRect.maxY + padBottom) - max(bounds.minY, origRect.minY - padTop)
            )

            let textBacking = CGRect(
                x: max(bounds.minX, fit.drawRect.minX - min(padLeft, 1.5)),
                y: max(bounds.minY, fit.drawRect.minY - min(padTop, 1.0)),
                width: min(bounds.maxX, fit.drawRect.minX + fit.usedSize.width + min(padRight, 2.0))
                    - max(bounds.minX, fit.drawRect.minX - min(padLeft, 1.5)),
                height: min(bounds.maxY, fit.drawRect.minY + fit.usedSize.height + min(padBottom, 1.5))
                    - max(bounds.minY, fit.drawRect.minY - min(padTop, 1.0))
            )

            // Clamp union strictly against availRect's outer edge (keeping table gridlines and neighbor gutters intact).
            let maxFillX = min(bounds.maxX, max(origRect.maxX + padRight, availRect.maxX))
            let maxFillY = min(bounds.maxY, max(origRect.maxY + padBottom, availRect.maxY))
            let rawFill = eraseRect.union(textBacking)
            let clampedX0 = max(bounds.minX, rawFill.minX)
            let clampedY0 = max(bounds.minY, rawFill.minY)
            let fillRect = CGRect(
                x: clampedX0,
                y: clampedY0,
                width: max(1, min(maxFillX, rawFill.maxX) - clampedX0),
                height: max(1, min(maxFillY, rawFill.maxY) - clampedY0)
            )

            out.append(RenderedPatch(fillRect: fillRect, drawRect: fit.drawRect, storage: fit.storage,
                                     layoutManager: fit.layoutManager, textContainer: fit.textContainer,
                                     colors: patch.colors))
        }
        rendered = out
    }

    private struct FittedText {
        let storage: NSTextStorage
        let layoutManager: NSLayoutManager
        let textContainer: NSTextContainer
        let drawRect: CGRect
        let usedSize: CGSize
    }

    private func fitText(_ text: String, origRect: CGRect, availRect: CGRect, baseSize: CGFloat,
                         monospaced: Bool, singleLineHint: Bool, firstIndent: CGFloat, hangIndent: CGFloat,
                         color: NSColor) -> FittedText {
        let minReadable = min(baseSize, max(10, baseSize * 0.72))
        let emergencyMin = min(minReadable, 9)
        let origAllowanceH = origRect.height + max(2.5, baseSize * 0.22)
        let availW = max(12, availRect.width)
        let availH = max(origRect.height, availRect.height)

        func measure(size: CGFloat, lineSpacingRatio: CGFloat, width: CGFloat, maxHeight: CGFloat,
                     truncate: Bool) -> FittedText {
            let font: NSFont = monospaced
                ? .monospacedSystemFont(ofSize: size, weight: .regular)
                : .systemFont(ofSize: size, weight: .regular)
            let style = NSMutableParagraphStyle()
            // Keep paragraph wrapping enabled; truncation is controlled on NSTextContainer so multi-line text wraps
            // before ellipsizing only the final visible line.
            style.lineBreakMode = .byWordWrapping
            style.lineSpacing = max(0, size * lineSpacingRatio)
            style.firstLineHeadIndent = firstIndent
            style.headIndent = hangIndent

            let attr = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: style,
            ])
            let storage = NSTextStorage(attributedString: attr)
            let lm = NSLayoutManager()
            let tc = NSTextContainer(size: NSSize(width: width, height: maxHeight))
            tc.lineFragmentPadding = 0
            tc.lineBreakMode = truncate ? .byTruncatingTail : .byWordWrapping
            lm.addTextContainer(tc)
            storage.addLayoutManager(lm)
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc).size
            return FittedText(storage: storage, layoutManager: lm, textContainer: tc,
                              drawRect: CGRect(x: origRect.minX, y: origRect.minY, width: width, height: min(maxHeight, used.height + 1)),
                              usedSize: used)
        }

        func position(_ f: FittedText, centerVertically: Bool) -> FittedText {
            let y: CGFloat
            if centerVertically && f.usedSize.height < origRect.height {
                y = origRect.minY + (origRect.height - f.usedSize.height) / 2
            } else {
                y = origRect.minY
            }
            let h = min(availH, max(f.usedSize.height + 1, origRect.height))
            return FittedText(storage: f.storage, layoutManager: f.layoutManager, textContainer: f.textContainer,
                              drawRect: CGRect(x: origRect.minX, y: y, width: f.drawRect.width, height: h),
                              usedSize: f.usedSize)
        }

        let scales: [CGFloat] = [1.0, 0.94, 0.88, 0.82, 0.76, 0.72]

        // Single-line cells and code lines: try staying on one crisp baseline first.
        if singleLineHint && !text.contains("\n") {
            for factor in scales {
                let sz = max(minReadable, baseSize * factor)
                let single = measure(size: sz, lineSpacingRatio: 0.08, width: .greatestFiniteMagnitude,
                                     maxHeight: .greatestFiniteMagnitude, truncate: false)
                if single.usedSize.width <= availW && single.usedSize.height <= origAllowanceH {
                    return position(single, centerVertically: true)
                }
            }
        }

        // Phase 1: fit within the original segment height at readable font sizes.
        for (i, factor) in scales.enumerated() {
            let sz = max(minReadable, baseSize * factor)
            let spacing: CGFloat = i == 0 ? 0.14 : 0.08
            let cand = measure(size: sz, lineSpacingRatio: spacing, width: availW,
                               maxHeight: .greatestFiniteMagnitude, truncate: false)
            if cand.usedSize.height <= origAllowanceH {
                return position(cand, centerVertically: singleLineHint && cand.usedSize.height <= origRect.height)
            }
        }

        // Phase 2: smoothly use available empty space below (never invading the next block).
        if availH > origAllowanceH + 2 {
            for factor in scales {
                let sz = max(minReadable, baseSize * factor)
                let cand = measure(size: sz, lineSpacingRatio: 0.08, width: availW,
                                   maxHeight: .greatestFiniteMagnitude, truncate: false)
                if cand.usedSize.height <= availH {
                    return position(cand, centerVertically: false)
                }
            }
        }

        // Phase 3: dense expansion fallback down to emergency floor, then clean tail truncation inside availH.
        for factor in [0.66, 0.60] as [CGFloat] {
            let sz = max(emergencyMin, baseSize * factor)
            let cand = measure(size: sz, lineSpacingRatio: 0.05, width: availW,
                               maxHeight: .greatestFiniteMagnitude, truncate: false)
            if cand.usedSize.height <= availH {
                return position(cand, centerVertically: false)
            }
        }
        let clipped = measure(size: emergencyMin, lineSpacingRatio: 0.04, width: availW,
                              maxHeight: availH, truncate: true)
        return position(clipped, centerVertically: false)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        for item in rendered {
            guard item.fillRect.intersects(dirtyRect) else { continue }
            let bgColor = NSColor(srgbRed: item.colors.background.r, green: item.colors.background.g,
                                  blue: item.colors.background.b,
                                  alpha: item.colors.isComplexBackground ? 0.94 : 1.0)
            let radius: CGFloat = item.colors.isComplexBackground ? 4.0 : 1.5
            let path = NSBezierPath(roundedRect: item.fillRect, xRadius: radius, yRadius: radius)
            bgColor.setFill()
            path.fill()

            ctx.saveGState()
            path.addClip()
            let range = item.layoutManager.glyphRange(for: item.textContainer)
            item.layoutManager.drawGlyphs(forGlyphRange: range, at: item.drawRect.origin)
            ctx.restoreGState()
        }
    }
}
