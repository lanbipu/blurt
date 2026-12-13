// In-place translation overlay for ⌥T (AGIHunt/blurt#108):
// hands off seamlessly from TextDragPicker with the exact same selection frame, 10 % selection tint and 2 pt brand
// border (zero disappear / zero flash):
//   1. Loading: frozen original crop + identical 10 % selection wash & 2 pt brand rim + centered "Translating…" pill.
//   2. Result:  loading wash & pill clear smoothly to reveal translated text in the exact same frame, plus a compact
//               docked CaptureGlass toolbar outside the selection (StripDock) offering:
//               - Translation (in-place) / Original (1-click toggle, or hold ⌥ to peek) / Compare (interleaved original
//                 above + translation below, line by line, inside the exact unchanged selection frame)
//               - Copy translation (writes to clipboard ONLY when clicked; never automatically)
//               - Close (×)
// Never automatically modifies the clipboard or ScreenTextHistory, never auto-dismisses;
// closes on Esc, clicking outside the overlay & toolbar, Close button, a new capture, Space/display change, or app quit.
import AppKit
import BlurtCore
import Carbon.HIToolbox

final class ScreenTextOverlay {
    static let shared = ScreenTextOverlay()

    /// 2 pt outer border sits strictly outside `selectionFrame` — matching `TextDragView.draw`'s `r.insetBy(dx: -1, dy: -1)`
    /// with `lineWidth = 2` pixel-for-pixel so the handoff from drag to loading has zero jump.
    static let borderPad: CGFloat = 2

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        /// Never let macOS shove the borderless overlay out of the menu bar / Dock / full-screen top area.
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private var panel: NSPanel?
    private let view = ScreenTextOverlayView()
    private var toolbarPanel: NSPanel?
    private var toolbarView = ScreenTextOverlayToolbarView()

    private(set) var shown = false
    private var loading = false
    private var token = 0
    private var onCancel: (() -> Void)?
    private var escHeld = false
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var spaceObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    private var selectionFrame: NSRect = .zero
    private var baseImage: CGImage?
    private var imageSize: CGSize = .zero
    private var patches: [ScreenTextPatch] = []
    private var bilingualPairs: [ScreenTextBilingualPair] = []
    private var translatedText = ""
    private(set) var mode: ScreenTextOverlayMode = .translated
    private var optionPeeking = false

    private var effectiveMode: ScreenTextOverlayMode {
        (mode != .original && optionPeeking) ? .original : mode
    }

    private init() {
        wireToolbarCallbacks(toolbarView)
    }

    private func wireToolbarCallbacks(_ tv: ScreenTextOverlayToolbarView) {
        tv.onSelectMode = { [weak self] target in
            self?.handleToolbarModeClick(target)
        }
        tv.onCopy = { [weak self] in
            self?.copyTranslation()
        }
        tv.onClose = { [weak self] in
            self?.close(why: "close_button", notifyCancel: true)
        }
    }

    private func rebuildToolbarView() {
        let tv = ScreenTextOverlayToolbarView()
        wireToolbarCallbacks(tv)
        toolbarView = tv
        toolbarPanel?.contentView = tv
    }

    deinit {
        removeMonitors()
        holdEsc(false)
    }

    /// True if the overlay is still open for the session identified by `token`.
    func isActive(token t: Int) -> Bool { shown && token == t }

    /// Phase 1: seamlessly keep the user's exact selection box on screen with its 10 % tint, 2 pt brand border,
    /// and a centered "Translating…" indicator while OCR + `polish.py` run.
    @discardableResult
    func showLoading(frame: NSRect, image: CGImage, onCancel: @escaping () -> Void) -> Int {
        if shown { close(why: "replaced", notifyCancel: loading) }
        ScreenTextCard.shared.close(why: "overlay")

        token += 1
        let myToken = token
        shown = true
        loading = true
        self.onCancel = onCancel
        selectionFrame = frame
        baseImage = image
        imageSize = CGSize(width: image.width, height: image.height)
        patches = []
        bilingualPairs = []
        translatedText = ""
        mode = .translated
        optionPeeking = false

        hideToolbar(instant: true)

        let outerFrame = frame.insetBy(dx: -Self.borderPad, dy: -Self.borderPad)
        let p = ensurePanel()
        p.setAccessibilityTitle(Loc.t("capture.text.overlay.ax", table: "Capture"))
        p.hasShadow = false
        p.setFrame(outerFrame, display: false)
        view.frame = NSRect(origin: .zero, size: outerFrame.size)
        view.showLoading(image: image, status: Loc.t("capture.text.translating", table: "Capture"))
        // Lay out and render synchronously BEFORE TextDragPicker orders out so the handoff has zero blank frame.
        view.layoutSubtreeIfNeeded()
        // Cancel any in-flight close fade-out animation before showing the panel again.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            p.animator().alphaValue = 1
        }
        p.alphaValue = 1
        p.displayIfNeeded()
        p.orderFrontRegardless()
        CATransaction.flush()
        island.orderFront()

        holdEsc(true)
        installMonitors()
        emit(["event": "translate_overlay_loading", "frame": frameDump])
        return myToken
    }

    /// Upgrades the cancel callback of an already-visible preloaded loading frame (handed off from `TextDragPicker`).
    @discardableResult
    func attachCancelHandler(token t: Int, onCancel: @escaping () -> Void) -> Bool {
        guard shown, loading, token == t else { return false }
        self.onCancel = onCancel
        return true
    }

    /// Updates the centered loading status text (e.g. "Still translating…" after 12 s on a cold model).
    func setLoadingText(_ text: String, token t: Int) {
        guard shown, loading, token == t else { return }
        view.setLoadingText(text)
    }

    /// Progressive streaming / parallel-block update while translation is still running:
    /// immediately renders finished blocks/lines in place so the user starts reading within ~350–600 ms.
    func showPartialResult(token t: Int, patches: [ScreenTextPatch], imageSize: CGSize) {
        guard shown, loading, token == t, !patches.isEmpty, let p = panel else { return }
        view.showPartialResult(patches: patches, imageSize: imageSize)
        p.orderFrontRegardless()
    }

    /// Phase 2: fade away the loading wash & centered indicator to reveal the translated text directly inside the
    /// exact same selection frame, and show the compact docked toolbar outside it.
    func showResult(token t: Int, patches: [ScreenTextPatch], bilingualPairs: [ScreenTextBilingualPair] = [],
                    imageSize: CGSize, translatedText: String = "") {
        guard shown, token == t, let p = panel else { return }
        loading = false
        onCancel = nil
        self.patches = patches
        self.imageSize = imageSize
        let cleanText = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.translatedText = cleanText.isEmpty
            ? patches.map(\.translatedText).joined(separator: "\n")
            : cleanText
        if !bilingualPairs.isEmpty {
            self.bilingualPairs = bilingualPairs
        } else {
            self.bilingualPairs = patches.map {
                ScreenTextBilingualPair(kind: $0.kind, original: $0.sourceText, translation: $0.translatedText,
                                        monospaced: $0.monospaced, unchanged: $0.unchanged, lineHeight: $0.lineHeight)
            }
        }
        mode = .translated
        optionPeeking = false

        p.hasShadow = false
        view.showResult(patches: patches, imageSize: imageSize)
        p.orderFrontRegardless()

        showToolbar(around: p.frame, activeMode: .translated)
        island.orderFront()
        emit(["event": "translate_overlay_shown", "patches": patches.count,
              "unchanged": patches.filter(\.unchanged).count, "frame": frameDump])
    }

    /// Switches between `.translated`, `.original`, and `.compare` (line-by-line original above / translation below)
    /// — always keeping the exact user-selected frame completely unchanged.
    func setMode(_ newMode: ScreenTextOverlayMode) {
        guard shown, !loading, let p = panel else { return }
        let wasPeeking = optionPeeking
        optionPeeking = false
        guard mode != newMode || wasPeeking else { return }
        mode = newMode

        switch newMode {
        case .translated:
            view.setInPlaceMode(showOriginal: false)
        case .original:
            view.setInPlaceMode(showOriginal: true)
        case .compare:
            let colors = dominantSurfaceColors()
            let sy = imageSize.height > 0 ? selectionFrame.height / imageSize.height : 0.5
            let bottomInset = toolbarOverlapBottomInset()
            view.showBilingualCompare(pairs: bilingualPairs, surfaceColors: colors, pixelToPointY: sy, bottomInset: bottomInset)
        }
        p.orderFrontRegardless()
        toolbarPanel?.orderFrontRegardless()
        toolbarView.setActiveMode(newMode)
        island.orderFront()
        emit(["event": "translate_overlay_mode", "mode": newMode.rawValue, "frame": frameDump])
    }

    /// Re-claims plain Esc if another Blurt flow held Esc transiently when the overlay opened and just released it.
    func reclaimEscIfNeeded() {
        guard shown, !escHeld else { return }
        holdEsc(true)
    }

    /// Copies the complete translated text to the clipboard ONLY on explicit user click; does not close the overlay.
    func copyTranslation() {
        guard shown, !loading, !translatedText.isEmpty else { return }
        let pb = ScreenTextCopy.pasteboard
        pb.clearContents()
        pb.setString(translatedText, forType: .string)
        toolbarView.showCopied()
        emit(["event": "translate_overlay_copied", "chars": translatedText.count])
    }

    /// Closes the overlay (`why`: esc | click_outside | close_button | new_capture | replaced | interrupted | space_changed | screen_changed | no_text | failed | already | no_model | quit | test).
    /// When `token` is provided, only closes if that session is still the active overlay (prevents stale flights from closing a newer overlay).
    func close(why: String, notifyCancel: Bool = false, token expectedToken: Int? = nil) {
        guard shown else { return }
        if let expectedToken = expectedToken, token != expectedToken { return }
        let wasLoading = loading
        let cancelHandler = onCancel
        shown = false
        loading = false
        onCancel = nil
        optionPeeking = false
        mode = .translated
        token += 1
        let closeToken = token

        holdEsc(false)
        removeMonitors()
        emit(["event": "translate_overlay_closed", "why": why, "was_loading": wasLoading])

        if notifyCancel && wasLoading { cancelHandler?() }

        let instant = ["new_capture", "replaced", "interrupted", "quit", "space_changed", "screen_changed"].contains(why) || reduceMotion
        hideToolbar(instant: instant, closeToken: closeToken)

        guard let p = panel else { return }
        if instant {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                p.animator().alphaValue = 0
            }
            p.orderOut(nil)
            view.clear()
            baseImage = nil
            patches = []
            bilingualPairs = []
            translatedText = ""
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
            self.baseImage = nil
            self.patches = []
            self.bilingualPairs = []
            self.translatedText = ""
        })
    }

    // MARK: - Toolbar Actions & Helpers

    private func handleToolbarModeClick(_ clicked: ScreenTextOverlayMode) {
        // Clicking Original or Compare while already in that mode (and not peeking) toggles smoothly back to Translated.
        if !optionPeeking && clicked == mode && clicked != .translated {
            setMode(.translated)
        } else {
            setMode(clicked)
        }
    }

    /// Dominant background & WCAG-verified foreground colors of the selection (area-weighted median luminance so a
    /// couple of tiny dark badges never override a large page paragraph) so Compare mode blends cleanly with the page.
    private func dominantSurfaceColors() -> SampledColors {
        if !patches.isEmpty {
            let weighted = patches
                .map { (patch: $0, area: max(1, $0.box.width * $0.box.height)) }
                .sorted { $0.patch.colors.background.luminance < $1.patch.colors.background.luminance }
            let halfArea = weighted.reduce(CGFloat(0)) { $0 + $1.area } * 0.5
            var acc: CGFloat = 0
            var chosen = weighted[weighted.count / 2].patch.colors
            for entry in weighted {
                acc += entry.area
                if acc >= halfArea {
                    chosen = entry.patch.colors
                    break
                }
            }
            let fg = ScreenTextPixelBuffer.ensureContrast(ink: chosen.foreground, against: chosen.background, minContrast: 4.5)
            return SampledColors(background: chosen.background, foreground: fg, isComplexBackground: false)
        }
        if let img = baseImage, let buf = ScreenTextPixelBuffer(img) {
            return buf.sampleColors(for: CGRect(origin: .zero, size: CGSize(width: img.width, height: img.height)))
        }
        return SampledColors(background: .white, foreground: .darkInk, isComplexBackground: false)
    }

    /// Extra bottom scroll inset when a near-full-screen selection forces StripDock to dock the toolbar inside its bottom edge.
    private func toolbarOverlapBottomInset() -> CGFloat {
        guard let tp = toolbarPanel, tp.isVisible else { return 0 }
        let barFrame = tp.frame
        guard barFrame.intersects(selectionFrame) else { return 0 }
        return max(0, barFrame.maxY - selectionFrame.minY + 8)
    }

    private func targetScreenVisibleFrame(for rect: NSRect) -> NSRect {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(rect) })
            ?? NSScreen.main
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    // MARK: - Panels & Event Monitors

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

    private func ensureToolbarPanel() -> NSPanel {
        if let tp = toolbarPanel { return tp }
        let size = toolbarView.fittingSize
        let tp = Panel(contentRect: NSRect(origin: .zero, size: size),
                       styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        tp.isFloatingPanel = true
        tp.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        tp.hidesOnDeactivate = false
        tp.isOpaque = false
        tp.backgroundColor = .clear
        tp.hasShadow = true
        tp.ignoresMouseEvents = false
        tp.becomesKeyOnlyIfNeeded = false
        tp.acceptsMouseMovedEvents = true
        tp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        tp.sharingType = chromeSharing
        tp.animationBehavior = .none
        tp.setAccessibilityTitle(Loc.t("capture.text.overlay.toolbar.ax", table: "Capture"))
        tp.contentView = toolbarView
        toolbarPanel = tp
        return tp
    }

    private func showToolbar(around anchor: NSRect, activeMode: ScreenTextOverlayMode) {
        // Recreate toolbar view each session so IslandButton never retains stale hover/pressed highlights
        // and any in-session UI language switch takes effect immediately.
        rebuildToolbarView()
        toolbarView.setActiveMode(activeMode)
        let tp = ensureToolbarPanel()
        tp.setAccessibilityTitle(Loc.t("capture.text.overlay.toolbar.ax", table: "Capture"))
        positionToolbar(around: anchor)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            tp.animator().alphaValue = 0
        }
        tp.alphaValue = 0
        tp.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduceMotion ? 0.05 : 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            tp.animator().alphaValue = 1
        }
    }

    private func positionToolbar(around anchor: NSRect) {
        guard let tp = toolbarPanel else { return }
        let visible = targetScreenVisibleFrame(for: anchor)
        let barSize = toolbarView.barSize
        let barFrame = ScreenTextInPlace.toolbarFrame(toolbarSize: barSize, around: anchor, screenVisibleFrame: visible)
        toolbarView.frame = NSRect(origin: .zero, size: barFrame.size)
        tp.setFrame(barFrame, display: true)
        tp.invalidateShadow()
    }

    private func hideToolbar(instant: Bool, closeToken: Int? = nil) {
        guard let tp = toolbarPanel else { return }
        toolbarView.resetCopyState()
        if instant || !tp.isVisible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                tp.animator().alphaValue = 0
            }
            tp.orderOut(nil)
            return
        }
        let targetToken = closeToken ?? token
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.09
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            tp.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, self.token == targetToken else { return }
            tp.orderOut(nil)
        })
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
        // Hold bare Option (⌥) while in Translated mode to quick-peek the original pixels; release to return.
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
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
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let o = spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); spaceObserver = nil }
        if let o = screenObserver { NotificationCenter.default.removeObserver(o); screenObserver = nil }
    }

    private func handleMouseDown() {
        guard shown, let p = panel else { return }
        let pt = NSEvent.mouseLocation
        let inOverlay = p.frame.contains(pt)
        let inToolbar = (toolbarPanel?.isVisible == true) && (toolbarPanel?.frame.contains(pt) ?? false)
        if !inOverlay && !inToolbar {
            close(why: "click_outside", notifyCancel: true)
        }
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard shown, !loading, mode != .original else { return }
        let mods = event.modifierFlags.intersection([.option, .command, .control, .shift])
        let peek = (mods == .option)
        guard peek != optionPeeking else { return }
        optionPeeking = peek
        view.setPeekOriginal(peek)
        toolbarView.setActiveMode(effectiveMode)
    }

    private var frameDump: [Double] {
        guard let p = panel else { return [] }
        let r = toCG(p.frame.insetBy(dx: Self.borderPad, dy: Self.borderPad))
        return [r.minX, r.minY, r.width, r.height].map { Double($0) }
    }
}

// MARK: - Centered Loading Indicator (matching selection frame tint)

private final class OverlayLoadingView: NSView {
    private let pill = NSView()
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Exact same 10 % selection wash as TextDragView so the box never shifts color on mouse-up.
        layer?.backgroundColor = BrandColor.Island.selection.withAlphaComponent(0.10).cgColor

        pill.wantsLayer = true
        CaptureGlass.apply(pill.layer, radius: 14)
        // OverlayLoadingView is flipped (y-down), so positive height casts the drop shadow downward.
        pill.layer?.shadowOffset = CGSize(width: 0, height: 3)
        addSubview(pill)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.appearance = NSAppearance(named: .darkAqua)
        pill.addSubview(spinner)

        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = NSColor(white: 1, alpha: 0.94)
        label.lineBreakMode = .byTruncatingTail
        pill.addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    func start(text: String) {
        label.stringValue = text
        spinner.startAnimation(nil)
        needsLayout = true
    }

    func update(text: String) {
        label.stringValue = text
        needsLayout = true
    }

    func stop() {
        spinner.stopAnimation(nil)
    }

    override func layout() {
        super.layout()
        let bw = bounds.width, bh = bounds.height
        let labelFit = label.sizeThatFits(NSSize(width: 400, height: 40))
        let labelW = ceil(labelFit.width)
        let labelH = ceil(labelFit.height)
        let spinSize: CGFloat = 14
        let fullW = 11 + spinSize + 6 + labelW + 10
        let fullH: CGFloat = max(28, labelH + 10)

        if bw >= fullW + 8 && bh >= fullH + 4 {
            // Full centered pill: [spinner] Translating…
            pill.isHidden = false
            label.isHidden = false
            CaptureGlass.apply(pill.layer, radius: fullH / 2)
            pill.layer?.shadowOffset = CGSize(width: 0, height: 3)
            pill.frame = NSRect(x: ((bw - fullW) / 2).rounded(), y: ((bh - fullH) / 2).rounded(), width: fullW, height: fullH)
            spinner.frame = NSRect(x: 11, y: ((fullH - spinSize) / 2).rounded(), width: spinSize, height: spinSize)
            label.frame = NSRect(x: 11 + spinSize + 6, y: ((fullH - labelH) / 2).rounded(), width: labelW, height: labelH)
        } else if bw >= 26 && bh >= 24 {
            // Compact spinner-only circle for tiny 1-line selections (never clips)
            let d: CGFloat = min(26, min(bw - 4, bh - 2))
            pill.isHidden = false
            label.isHidden = true
            CaptureGlass.apply(pill.layer, radius: d / 2)
            pill.layer?.shadowOffset = CGSize(width: 0, height: 3)
            pill.frame = NSRect(x: ((bw - d) / 2).rounded(), y: ((bh - d) / 2).rounded(), width: d, height: d)
            let s = min(spinSize, max(10, d - 8))
            spinner.frame = NSRect(x: (d - s) / 2, y: (d - s) / 2, width: s, height: s)
        } else {
            pill.isHidden = true
        }
    }
}

// MARK: - Floating Action Bar (CaptureGlass + IslandButton)

private final class ScreenTextOverlayToolbarView: NSView {
    static let barHeight: CGFloat = 34
    private static let padX: CGFloat = 5
    private static let buttonH: CGFloat = 26
    private static let gap: CGFloat = 2
    private static let dividerGap: CGFloat = 5

    var onSelectMode: ((ScreenTextOverlayMode) -> Void)?
    var onCopy: (() -> Void)?
    var onClose: (() -> Void)?

    private let surface = NSView()
    private var translatedBtn: IslandButton!
    private var originalBtn: IslandButton!
    private var compareBtn: IslandButton!
    private let divider = NSView()
    private var copyBtn: IslandButton!
    private var closeBtn: IslandButton!
    private var copyFixedWidth: CGFloat = 70
    private var copiedToken = 0

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        surface.wantsLayer = true
        // Shadow is provided by toolbarPanel.hasShadow = true (unclipped native WindowServer pill shadow, zero dead click margin).
        CaptureGlass.apply(surface.layer, radius: Self.barHeight / 2, shadow: false)
        surface.layer?.masksToBounds = true
        addSubview(surface)

        translatedBtn = makeBarButton(
            icon: .languages,
            title: Loc.t("capture.text.overlay.mode.translated", table: "Capture"),
            tip: Loc.t("capture.text.overlay.mode.translated.tip", table: "Capture")
        ) { [weak self] in self?.onSelectMode?(.translated) }

        originalBtn = makeBarButton(
            icon: .eye,
            title: Loc.t("capture.text.overlay.mode.original", table: "Capture"),
            tip: Loc.t("capture.text.overlay.mode.original.tip", table: "Capture")
        ) { [weak self] in self?.onSelectMode?(.original) }

        compareBtn = makeBarButton(
            icon: .lines,
            title: Loc.t("capture.text.overlay.mode.compare", table: "Capture"),
            tip: Loc.t("capture.text.overlay.mode.compare.tip", table: "Capture")
        ) { [weak self] in self?.onSelectMode?(.compare) }

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(white: 1, alpha: 0.16).cgColor

        let copyTitle = Loc.t("capture.text.overlay.copy", table: "Capture")
        let copiedTitle = Loc.t("capture.text.card.copied", table: "Capture")
        copyBtn = makeBarButton(
            icon: .copy,
            title: copyTitle,
            tip: copyTitle
        ) { [weak self] in self?.onCopy?() }
        // Lock Copy button width to max(copy, copied) so clicking Copy never causes horizontal bar jitter.
        let w1 = compactWidth(of: copyBtn)
        copyBtn.title = copiedTitle
        copyBtn.icon = .check
        let w2 = compactWidth(of: copyBtn)
        copyBtn.title = copyTitle
        copyBtn.icon = .copy
        copyFixedWidth = max(w1, w2)

        closeBtn = IslandButton(icon: .x, tip: Loc.t("capture.text.card.close", table: "Capture")) { [weak self] in
            self?.onClose?()
        }
        closeBtn.ghost = true
        closeBtn.fg = NSColor(white: 1, alpha: 0.72)
        closeBtn.setAccessibilityLabel(Loc.t("capture.text.card.close", table: "Capture"))

        for v: NSView in [translatedBtn, originalBtn, compareBtn, divider, copyBtn, closeBtn] {
            surface.addSubview(v)
        }
        setActiveMode(.translated)
        layoutControls()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func makeBarButton(icon: BlurtIcon? = nil, symbol: String = "", title: String, tip: String,
                               action: @escaping () -> Void) -> IslandButton {
        let b = IslandButton(symbol: symbol, icon: icon, title: title, tip: tip,
                             fill: nil, fg: NSColor(white: 1, alpha: 0.80), action: action)
        b.ghost = true
        b.titleWeight = .medium
        b.iconSize = 13
        b.titleGap = 5
        b.symbolInset = 10
        return b
    }

    private func compactWidth(of b: IslandButton) -> CGFloat {
        max(52, ceil(b.intrinsicContentSize.width))
    }

    var barSize: NSSize {
        let totalW = Self.padX
            + compactWidth(of: translatedBtn) + Self.gap
            + compactWidth(of: originalBtn) + Self.gap
            + compactWidth(of: compareBtn)
            + Self.dividerGap + 1 + Self.dividerGap
            + copyFixedWidth + Self.gap
            + Self.buttonH
            + Self.padX
        return NSSize(width: totalW, height: Self.barHeight)
    }

    override var fittingSize: NSSize { barSize }

    override func layout() {
        super.layout()
        layoutControls()
    }

    private func layoutControls() {
        let barW = max(120, bounds.width)
        surface.frame = NSRect(x: 0, y: 0, width: barW, height: Self.barHeight)

        let y = (Self.barHeight - Self.buttonH) / 2
        var x = Self.padX
        for b in [translatedBtn!, originalBtn!, compareBtn!] {
            let w = compactWidth(of: b)
            b.frame = NSRect(x: x, y: y, width: w, height: Self.buttonH)
            x += w + Self.gap
        }
        x = x - Self.gap + Self.dividerGap
        divider.frame = NSRect(x: x, y: (Self.barHeight - 16) / 2, width: 1, height: 16)
        x += 1 + Self.dividerGap

        copyBtn.frame = NSRect(x: x, y: y, width: copyFixedWidth, height: Self.buttonH)
        x += copyFixedWidth + Self.gap

        closeBtn.frame = NSRect(x: x, y: y, width: Self.buttonH, height: Self.buttonH)
    }

    func setActiveMode(_ active: ScreenTextOverlayMode) {
        let pairs: [(IslandButton, ScreenTextOverlayMode)] = [
            (translatedBtn, .translated),
            (originalBtn, .original),
            (compareBtn, .compare),
        ]
        for (btn, m) in pairs {
            let on = (m == active)
            btn.ghost = !on
            btn.fill = on ? NSColor(white: 1, alpha: 0.22) : nil
            btn.fg = on ? .white : NSColor(white: 1, alpha: 0.78)
        }
    }

    func showCopied() {
        copiedToken += 1
        let tok = copiedToken
        copyBtn.title = Loc.t("capture.text.card.copied", table: "Capture")
        copyBtn.icon = .check
        copyBtn.iconColor = BrandColor.Island.ok
        copyBtn.fg = .white
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self = self, tok == self.copiedToken else { return }
            self.resetCopyState()
        }
    }

    func resetCopyState() {
        copiedToken += 1
        copyBtn.title = Loc.t("capture.text.overlay.copy", table: "Capture")
        copyBtn.icon = .copy
        copyBtn.iconColor = nil
        copyBtn.fg = NSColor(white: 1, alpha: 0.80)
    }
}

// MARK: - In-Frame Interleaved Bilingual Compare View (Original line above, Translation line below)

private final class BilingualDocumentView: NSView {
    private struct LaidOutPair {
        let topY: CGFloat
        let bottomY: CGFloat
        let origStorage: NSTextStorage
        let origLM: NSLayoutManager
        let origTC: NSTextContainer
        let origOrigin: CGPoint

        let transStorage: NSTextStorage?
        let transLM: NSLayoutManager?
        let transTC: NSTextContainer?
        let transOrigin: CGPoint
        let accentRect: CGRect?
        let dividerY: CGFloat?
    }

    private static let accentWidth: CGFloat = 2
    private static let accentGap: CGFloat = 6

    private var pairs: [ScreenTextBilingualPair] = []
    private var surfaceColors = SampledColors(background: .white, foreground: .darkInk, isComplexBackground: false)
    private var pixelToPointY: CGFloat = 0.5
    private var viewportHeight: CGFloat = 120
    private var bottomInset: CGFloat = 0
    private var items: [LaidOutPair] = []
    private(set) var totalHeight: CGFloat = 0

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(pairs: [ScreenTextBilingualPair], surfaceColors: SampledColors, pixelToPointY: CGFloat,
                   width: CGFloat, viewportHeight: CGFloat, bottomInset: CGFloat) {
        self.pairs = pairs
        self.surfaceColors = surfaceColors
        self.pixelToPointY = pixelToPointY
        self.viewportHeight = viewportHeight
        self.bottomInset = bottomInset
        rebuild(width: width)
        needsDisplay = true
    }

    func clear() {
        pairs = []
        items = []
        totalHeight = 0
        bottomInset = 0
        needsDisplay = true
    }

    func rebuild(width: CGFloat) {
        guard width > 8, !pairs.isEmpty else {
            items = []
            totalHeight = 0
            return
        }
        let padX: CGFloat = min(10, max(4, (width * 0.06).rounded()))
        let padY: CGFloat = viewportHeight < 52 ? 4 : 8
        let innerGap: CGFloat = viewportHeight < 52 ? 1.5 : 2.5
        let pairGap: CGFloat = viewportHeight < 52 ? 7 : 10
        let contentW = max(12, width - padX * 2)

        let fg = NSColor(srgbRed: surfaceColors.foreground.r, green: surfaceColors.foreground.g,
                         blue: surfaceColors.foreground.b, alpha: 1)
        let origColor = ScreenTextInPlace.mutedInk(foreground: surfaceColors.foreground, background: surfaceColors.background)
        let origFg = NSColor(srgbRed: origColor.r, green: origColor.g, blue: origColor.b, alpha: 1)
        let unchangedColor = ScreenTextInPlace.mutedInk(foreground: surfaceColors.foreground, background: surfaceColors.background, blend: 0.18)
        let unchangedFg = NSColor(srgbRed: unchangedColor.r, green: unchangedColor.g, blue: unchangedColor.b, alpha: 1)

        // Derive a comfortable readable font size matching the page's natural text scale.
        let hs = pairs.map { $0.lineHeight * pixelToPointY }.filter { $0 > 0 }.sorted()
        let medianLinePt = hs.isEmpty ? 16 : hs[hs.count / 2]
        let baseFontSize = min(15.5, max(11.5, medianLinePt * 0.78))

        func layoutBlock(_ text: String, font: NSFont, color: NSColor, width w: CGFloat)
            -> (NSTextStorage, NSLayoutManager, NSTextContainer, CGSize) {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            style.lineSpacing = max(1.5, font.pointSize * 0.16)
            let attr = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: style,
            ])
            let storage = NSTextStorage(attributedString: attr)
            let lm = NSLayoutManager()
            let tc = NSTextContainer(size: NSSize(width: max(12, w), height: .greatestFiniteMagnitude))
            tc.lineFragmentPadding = 0
            lm.addTextContainer(tc)
            storage.addLayoutManager(lm)
            lm.ensureLayout(for: tc)
            return (storage, lm, tc, lm.usedRect(for: tc).size)
        }

        var y = padY
        var built: [LaidOutPair] = []
        built.reserveCapacity(pairs.count)

        for (idx, pair) in pairs.enumerated() {
            let topY = y
            let origFont: NSFont = pair.monospaced
                ? .monospacedSystemFont(ofSize: max(10.5, baseFontSize - 0.5), weight: .regular)
                : .systemFont(ofSize: max(10.5, baseFontSize - 0.5), weight: .regular)
            let transFont: NSFont = pair.monospaced
                ? .monospacedSystemFont(ofSize: baseFontSize, weight: .regular)
                : .systemFont(ofSize: baseFontSize, weight: .regular)
            let hasNext = idx + 1 < pairs.count

            if pair.unchanged {
                let (s, lm, tc, sz) = layoutBlock(pair.original, font: origFont, color: unchangedFg, width: contentW)
                y += ceil(sz.height)
                let divY: CGFloat? = hasNext ? (y + pairGap * 0.5).rounded() : nil
                built.append(LaidOutPair(topY: topY, bottomY: y + (hasNext ? pairGap : 0),
                                         origStorage: s, origLM: lm, origTC: tc,
                                         origOrigin: CGPoint(x: padX, y: topY),
                                         transStorage: nil, transLM: nil, transTC: nil,
                                         transOrigin: .zero, accentRect: nil, dividerY: divY))
            } else {
                let (os, olm, otc, osz) = layoutBlock(pair.original, font: origFont, color: origFg, width: contentW)
                let origOrigin = CGPoint(x: padX, y: y)
                y += ceil(osz.height) + innerGap

                let showAccent = contentW >= 40
                let transX = showAccent ? padX + Self.accentWidth + Self.accentGap : padX
                let transW = max(12, contentW - (showAccent ? Self.accentWidth + Self.accentGap : 0))
                let (ts, tlm, ttc, tsz) = layoutBlock(pair.translation, font: transFont, color: fg, width: transW)
                let transOrigin = CGPoint(x: transX, y: y)
                let transH = ceil(tsz.height)
                let accentBar: CGRect? = showAccent
                    ? CGRect(x: padX, y: y + 1.5, width: Self.accentWidth, height: max(10, transH - 3))
                    : nil
                y += transH
                let divY: CGFloat? = hasNext ? (y + pairGap * 0.5).rounded() : nil
                built.append(LaidOutPair(topY: topY, bottomY: y + (hasNext ? pairGap : 0),
                                         origStorage: os, origLM: olm, origTC: otc, origOrigin: origOrigin,
                                         transStorage: ts, transLM: tlm, transTC: ttc,
                                         transOrigin: transOrigin, accentRect: accentBar, dividerY: divY))
            }

            if hasNext {
                y += pairGap
            }
        }
        items = built
        totalHeight = y + padY + bottomInset
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = surfaceColors.background.luminance < 0.45
        let accentColor = (isDark ? BrandColor.Island.ink : BrandColor.Island.selection).withAlphaComponent(0.72)
        let dividerColor = NSColor(srgbRed: surfaceColors.foreground.r, green: surfaceColors.foreground.g,
                                   blue: surfaceColors.foreground.b, alpha: 0.09)
        let padX: CGFloat = min(10, max(4, (bounds.width * 0.06).rounded()))
        for item in items {
            if item.bottomY < dirtyRect.minY || item.topY > dirtyRect.maxY { continue }
            let origRange = item.origLM.glyphRange(for: item.origTC)
            item.origLM.drawGlyphs(forGlyphRange: origRange, at: item.origOrigin)

            if let rect = item.accentRect, rect.intersects(dirtyRect) {
                accentColor.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
            }
            if let lm = item.transLM, let tc = item.transTC {
                let r = lm.glyphRange(for: tc)
                lm.drawGlyphs(forGlyphRange: r, at: item.transOrigin)
            }
            if let dy = item.dividerY, dy >= dirtyRect.minY - 1 && dy <= dirtyRect.maxY + 1, bounds.width > padX * 2 + 8 {
                dividerColor.setFill()
                NSRect(x: padX, y: dy, width: bounds.width - padX * 2, height: 0.5).fill()
            }
        }
    }
}

/// Subtle bottom gradient fade indicating more bilingual pairs below (never intercepts scroll/clicks).
private final class CompareScrollFadeView: NSView {
    var surfaceColor: NSColor = .white { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        NSGradient(starting: surfaceColor.withAlphaComponent(0), ending: surfaceColor.withAlphaComponent(0.95))?
            .draw(in: bounds, angle: 90)
    }
}

private final class ScreenTextBilingualCompareView: NSView {
    private static let fadeH: CGFloat = 18
    private let scroll = NSScrollView()
    private let docView = BilingualDocumentView()
    private let bottomFade = CompareScrollFadeView()
    private var lastWidth: CGFloat = 0

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        scroll.documentView = docView
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .allowed
        addSubview(scroll)

        bottomFade.isHidden = true
        addSubview(bottomFade)

        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func scrolled() {
        updateFade()
    }

    func configure(pairs: [ScreenTextBilingualPair], surfaceColors: SampledColors, pixelToPointY: CGFloat, bottomInset: CGFloat = 0) {
        let bg = NSColor(srgbRed: surfaceColors.background.r, green: surfaceColors.background.g,
                         blue: surfaceColors.background.b, alpha: 1)
        let isDark = surfaceColors.background.luminance < 0.45
        appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        layer?.backgroundColor = bg.cgColor
        scroll.scrollerKnobStyle = isDark ? .light : .dark
        bottomFade.surfaceColor = bg

        lastWidth = bounds.width
        docView.configure(pairs: pairs, surfaceColors: surfaceColors, pixelToPointY: pixelToPointY,
                          width: bounds.width, viewportHeight: bounds.height, bottomInset: bottomInset)
        updateFrames()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        updateFade()
        if docView.totalHeight > bounds.height + 1 {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.isHidden, self.docView.totalHeight > self.bounds.height + 1 else { return }
                self.scroll.flashScrollers()
            }
        }
    }

    func clear() {
        docView.clear()
        bottomFade.isHidden = true
        lastWidth = 0
    }

    override func layout() {
        super.layout()
        if abs(bounds.width - lastWidth) > 0.5 && bounds.width > 0 {
            lastWidth = bounds.width
            docView.rebuild(width: bounds.width)
        }
        updateFrames()
        updateFade()
    }

    private func updateFrames() {
        scroll.frame = bounds
        scroll.layoutSubtreeIfNeeded()
        docView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, docView.totalHeight))
        let fh = min(Self.fadeH, bounds.height * 0.35)
        bottomFade.frame = NSRect(x: 0, y: max(0, bounds.height - fh), width: bounds.width, height: fh)
    }

    private func updateFade() {
        let overflows = docView.totalHeight > bounds.height + 1
        let below = docView.frame.height - scroll.contentView.bounds.maxY
        let show = overflows && below > 2 && bounds.height >= 28
        if bottomFade.isHidden == show { bottomFade.isHidden = !show }
    }
}

// MARK: - Overlay Views & Typography Fitting

/// Topmost non-hit-testing view hosting the steady 2 pt selection border matching `TextDragView` pixel-for-pixel.
private final class OverlayBorderView: NSView {
    let borderLayer = CAShapeLayer()
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        borderLayer.fillColor = nil
        borderLayer.lineWidth = 2.0
        borderLayer.strokeColor = BrandColor.Island.selection.cgColor
        borderLayer.opacity = 1.0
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
    private let compareView = ScreenTextBilingualCompareView()
    private let loadingView = OverlayLoadingView()
    private let borderView = OverlayBorderView()
    private var inCompareMode = false
    private var peekingOriginal = false
    private var animToken = 0

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The exact dragged selection area inside the 2 pt outer border.
    private var contentRect: CGRect {
        let p = ScreenTextOverlay.borderPad
        return bounds.insetBy(dx: p, dy: p)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        patchesView.wantsLayer = true
        patchesView.isHidden = true
        addSubview(patchesView)

        compareView.wantsLayer = true
        compareView.isHidden = true
        addSubview(compareView)

        loadingView.wantsLayer = true
        loadingView.isHidden = true
        addSubview(loadingView)

        addSubview(borderView)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let content = contentRect
        patchesView.frame = content
        compareView.frame = content
        loadingView.frame = content
        borderView.frame = bounds
        borderView.updatePath()
    }

    func showLoading(image: CGImage, status: String) {
        animToken += 1
        baseImage = image
        inCompareMode = false
        peekingOriginal = false
        let content = contentRect

        compareView.clear()
        compareView.isHidden = true
        patchesView.clear()
        patchesView.isHidden = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            patchesView.animator().alphaValue = 0
            loadingView.animator().alphaValue = 1
        }
        patchesView.alphaValue = 0

        loadingView.frame = content
        loadingView.alphaValue = 1
        loadingView.isHidden = false
        loadingView.start(text: status)

        borderView.frame = bounds
        borderView.borderLayer.opacity = 1
        borderView.updatePath()
        needsDisplay = true
    }

    func setLoadingText(_ text: String) {
        loadingView.update(text: text)
    }

    /// Progressive update during streaming / parallel block translation: clears the center spinner & wash
    /// as soon as the first translated text arrives and renders completed patches live in place.
    func showPartialResult(patches: [ScreenTextPatch], imageSize: CGSize) {
        inCompareMode = false
        let content = contentRect
        compareView.isHidden = true
        loadingView.stop()
        loadingView.isHidden = true
        loadingView.alphaValue = 0

        patchesView.frame = content
        patchesView.set(patches: patches, imageSize: imageSize)
        patchesView.isHidden = false
        patchesView.alphaValue = 1
        needsDisplay = true
    }

    func showResult(patches: [ScreenTextPatch], imageSize: CGSize) {
        animToken += 1
        let myAnim = animToken
        inCompareMode = false
        peekingOriginal = false
        let content = contentRect
        compareView.isHidden = true

        patchesView.frame = content
        patchesView.set(patches: patches, imageSize: imageSize)
        patchesView.isHidden = false
        patchesView.alphaValue = 0

        borderView.frame = bounds
        borderView.borderLayer.opacity = 1
        borderView.updatePath()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduceMotion ? 0.05 : 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            patchesView.animator().alphaValue = 1
            loadingView.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, self.animToken == myAnim else { return }
            self.loadingView.stop()
            self.loadingView.isHidden = true
        })
        needsDisplay = true
    }

    /// Switches instantly between in-place translated patches and the pure original crop.
    func setInPlaceMode(showOriginal: Bool) {
        animToken += 1
        inCompareMode = false
        peekingOriginal = false
        loadingView.stop()
        loadingView.isHidden = true
        loadingView.alphaValue = 0
        compareView.isHidden = true
        patchesView.frame = contentRect
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            patchesView.animator().alphaValue = showOriginal ? 0 : 1
        }
        patchesView.isHidden = showOriginal
        patchesView.alphaValue = showOriginal ? 0 : 1
        needsDisplay = true
    }

    /// Shows interleaved line/segment original + translation pairs inside the exact unchanged selection rect.
    func showBilingualCompare(pairs: [ScreenTextBilingualPair], surfaceColors: SampledColors,
                              pixelToPointY: CGFloat, bottomInset: CGFloat = 0) {
        animToken += 1
        inCompareMode = true
        peekingOriginal = false
        loadingView.stop()
        loadingView.isHidden = true
        loadingView.alphaValue = 0
        patchesView.isHidden = true
        compareView.frame = contentRect
        compareView.isHidden = false
        compareView.configure(pairs: pairs, surfaceColors: surfaceColors,
                              pixelToPointY: pixelToPointY, bottomInset: bottomInset)
        needsDisplay = true
    }

    /// Temporarily shows the pure original screenshot while Option (⌥) is held, preserving Compare scroll state.
    func setPeekOriginal(_ on: Bool) {
        animToken += 1
        peekingOriginal = on
        loadingView.stop()
        loadingView.isHidden = true
        loadingView.alphaValue = 0
        if on {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                patchesView.animator().alphaValue = 0
            }
            patchesView.isHidden = true
            patchesView.alphaValue = 0
            compareView.isHidden = true
        } else if inCompareMode {
            patchesView.isHidden = true
            compareView.isHidden = false
        } else {
            compareView.isHidden = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                patchesView.animator().alphaValue = 1
            }
            patchesView.isHidden = false
            patchesView.alphaValue = 1
        }
        needsDisplay = true
    }

    func clear() {
        animToken += 1
        baseImage = nil
        inCompareMode = false
        peekingOriginal = false
        loadingView.stop()
        loadingView.isHidden = true
        loadingView.alphaValue = 0
        patchesView.clear()
        patchesView.isHidden = true
        compareView.clear()
        compareView.isHidden = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard (!inCompareMode || peekingOriginal), let img = baseImage, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let dest = contentRect
        guard dest.width > 0, dest.height > 0 else { return }
        // `isFlipped == true`: flip CTM back so CGContext.draw renders the screenshot right-side-up inside `contentRect`.
        ctx.saveGState()
        ctx.translateBy(x: dest.minX, y: dest.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(origin: .zero, size: dest.size))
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

            let availRect = ScreenTextInPlace.pixelToPoint(patch.availableBox, imageSize: imageSize, overlaySize: bounds.size)
                .intersection(bounds)
            guard availRect.width >= 4, availRect.height >= 4 else { continue }
            // Clamp origRect to bounds so negative origins from enlarged Vision crops never clip leading glyphs.
            let clippedOrig = coreRects[idx].intersection(bounds)
            let origRect = (!clippedOrig.isNull && !clippedOrig.isEmpty) ? clippedOrig : availRect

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

            let eraseX0 = max(bounds.minX, origRect.minX - padLeft)
            let eraseY0 = max(bounds.minY, origRect.minY - padTop)
            let eraseRect = CGRect(
                x: eraseX0,
                y: eraseY0,
                width: max(0, min(bounds.maxX, origRect.maxX + padRight) - eraseX0),
                height: max(0, min(bounds.maxY, origRect.maxY + padBottom) - eraseY0)
            )

            let backX0 = max(bounds.minX, fit.drawRect.minX - min(padLeft, 1.5))
            let backY0 = max(bounds.minY, fit.drawRect.minY - min(padTop, 1.0))
            let textBacking = CGRect(
                x: backX0,
                y: backY0,
                width: max(0, min(bounds.maxX, fit.drawRect.minX + fit.usedSize.width + min(padRight, 2.0)) - backX0),
                height: max(0, min(bounds.maxY, fit.drawRect.minY + fit.usedSize.height + min(padBottom, 1.5)) - backY0)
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
        let minReadable = min(baseSize, max(9.5, baseSize * 0.72))
        let emergencyMin = min(minReadable, 8.5)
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
            let drawW = width.isFinite ? width : min(availW, ceil(used.width) + 1)
            return FittedText(storage: storage, layoutManager: lm, textContainer: tc,
                              drawRect: CGRect(x: origRect.minX, y: origRect.minY, width: drawW, height: min(maxHeight, used.height + 1)),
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
            var lastSz: CGFloat = -1
            for factor in scales {
                let sz = max(minReadable, baseSize * factor)
                if abs(sz - lastSz) < 0.05 { continue }
                lastSz = sz
                let single = measure(size: sz, lineSpacingRatio: 0.08, width: .greatestFiniteMagnitude,
                                     maxHeight: .greatestFiniteMagnitude, truncate: false)
                if single.usedSize.width <= availW && single.usedSize.height <= origAllowanceH {
                    return position(single, centerVertically: true)
                }
            }
        }

        // Phase 1: fit within the original segment height at readable font sizes.
        var lastSz1: CGFloat = -1, lastSp1: CGFloat = -1
        for (i, factor) in scales.enumerated() {
            let sz = max(minReadable, baseSize * factor)
            let spacing: CGFloat = i == 0 ? 0.14 : 0.08
            if abs(sz - lastSz1) < 0.05 && abs(spacing - lastSp1) < 0.001 { continue }
            lastSz1 = sz; lastSp1 = spacing
            let cand = measure(size: sz, lineSpacingRatio: spacing, width: availW,
                               maxHeight: .greatestFiniteMagnitude, truncate: false)
            if cand.usedSize.height <= origAllowanceH {
                return position(cand, centerVertically: singleLineHint && cand.usedSize.height <= origRect.height)
            }
        }

        // Phase 2: smoothly use available empty space below (never invading the next block).
        if availH > origAllowanceH + 2 {
            var lastSz2: CGFloat = -1
            for factor in scales {
                let sz = max(minReadable, baseSize * factor)
                if abs(sz - lastSz2) < 0.05 { continue }
                lastSz2 = sz
                let cand = measure(size: sz, lineSpacingRatio: 0.08, width: availW,
                                   maxHeight: .greatestFiniteMagnitude, truncate: false)
                if cand.usedSize.height <= availH {
                    return position(cand, centerVertically: false)
                }
            }
        }

        // Phase 3: dense expansion fallback down to emergency floor, then clean tail truncation inside availH.
        var lastSz3: CGFloat = -1
        for factor in [0.66, 0.60] as [CGFloat] {
            let sz = max(emergencyMin, baseSize * factor)
            if abs(sz - lastSz3) < 0.05 { continue }
            lastSz3 = sz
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
        let visible = rendered.filter { $0.fillRect.intersects(dirtyRect) }
        guard !visible.isEmpty else { return }
        // Pass 1: paint all patch background erasures first so no adjacent patch fill can paint over another patch's glyphs.
        let paths: [NSBezierPath] = visible.map { item in
            let bgColor = NSColor(srgbRed: item.colors.background.r, green: item.colors.background.g,
                                  blue: item.colors.background.b,
                                  alpha: item.colors.isComplexBackground ? 0.94 : 1.0)
            let radius: CGFloat = item.colors.isComplexBackground ? 4.0 : 1.5
            let path = NSBezierPath(roundedRect: item.fillRect, xRadius: radius, yRadius: radius)
            bgColor.setFill()
            path.fill()
            return path
        }
        // Pass 2: draw all clipped translated glyphs above the erased backgrounds.
        for (item, path) in zip(visible, paths) {
            ctx.saveGState()
            path.addClip()
            let range = item.layoutManager.glyphRange(for: item.textContainer)
            item.layoutManager.drawGlyphs(forGlyphRange: range, at: item.drawRect.origin)
            ctx.restoreGState()
        }
    }
}
