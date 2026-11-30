// In-place translation overlay for ⌥T (AGIHunt/blurt#108):
// renders translated text directly over the user's selected area in two phases:
//   1. Loading: frozen original crop + subtle 1.5 pt breathing brand border (Esc or click outside cancels).
//   2. Result:  original crop underneath (keeping icons, borders, table gridlines and unchanged code sharp)
//               + per-patch sampled-color cover & adaptive-size reflowed translation,
//               plus a compact docked CaptureGlass toolbar outside the selection (StripDock) offering:
//               - Translation / Original (1-click toggle, or hold ⌥ to quick-peek original) / Compare (original above, translation below)
//               - Copy translation (writes to clipboard ONLY when clicked; never automatically)
//               - Close (×)
// Never automatically modifies the clipboard or ScreenTextHistory, never auto-dismisses;
// closes on Esc, clicking outside the overlay & toolbar, Close button, a new capture, Space/display change, or app quit.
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
    private var toolbarPanel: NSPanel?
    private let toolbarView = ScreenTextOverlayToolbarView()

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
    private var translatedText = ""
    private(set) var mode: ScreenTextOverlayMode = .translated
    private var optionPeeking = false

    private var effectiveMode: ScreenTextOverlayMode {
        (mode == .translated && optionPeeking) ? .original : mode
    }

    private init() {
        toolbarView.onSelectMode = { [weak self] target in
            self?.handleToolbarModeClick(target)
        }
        toolbarView.onCopy = { [weak self] in
            self?.copyTranslation()
        }
        toolbarView.onClose = { [weak self] in
            self?.close(why: "close_button", notifyCancel: true)
        }
    }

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
        selectionFrame = frame
        baseImage = image
        imageSize = CGSize(width: image.width, height: image.height)
        patches = []
        translatedText = ""
        mode = .translated
        optionPeeking = false

        hideToolbar(instant: true)

        let p = ensurePanel()
        p.hasShadow = false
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

    /// Phase 2: transition smoothly from the loading border to the in-place translated patches + docked floating toolbar.
    func showResult(token t: Int, patches: [ScreenTextPatch], imageSize: CGSize, translatedText: String = "") {
        guard shown, token == t, let p = panel else { return }
        loading = false
        onCancel = nil
        self.patches = patches
        self.imageSize = imageSize
        let cleanText = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.translatedText = cleanText.isEmpty
            ? patches.map(\.translatedText).joined(separator: "\n")
            : cleanText
        mode = .translated
        optionPeeking = false

        p.hasShadow = false
        view.showResult(patches: patches, imageSize: imageSize)
        p.orderFrontRegardless()

        showToolbar(around: selectionFrame, activeMode: .translated)
        island.orderFront()
        emit(["event": "translate_overlay_shown", "patches": patches.count,
              "unchanged": patches.filter(\.unchanged).count, "frame": frameDump])
    }

    /// Switches between `.translated`, `.original`, and `.compare` (original above, translation below).
    func setMode(_ newMode: ScreenTextOverlayMode) {
        guard shown, !loading, let p = panel, let img = baseImage else { return }
        optionPeeking = false
        guard mode != newMode else { return }
        mode = newMode

        switch newMode {
        case .translated:
            p.hasShadow = false
            p.setFrame(selectionFrame, display: false)
            view.frame = NSRect(origin: .zero, size: selectionFrame.size)
            view.setInPlaceMode(showOriginal: false)
            p.orderFrontRegardless()
            positionToolbar(around: selectionFrame)
            toolbarView.setActiveMode(.translated)
            island.orderFront()

        case .original:
            p.hasShadow = false
            p.setFrame(selectionFrame, display: false)
            view.frame = NSRect(origin: .zero, size: selectionFrame.size)
            view.setInPlaceMode(showOriginal: true)
            p.orderFrontRegardless()
            positionToolbar(around: selectionFrame)
            toolbarView.setActiveMode(.original)
            island.orderFront()

        case .compare:
            let visible = targetScreenVisibleFrame(for: selectionFrame)
            let isDark = inferredDarkTheme()
            let compareW = ScreenTextInPlace.compareWidth(selectionFrame: selectionFrame, screenVisibleFrame: visible)
            let transH = view.fittingCompareTranslationHeight(text: translatedText, width: compareW)
            let layout = ScreenTextInPlace.compareLayout(
                selectionFrame: selectionFrame,
                screenVisibleFrame: visible,
                translationContentHeight: transH,
                toolbarReserve: ScreenTextOverlayToolbarView.barHeight + 8
            )
            p.hasShadow = true
            p.setFrame(layout.panelFrame, display: false)
            view.frame = NSRect(origin: .zero, size: layout.panelFrame.size)
            view.showCompare(image: img, selectionSize: selectionFrame.size,
                             translatedText: translatedText, layout: layout, isDark: isDark)
            p.invalidateShadow()
            p.orderFrontRegardless()
            positionToolbar(around: layout.panelFrame)
            toolbarView.setActiveMode(.compare)
            island.orderFront()
        }
        emit(["event": "translate_overlay_mode", "mode": newMode.rawValue, "frame": frameDump])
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

    /// Closes the overlay (`why`: esc | click_outside | close_button | new_capture | replaced | interrupted | space_changed | screen_changed | failed | already | no_model | quit | test).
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
        view.stopLoadingAnimation()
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
            p.hasShadow = false
            view.clear()
            baseImage = nil
            patches = []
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
            p.hasShadow = false
            self.view.clear()
            self.baseImage = nil
            self.patches = []
            self.translatedText = ""
        })
    }

    // MARK: - Toolbar Actions & Helpers

    private func handleToolbarModeClick(_ clicked: ScreenTextOverlayMode) {
        // Clicking Original or Compare while already in that mode toggles smoothly back to Translated (1-button toggle).
        if clicked == mode && clicked != .translated {
            setMode(.translated)
        } else {
            setMode(clicked)
        }
    }

    private func inferredDarkTheme() -> Bool {
        let lums = patches.map(\.colors.background.luminance).sorted()
        if !lums.isEmpty { return lums[lums.count / 2] < 0.45 }
        if let img = baseImage, let buf = ScreenTextPixelBuffer(img) {
            return buf.sampleColors(for: CGRect(origin: .zero, size: CGSize(width: img.width, height: img.height))).background.luminance < 0.45
        }
        return false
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
        tp.hasShadow = false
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
        toolbarView.resetCopyState()
        toolbarView.setActiveMode(activeMode)
        let tp = ensureToolbarPanel()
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
        let pad = ScreenTextOverlayToolbarView.shadowPad
        let barFrame = ScreenTextInPlace.toolbarFrame(toolbarSize: barSize, around: anchor, screenVisibleFrame: visible)
        let panelFrame = barFrame.insetBy(dx: -pad, dy: -pad)
        toolbarView.frame = NSRect(origin: .zero, size: panelFrame.size)
        tp.setFrame(panelFrame, display: true)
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
        let pad = ScreenTextOverlayToolbarView.shadowPad
        let inToolbar = (toolbarPanel?.isVisible == true)
            && (toolbarPanel?.frame.insetBy(dx: pad, dy: pad).contains(pt) ?? false)
        if !inOverlay && !inToolbar {
            close(why: "click_outside", notifyCancel: true)
        }
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard shown, !loading, mode == .translated else { return }
        let mods = event.modifierFlags.intersection([.option, .command, .control, .shift])
        let peek = (mods == .option)
        guard peek != optionPeeking else { return }
        optionPeeking = peek
        view.setInPlaceMode(showOriginal: peek)
        toolbarView.setActiveMode(effectiveMode)
    }

    private var frameDump: [Double] {
        guard let p = panel else { return [] }
        let r = toCG(p.frame)
        return [r.minX, r.minY, r.width, r.height].map { Double($0) }
    }
}

// MARK: - Floating Action Bar (CaptureGlass + IslandButton)

private final class ScreenTextOverlayToolbarView: NSView {
    static let barHeight: CGFloat = 34
    /// Extra outer margin inside the borderless panel so CaptureGlass's soft shadow never clips.
    static let shadowPad: CGFloat = 8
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
        CaptureGlass.apply(surface.layer, radius: Self.barHeight / 2)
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
            symbol: "rectangle.split.1x2",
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
        max(52, ceil(b.intrinsicContentSize.width) - 2)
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

    override var fittingSize: NSSize {
        let s = barSize
        return NSSize(width: s.width + Self.shadowPad * 2, height: s.height + Self.shadowPad * 2)
    }

    override func layout() {
        super.layout()
        layoutControls()
    }

    private func layoutControls() {
        let inset = Self.shadowPad
        let barW = max(120, bounds.width - inset * 2)
        surface.frame = NSRect(x: inset, y: inset, width: barW, height: Self.barHeight)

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

// MARK: - Stacked Compare View (Original Above, Full Translation Below)

private final class OriginalImageCanvas: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    var imageDrawRect: CGRect = .zero { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let img = image, let ctx = NSGraphicsContext.current?.cgContext, imageDrawRect.width > 0, imageDrawRect.height > 0 else { return }
        ctx.saveGState()
        ctx.translateBy(x: imageDrawRect.minX, y: imageDrawRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(origin: .zero, size: imageDrawRect.size))
        ctx.restoreGState()
    }
}

private final class ScreenTextCompareView: NSView {
    private static let textFont = NSFont.systemFont(ofSize: 14, weight: .regular)
    private static let lineHeight: CGFloat = 21
    private static let padX: CGFloat = 12
    private static let padY: CGFloat = 10

    private let topHeader = NSView()
    private let topLabel = NSTextField(labelWithString: "")
    private let topScroll = NSScrollView()
    private let topCanvas = OriginalImageCanvas()
    private let divider = NSView()
    private let bottomHeader = NSView()
    private let bottomLabel = NSTextField(labelWithString: "")
    private let bottomScroll = NSScrollView()
    private let bottomTextView = NSTextView()

    private var currentLayout: ScreenTextCompareLayout?
    private var originalSize: CGSize = .zero

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5

        for header in [topHeader, bottomHeader] {
            header.wantsLayer = true
            addSubview(header)
        }
        topLabel.stringValue = Loc.t("capture.text.overlay.compare.original", table: "Capture")
        bottomLabel.stringValue = Loc.t("capture.text.overlay.compare.translation", table: "Capture")
        for label in [topLabel, bottomLabel] {
            label.font = .systemFont(ofSize: 11, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
        }
        topHeader.addSubview(topLabel)
        bottomHeader.addSubview(bottomLabel)

        topScroll.documentView = topCanvas
        topScroll.drawsBackground = false
        topScroll.borderType = .noBorder
        topScroll.hasVerticalScroller = true
        topScroll.hasHorizontalScroller = false
        topScroll.autohidesScrollers = true
        topScroll.scrollerStyle = .overlay
        topScroll.verticalScrollElasticity = .allowed
        addSubview(topScroll)

        divider.wantsLayer = true
        addSubview(divider)

        bottomTextView.isEditable = false
        bottomTextView.isSelectable = false
        bottomTextView.drawsBackground = false
        bottomTextView.isRichText = false
        bottomTextView.textContainerInset = NSSize(width: Self.padX, height: Self.padY)
        bottomTextView.textContainer?.lineFragmentPadding = 0
        bottomTextView.textContainer?.widthTracksTextView = true
        bottomTextView.isVerticallyResizable = true
        bottomTextView.isHorizontallyResizable = false
        bottomTextView.setAccessibilityRole(.staticText)

        bottomScroll.documentView = bottomTextView
        bottomScroll.drawsBackground = false
        bottomScroll.borderType = .noBorder
        bottomScroll.hasVerticalScroller = true
        bottomScroll.hasHorizontalScroller = false
        bottomScroll.autohidesScrollers = true
        bottomScroll.scrollerStyle = .overlay
        bottomScroll.verticalScrollElasticity = .allowed
        addSubview(bottomScroll)
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func textAttributes(color: NSColor) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = .byWordWrapping
        return [.font: textFont, .foregroundColor: color, .paragraphStyle: style]
    }

    func fittingTranslationHeight(text: String, width: CGFloat) -> CGFloat {
        let textW = max(60, width - Self.padX * 2)
        let storage = NSTextStorage(attributedString: NSAttributedString(string: text, attributes: Self.textAttributes(color: .labelColor)))
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: textW, height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)
        let h = ceil(lm.usedRect(for: tc).height)
        return max(Self.lineHeight, h) + Self.padY * 2 + 2
    }

    func configure(image: CGImage, selectionSize: CGSize, translatedText: String,
                   layout: ScreenTextCompareLayout, isDark: Bool) {
        currentLayout = layout
        originalSize = selectionSize
        topCanvas.image = image

        let cardBg = isDark
            ? NSColor(srgbRed: 0.115, green: 0.118, blue: 0.128, alpha: 1)
            : NSColor(srgbRed: 0.988, green: 0.988, blue: 0.992, alpha: 1)
        let headerBg = isDark
            ? NSColor(srgbRed: 0.155, green: 0.160, blue: 0.175, alpha: 1)
            : NSColor(srgbRed: 0.945, green: 0.950, blue: 0.960, alpha: 1)
        let headerFg = isDark ? NSColor(white: 0.68, alpha: 1) : NSColor(white: 0.36, alpha: 1)
        let textFg = isDark ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.10, alpha: 1)
        let ruleColor = isDark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.10)

        appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        layer?.backgroundColor = cardBg.cgColor
        layer?.borderColor = ruleColor.cgColor
        topHeader.layer?.backgroundColor = headerBg.cgColor
        bottomHeader.layer?.backgroundColor = headerBg.cgColor
        topLabel.textColor = headerFg
        bottomLabel.textColor = headerFg
        divider.layer?.backgroundColor = ruleColor.cgColor
        topScroll.scrollerKnobStyle = isDark ? .light : .dark
        bottomScroll.scrollerKnobStyle = isDark ? .light : .dark

        bottomTextView.textStorage?.setAttributedString(
            NSAttributedString(string: translatedText, attributes: Self.textAttributes(color: textFg))
        )
        bottomTextView.setAccessibilityValue(translatedText)
        needsLayout = true
        layoutSubtreeIfNeeded()
        topScroll.contentView.scroll(to: .zero)
        bottomScroll.contentView.scroll(to: .zero)
        topScroll.reflectScrolledClipView(topScroll.contentView)
        bottomScroll.reflectScrolledClipView(bottomScroll.contentView)
    }

    func clear() {
        currentLayout = nil
        topCanvas.image = nil
        bottomTextView.textStorage?.setAttributedString(NSAttributedString(string: ""))
    }

    override func layout() {
        super.layout()
        guard let l = currentLayout else { return }
        let w = bounds.width
        var y: CGFloat = 0

        topHeader.frame = NSRect(x: 0, y: y, width: w, height: l.headerHeight)
        topLabel.frame = NSRect(x: Self.padX, y: (l.headerHeight - 15) / 2, width: w - Self.padX * 2, height: 15)
        y += l.headerHeight

        topScroll.frame = NSRect(x: 0, y: y, width: w, height: l.topContentHeight)
        let drawW: CGFloat
        let drawH: CGFloat
        if originalSize.width > w && originalSize.width > 0 {
            let ratio = w / originalSize.width
            drawW = w
            drawH = originalSize.height * ratio
        } else {
            drawW = originalSize.width
            drawH = originalSize.height
        }
        let canvasH = max(l.topContentHeight, drawH)
        let drawX = max(0, (w - drawW) / 2)
        let drawY = max(0, (canvasH - drawH) / 2)
        topCanvas.frame = NSRect(x: 0, y: 0, width: w, height: canvasH)
        topCanvas.imageDrawRect = CGRect(x: drawX, y: drawY, width: drawW, height: drawH)
        y += l.topContentHeight

        divider.frame = NSRect(x: 0, y: y, width: w, height: l.dividerHeight)
        y += l.dividerHeight

        bottomHeader.frame = NSRect(x: 0, y: y, width: w, height: l.headerHeight)
        bottomLabel.frame = NSRect(x: Self.padX, y: (l.headerHeight - 15) / 2, width: w - Self.padX * 2, height: 15)
        y += l.headerHeight

        let bottomH = max(24, bounds.height - y)
        bottomScroll.frame = NSRect(x: 0, y: y, width: w, height: bottomH)
        let textW = max(60, w - Self.padX * 2)
        bottomTextView.textContainer?.containerSize = NSSize(width: textW, height: .greatestFiniteMagnitude)
        let contentH: CGFloat
        if let lm = bottomTextView.layoutManager, let tc = bottomTextView.textContainer {
            lm.ensureLayout(for: tc)
            contentH = ceil(lm.usedRect(for: tc).height) + Self.padY * 2 + 2
        } else {
            contentH = bottomH
        }
        bottomTextView.frame = NSRect(x: 0, y: 0, width: w, height: max(bottomH, contentH))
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
    private let compareView = ScreenTextCompareView()
    private let borderView = OverlayBorderView()
    private var borderLayer: CAShapeLayer { borderView.borderLayer }
    private var isLoadingState = false
    private var inCompareMode = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true

        patchesView.wantsLayer = true
        patchesView.isHidden = true
        addSubview(patchesView)

        compareView.wantsLayer = true
        compareView.isHidden = true
        addSubview(compareView)

        addSubview(borderView)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        patchesView.frame = bounds
        compareView.frame = bounds
        borderView.frame = bounds
        borderView.updatePath()
    }

    func showLoading(image: CGImage) {
        baseImage = image
        isLoadingState = true
        inCompareMode = false
        layer?.cornerRadius = 0
        compareView.clear()
        compareView.isHidden = true
        patchesView.clear()
        patchesView.isHidden = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            patchesView.animator().alphaValue = 0
        }
        patchesView.alphaValue = 0
        borderView.isHidden = false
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
        inCompareMode = false
        layer?.cornerRadius = 0
        compareView.isHidden = true
        borderView.isHidden = false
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

    /// Switches instantly between in-place translated patches and the pure original crop.
    func setInPlaceMode(showOriginal: Bool) {
        inCompareMode = false
        layer?.cornerRadius = 0
        compareView.isHidden = true
        borderView.isHidden = false
        borderView.frame = bounds
        borderView.updatePath()
        patchesView.frame = bounds
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            patchesView.animator().alphaValue = showOriginal ? 0 : 1
        }
        patchesView.isHidden = showOriginal
        patchesView.alphaValue = showOriginal ? 0 : 1
        needsDisplay = true
    }

    func fittingCompareTranslationHeight(text: String, width: CGFloat) -> CGFloat {
        compareView.fittingTranslationHeight(text: text, width: width)
    }

    func showCompare(image: CGImage, selectionSize: CGSize, translatedText: String,
                     layout: ScreenTextCompareLayout, isDark: Bool) {
        inCompareMode = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        patchesView.isHidden = true
        borderView.isHidden = true
        compareView.frame = bounds
        compareView.configure(image: image, selectionSize: selectionSize,
                              translatedText: translatedText, layout: layout, isDark: isDark)
        compareView.isHidden = false
        needsDisplay = true
    }

    func stopLoadingAnimation() {
        borderLayer.removeAllAnimations()
    }

    func clear() {
        baseImage = nil
        isLoadingState = false
        inCompareMode = false
        layer?.cornerRadius = 0
        borderLayer.removeAllAnimations()
        borderLayer.opacity = 0
        borderView.isHidden = false
        patchesView.clear()
        patchesView.isHidden = true
        compareView.clear()
        compareView.isHidden = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !inCompareMode, let img = baseImage, let ctx = NSGraphicsContext.current?.cgContext else { return }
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
