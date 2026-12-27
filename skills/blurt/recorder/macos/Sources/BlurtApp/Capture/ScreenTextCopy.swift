// ⌥C Copy Text from Screen, ⌥T Translate Text from Screen (docs/design/screen-text.md): a crosshair, one drag,
// let go — no dim over the screen, no window to click, no toolbar (as Bob's OCR and ⌘⇧4's drag). The text in the area
// (BlurtCore ScreenText: what the edges cut is left out, wrapped lines are one again, lists, tables and code keep
// their shape) — or its translation — is on the clipboard, and ⌘V'd into the app in front when it is ready by dictation's
// rules (BlurtCore ScreenTextPaste over DictationPastePolicy: also WeChat's input box and other fields Accessibility
// can't read, and an app the user switched to meanwhile, as a dictation's; never a password field, Blurt itself, or a
// focus Accessibility reads as no text field). The clipboard keeps it either way, as Bob's does. No picture is kept,
// no card, no sound; the text goes into the history (BlurtCore ScreenTextHistory: the Screen Text page, Home's
// timeline) for as long as Settings → Screen Text keeps it.
//
// ⌥C and ⌥T end the same way (2026-11-16): pasted into a field, the island's line says so and nothing else shows;
// only on the clipboard, the whole text is in a card under the island too (ScreenTextCard: ×, Copy).
//
// What the island says is true (2026-10-30): "Pasted" only once the field, read back, shows the text
// (DictationInsert.confirmLanding — dictation's landing check); a paste that can't be confirmed (an unreadable field,
// a field that didn't show it within 1.5 s) says "Copied · ⌘V to paste"; no paste says "Copied".
//
// The optional second pass (ScreenTextRefine) reads the same picture again: when it can answer within a moment (this
// Mac's model, warm) the copy waits for it before pasting; otherwise the draft goes at once and the merge replaces it
// on the clipboard only while the clipboard still holds the draft — never something the user copied since.
// Translate: the text, then polish.py's `translate` into Settings → Screen Text → "⌥T translates into" (⌥T's own:
// ScreenTranslateConfig; Auto = your own language ↔ English, anything else into your own, TranslateAutoPair; a fixed
// language always gives that language — a text already in it is copied as it is, and the island says so). The
// direction is decided here from the text's language (BlurtCore TranslateDirection: the local model, asked to pick
// it, gave English back as English), and the model gets one language. By the cloud model when it is set up and ⌥T's
// own cloud switch is on, else this Mac's polish model. "Translating…" in the island meanwhile, then one status line.
import AppKit
import BlurtCore
import Carbon.HIToolbox

final class ScreenTextCopy {
    static let shared = ScreenTextCopy()
    var app: App? { NSApp.delegate as? App }
    static let toastKey = "screen_text"
    private var drag: TextDragPicker?
    /// Monotonic capture sequence so an obsolete async screenshot/OCR callback never clobbers a newer picker or capture.
    private var captureSeq = 0

    /// The clipboard the result goes on: the general one; a test build's own (DictationInsert.pasteboard:
    /// BLURT_TEST_PASTEBOARD, else one of the process's) — a test never touches the user's clipboard.
    static var pasteboard: NSPasteboard { DictationInsert.pasteboard }

    /// The app the key was pressed in (the drag's windows never take the focus from it). The result is pasted into the
    /// app in front when it is ready, also one the user switched to while it was read or translated (as a dictation's,
    /// 2026-10-31); whether it changed is only logged (`app_changed`). nil: the clipboard only (a failed translation's
    /// original, a text already in ⌥T's language).
    struct Target { let pid: pid_t? }

    static func target() -> Target { Target(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier) }

    /// What ScreenTextPaste decides now, from what DictationInsert.situation() reads now (as a dictation's paste does
    /// at its paste: an Electron app's field woken at the key-down is readable by then). Test builds: the test pad when
    /// it is open (a text view of our own, never another app), else the clipboard only. → the decision, the focused
    /// element's role and whether the app in front isn't `t`'s any more (both for the log).
    static func decide(_ t: Target?) -> (decision: ScreenTextPaste.Decision, role: String?, appChanged: Bool) {
        guard let t = t else { return (.copy(reason: "no_target"), nil, false) }
        if DictationInsert.testMode {
            guard DictationTestPad.textView != nil else { return (.copy(reason: "test_mode"), nil, false) }
            return (ScreenTextPaste.decide(.init(hasFrontApp: true, frontIsBlurt: false, secureInput: false, accessibility: true,
                                                 focusIsText: true)), "test_pad", false)
        }
        let now = DictationInsert.situation()
        return (ScreenTextPaste.decide(now.situation), now.focus.role, now.front != nil && now.front?.processIdentifier != t.pid)
    }

    /// Esc on the crosshair (its own key window, or the system-wide Esc): it goes, and so does that Esc — close() doesn't
    /// call the picker's done, which was the only place it was unregistered (Esc stayed Blurt's in every app).
    func cancel() {
        guard let d = drag else { return }
        d.close()
        drag = nil
        unregisterHotkey(.textEsc)
    }

    /// ⌥C / ⌥T's crosshair is up. One screen picker at a time: ⌥A and ⌥R wait until it is done, as this one waits for
    /// theirs (`app.picker`).
    var picking: Bool { drag != nil }

    func hotkey(via: String, translate: Bool = false) {
        guard let app = app, app.resident, app.picker == nil, drag == nil else { return }
        guard Snapper.screenAllowed else {
            emit(["event": "screen_text_failed", "screen_recording": false, "stage": "picker", "translate": translate])
            return ScreenHelp.show(translate ? .translate : .text, grant: .missing)
        }
        if NoteBubble.shared.isOpen { NoteBubble.shared.commit() }
        captureSeq += 1
        ScreenTextCard.shared.close(why: "new_capture")
        ScreenTextOverlay.shared.close(why: "new_capture", notifyCancel: true)
        // the second pass on this Mac (or the translation's model): asked to warm up while the user drags
        ScreenTextOCRWorker.shared.warm()
        if ScreenTextRefine.mode == .local {
            if ScreenTextRefine.installed == true { ScreenTextRefine.shared.warm() } else { ScreenTextRefine.refreshInstalled { if ScreenTextRefine.installed == true { ScreenTextRefine.shared.warm() } } }
        }
        if translate { Self.warmTranslator() }
        // an Electron app's text field is only readable once its tree is asked for (as dictation's key-down does):
        // then the paste can be confirmed
        DictationField.wakeWebAccessibility(NSWorkspace.shared.frontmostApplication)
        let target = Self.target()
        let p = TextDragPicker(use: translate ? .translate : .text) { [weak self] r, displayRect, crop in
            unregisterHotkey(.textEsc)
            self?.drag = nil
            guard let r = r else { return }
            self?.read(r, via: via, translate: translate, target: target, still: crop, displayRect: displayRect)
        }
        drag = p
        registerHotkey(.textEsc, key: kVK_Escape, mods: 0, over: true)      // (the 3-2-1's, a voice note's: theirs again after)
        p.show()
    }

    /// `region`: global top-left points. Tests call it directly (`screentext x,y,w,h [PNG]`, `screentranslate …`).
    func read(_ region: CGRect, via: String, translate: Bool = false, target: Target? = nil, still: CGImage? = nil,
              displayRect: NSRect? = nil) {
        captureSeq += 1
        let seq = captureSeq
        let t0 = CACurrentMediaTime()
        let inPlaceMode = translate && Self.translateConfig.displayMode == .inPlace
        let overlayRect: NSRect = {
            if still != nil, let r = displayRect { return r }
            let raw = toNS(region)
            let center = NSPoint(x: raw.midX, y: raw.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
                let clipped = raw.intersection(screen.frame)
                if !clipped.isEmpty { return clipped }
            }
            return raw
        }()
        // In-place async recapture (multi-monitor / slow still): capture the exact overlayRect so pixels map 1:1 without distortion.
        let captureRegion = inPlaceMode ? toCG(overlayRect).integral : region
        // the drag's own still when it has one (what the user saw), else a capture of the region
        let take: (@escaping (CGImage?, CGFloat) -> Void) -> Void = { f in
            if let s = still { f(s, 2) } else { captureStill(rect: captureRegion, showsCursor: false, completion: f) }
        }
        take { [weak self] img, _ in
            guard let self = self, self.captureSeq == seq, self.drag == nil else { return }
            guard let img = img else { return snapper.snapFailed(use: translate ? .translate : .text) }
            let words = Array(DictationVocabulary.shared.active().prefix(100).map(\.term))
            let shot = CACurrentMediaTime()
            // Seamless handoff from TextDragPicker: immediately show the exact same selection frame with
            // centered "Translating…" BEFORE the picker closes (zero flicker, zero gap during Vision OCR).
            if inPlaceMode { island.dropToasts(key: Self.toastKey) }
            let preloadToken: Int? = inPlaceMode ? ScreenTextOverlay.shared.showLoading(frame: overlayRect, image: img) {} : nil
            // a busy Mac can take half a minute (measured 35 s at a load of 600): said once it's longer than a moment
            // (in place, the frame over the text says it already)
            var done = false
            if !inPlaceMode {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard !done, self?.captureSeq == seq else { return }
                    var t = Island.Toast(text: Loc.t("capture.text.reading", table: "Capture"), actionTitle: nil, action: nil)
                    t.key = Self.toastKey
                    t.working = true
                    t.seconds = Self.translateBudget
                    island.toast(t)
                }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let got = Result { try Self.read(img, words: words) }
                DispatchQueue.main.async {
                    done = true
                    guard self.captureSeq == seq else { return }
                    // User dismissed the loading frame during OCR (Esc / click outside / new capture): stop quietly.
                    if let tok = preloadToken, !ScreenTextOverlay.shared.isActive(token: tok) { return }
                    let r = try? got.get()
                    let text = r?.text ?? ""
                    var ev: [String: Any] = ["event": "screen_text", "via": via, "chars": text.count, "lines": text.split(separator: "\n").count,
                                             "capture_ms": Int((shot - t0) * 1000), "vision_ms": r?.ms ?? 0,
                                             "second_read": r?.secondRan ?? false, "second_kept": r?.secondKept ?? false,
                                             "ms": Int((CACurrentMediaTime() - t0) * 1000), "translate": translate,
                                             "target": target != nil]
                    if inPlaceMode { ev["display"] = "in_place" }
                    if ProcessInfo.processInfo.environment["BLURT_TEST_COMMANDS"] == "1" { ev["text"] = text }   // never in a real run's log
                    if let how = r?.recovered { ev["recovered"] = how }
                    if case .failure(let e) = got { ev["error"] = "\((e as NSError).domain) \((e as NSError).code)" }
                    emit(ev)
                    guard r != nil else {
                        if let tok = preloadToken { ScreenTextOverlay.shared.close(why: "read_failed", token: tok) }
                        island.toast(Loc.t("capture.text.read_failed", table: "Capture"), key: Self.toastKey, icon: .warning)
                        return
                    }
                    guard !text.isEmpty else {
                        if let tok = preloadToken { ScreenTextOverlay.shared.close(why: "no_text", token: tok) }
                        island.toast(Loc.t("capture.text.none", table: "Capture"), key: Self.toastKey, seconds: 3)
                        return
                    }
                    if inPlaceMode, r?.document == nil, let tok = preloadToken { ScreenTextOverlay.shared.close(why: "no_layout", token: tok) }
                    if inPlaceMode, let doc = r?.document {
                        self.translate(text, image: img, target: nil,
                                       inPlace: InPlaceContext(document: doc, rect: overlayRect, image: img, existingToken: preloadToken))
                    } else if translate {
                        self.translate(text, image: img, target: target)
                    } else {
                        self.copy(text, image: img, target: target)
                    }
                }
            }
        }
    }

    /// One reading of the picture. `document` (where each line sits, for the translation in place) is nil when only the
    /// way round a failing Vision could read it.
    private struct Read {
        var text: String, document: ScreenTextDocument?, ms: Int, secondRan: Bool, secondKept: Bool, recovered: String?
    }

    /// In the warm worker; when Vision fails there, the worker goes (the failure stays with its process) and
    /// ScreenText.reading gets past it. Off the main thread.
    private static func read(_ image: CGImage, words: [String]) throws -> Read {
        if let r = try? ScreenTextOCRWorker.shared.document(in: image, words: words) {
            return Read(text: r.document.text, document: r.document, ms: r.ms, secondRan: r.second.ran, secondKept: r.second.kept, recovered: nil)
        }
        ScreenTextOCRWorker.shared.stopIfIdle()
        let r = try ScreenText.reading(of: image, words: words, apart: ScreenTextApart.read)
        return Read(text: r.text, document: nil, ms: r.ms, secondRan: r.secondRan, secondKept: r.secondKept, recovered: r.recovered ?? "in_app")
    }

    // MARK: copy

    private func copy(_ draft: String, image: CGImage, target: Target?) {
        let refine = ScreenTextRefine.shared
        var entry: String?
        let said = { [weak self] (t: String, o: ScreenTextPaste.Outcome) in
            island.toast(Loc.t(ScreenTextPaste.lineKey(o, translate: false), table: "Capture"), key: Self.toastKey, icon: .check,
                         seconds: o == .unconfirmed ? 5 : 2)
            if ScreenTextPaste.showsCard(o) { ScreenTextCard.shared.show(t) }
            entry = self?.remember(ScreenTextEntry(translated: false, text: t, outcome: o.rawValue))
        }
        // pasting: wait for a second pass that can answer at once, so the field gets the better text
        if ScreenTextRefine.quick, Self.decide(target).decision == .paste {
            var sent = false
            let send: (String) -> Void = { [weak self] t in
                guard !sent else { return }
                sent = true
                self?.deliver(t, target: target) { said(t, $0) }
            }
            refine.read(image: image, draft: draft) { r in send((r?["text"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? draft) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { send(draft) }
            return
        }
        let changeCount = deliver(draft, target: target) { said(draft, $0) }
        refine.read(image: image, draft: draft) { r in
            guard let t = r?["text"] as? String, !t.isEmpty, t != draft else { return }
            let pb = Self.pasteboard
            // only over our own draft: anything copied since is the user's
            guard pb.changeCount == changeCount else { return emit(["event": "screen_text_refine_applied", "applied": false, "why": "clipboard_changed"]) }
            pb.clearContents()
            pb.setString(t, forType: .string)
            if ScreenTextCard.shared.shown, ScreenTextCard.shared.text == draft.trimmingCharacters(in: .whitespacesAndNewlines) {
                ScreenTextCard.shared.show(t)
            }
            if let id = entry { ScreenTextHistory.shared.update(id, text: t) }
            var ev: [String: Any] = ["event": "screen_text_refine_applied", "applied": true]
            if ProcessInfo.processInfo.environment["BLURT_TEST_COMMANDS"] == "1" { ev["text"] = t }
            emit(ev)
        }
    }

    /// `text` on the clipboard, and ⌘V'd into the app in front when ScreenTextPaste says so → the clipboard's
    /// changeCount. `done` (main queue) gets what became of it — for a paste once the field, read back, shows the
    /// text, or once that can't be told (DictationInsert.confirmLanding; at most 1.5 s).
    @discardableResult
    private func deliver(_ text: String, target: Target?, done: @escaping (ScreenTextPaste.Outcome) -> Void) -> Int {
        let pb = Self.pasteboard
        let (decision, role, appChanged) = Self.decide(target)
        var pasted = false
        // the field as it is before the paste (dictation's way): read back after it, it says whether the text went in
        var field: DictationField?, before: (text: String, selection: NSRange)?
        if decision == .paste {
            field = DictationField.focused()
            before = field?.read()
            pasted = DictationInsert.pasteKeeping(text, on: pb)
        } else {
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        let count = pb.changeCount
        let t0 = CACurrentMediaTime()
        let finish = { (seen: Double?) in
            let o = ScreenTextPaste.outcome(pasted: pasted, seen: seen != nil)
            var ev: [String: Any] = ["event": "screen_text_delivered", "outcome": o.rawValue, "typed": o == .pasted,
                                     "pasted": pasted, "role": role ?? NSNull(), "readable": before != nil,
                                     "chars": text.count, "confirm_ms": Int((CACurrentMediaTime() - t0) * 1000),
                                     "app_changed": appChanged]
            if case .copy(let why) = decision { ev["why"] = why }
            emit(ev)
            done(o)
        }
        if pasted, let f = field, let b = before {
            DictationInsert.confirmLanding(text, field: f, before: b) { finish($0) }
        } else {
            finish(nil)
        }
        return count
    }

    // MARK: history

    /// How long the history keeps what was read (record.screen_text.history_days: 7, 30 — the default —, -1 forever,
    /// 0 not kept).
    static var historyDays: Int { (recordConfig()["screen_text"] as? [String: Any])?["history_days"] as? Int ?? ScreenTextHistory.defaultDays }
    static func setHistoryDays(_ d: Int) {
        var o = recordConfig()["screen_text"] as? [String: Any] ?? [:]
        o["history_days"] = d == ScreenTextHistory.defaultDays ? nil : d
        setRecordConfig("screen_text", o)
        DispatchQueue.global(qos: .utility).async {
            ScreenTextHistory.shared.prune(days: d)
            DispatchQueue.main.async { NotificationCenter.default.post(name: .blurtScreenTextChanged, object: nil) }
        }
    }

    /// The result into the history, with the app in front now → its id (nil: the history keeps nothing).
    @discardableResult
    func remember(_ e: ScreenTextEntry) -> String? {
        let days = Self.historyDays
        guard days != 0 else { return nil }
        var e = e
        if let a = NSWorkspace.shared.frontmostApplication, a.bundleIdentifier != Bundle.main.bundleIdentifier {
            e.app = a.localizedName
            e.bundle = a.bundleIdentifier
        }
        ScreenTextHistory.shared.append(e, days: days)
        NotificationCenter.default.post(name: .blurtScreenTextChanged, object: nil)
        return e.id
    }

    // MARK: translate

    /// When this run asked polish-serve to start (⌥T's key-down): the translation waits for it from then, rather than
    /// loading a second copy of the model through the CLI.
    private static var warmSpawned: CFTimeInterval?
    /// How long a translation waits for a server it started (its run file appears ~0.7 s after the spawn with a warm uv
    /// cache; the model loads after — the request's own allowance covers that).
    static let serverWait: CFTimeInterval = 4

    /// ⌥T's settings (record.screen_text.translate): its target and its cloud switch.
    static var translateConfig: ScreenTranslateConfig {
        ScreenTranslateConfig(json: (recordConfig()["screen_text"] as? [String: Any])?["translate"] as? [String: Any])
    }
    static func setTranslateConfig(_ c: ScreenTranslateConfig) {
        var o = recordConfig()["screen_text"] as? [String: Any] ?? [:]
        o["translate"] = c.json
        setRecordConfig("screen_text", o)
    }
    /// The first launch with ⌥T's own settings (2026-10-30): Auto, the cloud switch as dictation's was.
    static func migrateTranslateConfig() {
        guard (recordConfig()["screen_text"] as? [String: Any])?["translate"] == nil else { return }
        setTranslateConfig(ScreenTranslateConfig.migrated(from: Dictation.translateConfig))
        emit(["event": "screen_translate_migrated", "cloud": Dictation.translateConfig.cloud])
    }
    /// The cloud model ⌥T translates with: the Translate job's (Settings → Models), nil when it runs on this Mac.
    static var translateCloud: [String: Any]? { CloudStore.payload(.translate) }
    /// Something can translate: a cloud model or a local one (else ⌥T says what it needs; Home and the first run say it first).
    static var canTranslate: Bool { translateCloud != nil || Dictation.shared.polishModel != nil }

    static func warmTranslator() {
        if let cloud = translateCloud {
            FastCloudTranslator.shared.prewarm(cloudPayload: cloud)
            return
        }
        guard translateConfig.engine == .model, !WarmServer.running("polish-serve") else { return }
        if WarmSpawn.start("polish.py", ["serve", "--preload"], server: "polish-serve") != nil { warmSpawned = CACurrentMediaTime() }
    }

    /// How long a translation can take at most: the wait for a server this press started, the server's allowance, and
    /// the CLI's when there was no server. "Translating…" stays up that long (it went at 30 s while a cold model's
    /// translation landed at 42 s: the island said nothing for 12 s and looked failed).
    static let serverAllowance: Double = 40
    static let cliAllowance: Double = 60
    static var translateBudget: Double { serverWait + serverAllowance + cliAllowance + 5 }
    /// After this long, the line says "Still translating…" (a cold model; the spinner alone looked stuck).
    static let stillAfter: Double = 12

    /// Context for rendering an ⌥T translation directly over the selected region (no clipboard, no history).
    private struct InPlaceContext {
        let document: ScreenTextDocument
        let rect: NSRect
        let image: CGImage
        /// Pre-opened loading overlay token handed off seamlessly from `TextDragPicker` (nil on retry).
        var existingToken: Int? = nil
    }

    /// Translations under way (quitting waits for them a moment: Captures.prepareForQuit), with their original text:
    /// one the quit cut short is kept in the history as the text read, marked interrupted (it went without a trace).
    /// In-place translations never enter history even if interrupted at quit.
    private(set) var inFlight: [Int: (text: String, into: String, inPlace: Bool)] = [:]
    private var inFlightTasks: [Int: Task<Void, Never>] = [:]
    private var nextFlight = 0

    /// A translation the quit didn't wait for: what was read goes into the history, marked interrupted (its row says
    /// so and offers Translate Again). In-place translations are closed cleanly and never written to history.
    func keepInterrupted() {
        ScreenTextOverlay.shared.close(why: "quit")
        ScreenTextOCRWorker.shared.stop()
        inFlightTasks.values.forEach { $0.cancel() }
        inFlightTasks.removeAll()
        var keptCount = 0
        for (_, f) in inFlight.sorted(by: { $0.key < $1.key }) where !f.inPlace {
            remember(ScreenTextEntry(translated: false, text: f.text, target: f.into, outcome: ScreenTextEntry.interrupted))
            keptCount += 1
        }
        if keptCount > 0 { emit(["event": "screen_translate_interrupted", "count": keptCount]) }
        inFlight.removeAll()
    }

    /// The Text & Translation page's Translate Again (an interrupted entry): the text as read, translated as a fresh
    /// ⌥T's would be, onto the clipboard only (no field is waiting for it).
    func translateAgain(_ text: String) {
        Self.warmTranslator()
        translate(text, image: nil, target: nil)
    }

    private func translate(_ text: String, image: CGImage?, target: Target?, inPlace: InPlaceContext? = nil) {
        let working = { (key: String) in
            var t = Island.Toast(text: Loc.t(key, table: "Capture"), actionTitle: nil, action: nil)
            t.key = Self.toastKey
            t.working = true
            t.seconds = Self.translateBudget
            island.toast(t)
        }
        if inPlace == nil {
            working("capture.text.translating")
        } else {
            island.dropToasts(key: Self.toastKey)
        }
        let cloud = Self.translateCloud
        // "⌥T translates into": Auto (your own language ↔ the other one, "auto:H|O"), or a language — always that
        // language: a text already in it comes back as it is (`X|keep`, 2026-10-30)
        let setting = Self.translateConfig.target
        let detected = TranslateDirection.language(of: text)
        let into: String
        switch TranslateDirection.plan(setting, detected: detected, pair: TranslateTargets.pair) {
        case .already(let x):
            emit(["event": "screen_translate", "ok": true, "ms": 0, "detected": detected ?? NSNull(), "already": x.rawValue])
            return alreadyIn(x, text, inPlace: inPlace != nil, overlayToken: inPlace?.existingToken)
        case .send(let r): into = r
        }
        let flight = nextFlight
        nextFlight += 1
        inFlight[flight] = (text, into, inPlace != nil)
        let cancelOverlay = { [weak self] in
            guard let self = self else { return }
            self.inFlightTasks.removeValue(forKey: flight)?.cancel()
            if self.inFlight.removeValue(forKey: flight) != nil {
                island.dropToasts(key: Self.toastKey)
                emit(["event": "screen_translate_cancelled", "display": "in_place"])
            }
        }
        let overlayToken: Int? = inPlace.map { ctx in
            if let tok = ctx.existingToken, ScreenTextOverlay.shared.attachCancelHandler(token: tok, onCancel: cancelOverlay) {
                return tok
            }
            return ScreenTextOverlay.shared.showLoading(frame: ctx.rect, image: ctx.image, onCancel: cancelOverlay)
        }
        let engine = Self.translateConfig.engine
        let hasLocalPolish = Dictation.shared.polishModel != nil
        let t0 = CACurrentMediaTime()
        // a cold model: the line says it is still at it (in-place mode updates the centered pill; copy mode updates the island)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stillAfter) { [weak self] in
            guard self?.inFlight[flight] != nil else { return }
            if let tok = overlayToken {
                ScreenTextOverlay.shared.setLoadingText(Loc.t("capture.text.still_translating", table: "Capture"), token: tok)
            } else if island.toastLive(key: Self.toastKey) {
                working("capture.text.still_translating")
            }
        }
        // the server this press started: wait for it (from the key-down), not the CLI — the dogfood's first ⌥T after
        // every launch checked once, found nothing yet, and fell to the CLI
        let until = Self.warmSpawned.map { $0 + Self.serverWait } ?? 0
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            var r: [String: Any]?
            var serverTimedOut = false
            var usedEngine = "polish"
            var appleNeedsDownload = false

            // 1. Apple on-device neural translation (macOS 15+, ~50–250 ms offline, 1:1 batch aligned).
            if engine == .apple, !Task.isCancelled,
               let pair = ScreenTextFastCore.resolveLanguagePair(request: into, detected: detected) {
                let plan = inPlace.map { ScreenTextFastCore.appleBatchPlan(for: $0.document) }
                    ?? ScreenTextFastCore.appleBatchPlan(forPlainText: text)
                let appleOutcome = await AppleSystemTranslator.shared.translate(
                    plan: plan, sourceCode: pair.source, targetCode: pair.target, sampleText: text
                )
                switch appleOutcome {
                case .success(let outText, _, let eng, let model):
                    usedEngine = eng
                    r = ["ok": true, "text": outText, "cloud": false, "model": model ?? "apple-translation"]
                case .unavailable(let needsDownload):
                    appleNeedsDownload = needsDownload
                case .failed:
                    break
                }
            }

            // 2. Native Swift HTTP/2 Cloud translator (pre-warmed TLS, parallel blocks, SSE progressive streaming).
            if r == nil, !Task.isCancelled, let cloud = cloud {
                let cloudOutcome: FastTranslateOutcome
                if let ctx = inPlace, let tok = overlayToken {
                    let doc = ctx.document
                    let img = ctx.image
                    cloudOutcome = await FastCloudTranslator.shared.translateDocument(doc, target: into, cloudPayload: cloud) { partialBlocks, streamPartial in
                        guard !Task.isCancelled else { return }
                        let partialPatches = Self.buildProgressivePatches(
                            document: doc, image: img, partialBlocks: partialBlocks, streamPartialText: streamPartial
                        )
                        guard !partialPatches.isEmpty else { return }
                        DispatchQueue.main.async {
                            ScreenTextOverlay.shared.showPartialResult(token: tok, patches: partialPatches, imageSize: doc.imageSize)
                        }
                    }
                } else {
                    cloudOutcome = await FastCloudTranslator.shared.translatePlainText(text, target: into, cloudPayload: cloud)
                }

                switch cloudOutcome {
                case .success(let outText, _, let eng, let model):
                    usedEngine = eng
                    r = ["ok": true, "text": outText, "cloud": true, "model": model ?? ""]
                case .failed(let code, let err):
                    if code == "cancelled" { return }
                    // If no local polish model is installed to fall back on, report the cloud error directly without spawning Python.
                    if !hasLocalPolish {
                        usedEngine = "cloud_fast"
                        r = ["ok": false, "code": code, "cloud_error": err]
                    }
                case .unavailable:
                    break
                }
            }

            // 3. Fallback: local MLX model via warm polish-serve or polish.py CLI (unchanged upstream behavior).
            if r == nil, !Task.isCancelled {
                while !WarmServer.running("polish-serve") && CACurrentMediaTime() < until && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if WarmServer.running("polish-serve") && !Task.isCancelled {
                    var req: [String: Any] = ["cmd": "translate", "text": text, "target": into]
                    if let c = cloud { req["cloud"] = c }
                    let c0 = CACurrentMediaTime()
                    r = WarmServer.call("polish-serve", req, timeout: Self.serverAllowance) { _ in
                        !WarmServer.running("polish-serve") || Task.isCancelled
                    }.answer
                    serverTimedOut = r == nil && WarmServer.running("polish-serve") && CACurrentMediaTime() - c0 >= Self.serverAllowance - 1
                }
                if r == nil && !serverTimedOut && !Task.isCancelled {
                    var o: [String: Any] = ["text": text, "target": into]
                    if let c = cloud { o["cloud"] = c }
                    let body = try? JSONSerialization.data(withJSONObject: o)
                    do {
                        r = try await ScriptRunner.shared.json("polish.py", ["translate", "--stdin"], stdin: body, timeout: Self.cliAllowance)
                    } catch ScriptError.failed(_, let stdout, _) {
                        r = Scripts.json(stdout)
                    } catch {}
                }
            }

            guard !Task.isCancelled else { return }
            let rawOut = (r?["ok"] as? Bool == true ? r?["text"] as? String : nil) ?? ""
            let out = rawOut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : rawOut
            let kept = out.isEmpty ? nil : DictationTranslateRoute.keptAsIs(request: into, source: text, output: out)
            let alignedItems: [ScreenTextAlignedItem] = (inPlace != nil && !out.isEmpty && kept == nil)
                ? ScreenTextInPlace.align(document: inPlace!.document, translated: out)
                : []
            let patches: [ScreenTextPatch] = alignedItems.isEmpty
                ? []
                : ScreenTextInPlace.buildPatches(from: alignedItems, image: inPlace!.image)
            let bilingualPairs: [ScreenTextBilingualPair] = alignedItems.isEmpty
                ? []
                : ScreenTextInPlace.bilingualPairs(from: alignedItems)
            let finalR = r
            let finalTimedOut = serverTimedOut
            let finalEngine = usedEngine
            let finalAppleNeedsDownload = appleNeedsDownload
            DispatchQueue.main.async {
                self.inFlightTasks.removeValue(forKey: flight)
                // quitting kept it as interrupted already, or user cancelled the loading overlay: nothing more to say
                guard self.inFlight.removeValue(forKey: flight) != nil else { return }
                let usable = !out.isEmpty && (inPlace == nil || kept != nil || !patches.isEmpty)
                var ev: [String: Any] = ["event": "screen_translate", "ok": usable, "ms": Int((CACurrentMediaTime() - t0) * 1000),
                                         "cloud": finalR?["cloud"] ?? NSNull(), "model": finalR?["model"] ?? NSNull(), "target": into,
                                         "detected": detected ?? NSNull(), "already": kept?.rawValue ?? NSNull(),
                                         "engine": finalEngine, "server_timed_out": finalTimedOut]
                if inPlace != nil { ev["display"] = "in_place" }
                if finalAppleNeedsDownload { ev["apple_pack_missing"] = true }
                if let e = finalR?["cloud_error"] { ev["cloud_error"] = e }
                if ProcessInfo.processInfo.environment["BLURT_TEST_COMMANDS"] == "1" { ev["text"] = out }
                emit(ev)
                guard usable else {
                    if finalTimedOut { return self.failed(text, image: image, target: target, inPlace: inPlace, overlayToken: overlayToken) }
                    let why = TranslateFailure(finalR?["code"] as? String)
                    // nothing here can translate (no cloud model, no local one downloaded yet): say what it takes, with
                    // the way there — "failed" with Try Again would only fail again
                    if why == .noModel {
                        return self.needsModel(inPlace: inPlace != nil, overlayToken: overlayToken,
                                               appleNeedsDownload: finalAppleNeedsDownload)
                    }
                    guard cloud == nil, why == .other else {
                        return self.failed(text, image: image, target: target, why: why, inPlace: inPlace, overlayToken: overlayToken)
                    }
                    if inPlace != nil { ScreenTextOverlay.shared.close(why: "failed", token: overlayToken) }
                    let seqAtRefresh = self.captureSeq
                    return Dictation.shared.refreshPolishModel {
                        // A newer capture or picker started while refreshing: never clobber its overlay or toast.
                        if inPlace != nil,
                           self.captureSeq != seqAtRefresh || self.drag != nil || ScreenTextOverlay.shared.shown || !self.inFlight.isEmpty {
                            return
                        }
                        if Dictation.shared.polishModel == nil {
                            self.needsModel(inPlace: inPlace != nil, overlayToken: overlayToken,
                                            appleNeedsDownload: finalAppleNeedsDownload)
                        } else {
                            self.failed(text, image: image, target: target, inPlace: inPlace, overlayToken: overlayToken)
                        }
                    }
                }
                if let x = kept { return self.alreadyIn(x, text, inPlace: inPlace != nil, overlayToken: overlayToken) }
                if let ctx = inPlace, let tok = overlayToken {
                    guard !App.terminating, ScreenTextOverlay.shared.isActive(token: tok) else { return }
                    island.dropToasts(key: Self.toastKey)
                    ScreenTextOverlay.shared.showResult(token: tok, patches: patches, bilingualPairs: bilingualPairs,
                                                        imageSize: ctx.document.imageSize, translatedText: out)
                    return
                }
                // the translation is on the clipboard (and pasted by dictation's rules), the island's one line says what
                // became of it, and when it went nowhere else the card under the island shows it whole, with Copy
                self.deliver(out, target: target) { o in
                    island.toast(Loc.t(ScreenTextPaste.lineKey(o, translate: true), table: "Capture"), key: Self.toastKey,
                                 icon: .check, seconds: 5)
                    if ScreenTextPaste.showsCard(o) { ScreenTextCard.shared.show(out) }
                    self.remember(ScreenTextEntry(translated: true, text: out, source: text, target: into, outcome: o.rawValue))
                }
            }
        }
        inFlightTasks[flight] = task
    }

    /// Builds progressive patches for completed parallel blocks or partial SSE streaming text.
    private static func buildProgressivePatches(document: ScreenTextDocument, image: CGImage,
                                                partialBlocks: [Int: String], streamPartialText: String?) -> [ScreenTextPatch] {
        if !partialBlocks.isEmpty {
            let sortedIndices = partialBlocks.keys.sorted().filter { $0 >= 0 && $0 < document.blocks.count }
            guard !sortedIndices.isEmpty else { return [] }
            let subsetBlocks = sortedIndices.map { document.blocks[$0] }
            let subsetText = sortedIndices.compactMap { partialBlocks[$0] }.joined(separator: "\n\n")
            let subsetDoc = ScreenTextDocument(imageSize: document.imageSize,
                                               text: subsetBlocks.map(\.text).joined(separator: "\n\n"),
                                               blocks: subsetBlocks)
            let aligned = ScreenTextInPlace.align(document: subsetDoc, translated: subsetText)
            return aligned.isEmpty ? [] : ScreenTextInPlace.buildPatches(from: aligned, image: image)
        }
        guard let streamText = streamPartialText, !streamText.isEmpty else { return [] }
        if document.blocks.count == 1, let only = document.blocks.first, only.segments.count > 1 {
            let lines = streamText.split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let count = min(lines.count, only.segments.count)
            guard count > 0 else { return [] }
            let subSegs = Array(only.segments.prefix(count))
            let subBox = subSegs.dropFirst().reduce(subSegs[0].box) { $0.union($1.box) }
            let subBlock = ScreenTextBlock(kind: only.kind, box: subBox, segments: subSegs)
            let subDoc = ScreenTextDocument(imageSize: document.imageSize, text: subBlock.text, blocks: [subBlock])
            let aligned = ScreenTextInPlace.align(document: subDoc, translated: lines.prefix(count).joined(separator: "\n"))
            return aligned.isEmpty ? [] : ScreenTextInPlace.buildPatches(from: aligned, image: image)
        }
        let aligned = ScreenTextInPlace.align(document: document, translated: streamText)
        return aligned.isEmpty ? [] : ScreenTextInPlace.buildPatches(from: aligned, image: image)
    }

    /// The translation failed: in copy mode the original is copied; in in-place mode the clipboard and history stay untouched.
    /// `why`: the cloud's key refused (Settings, not Try Again), out of quota, unreachable — said in the line.
    private func failed(_ text: String, image: CGImage?, target: Target?, why: TranslateFailure = .other,
                        inPlace: InPlaceContext? = nil, overlayToken: Int? = nil) {
        let showToast = { (key: String) in
            if why.needsSettings {
                return island.toast(Loc.t(key, table: "Capture"), key: Self.toastKey, icon: .warning, seconds: 8,
                                    actionTitle: Loc.t("dictation.translate.toast.setup", table: "Dictation"), action: {
                    AppEnvironment.settings?.show(pane: "speech/speech.services")
                })
            }
            island.toast(Loc.t(key, table: "Capture"), key: Self.toastKey, icon: .warning, seconds: 8,
                         actionTitle: Loc.t("capture.text.try_again", table: "Capture"), action: { [weak self] in
                guard let self = self else { return }
                emit(["event": "screen_translate_retry"])
                self.cancel()
                self.captureSeq += 1
                Self.warmTranslator()
                let retryInPlace = inPlace.map { InPlaceContext(document: $0.document, rect: $0.rect, image: $0.image, existingToken: nil) }
                self.translate(text, image: image, target: target, inPlace: retryInPlace)
            })
        }
        if inPlace != nil {
            ScreenTextOverlay.shared.close(why: "failed", token: overlayToken)
            let key = [TranslateFailure.key: "capture.text.translate_key_in_place",
                       .quota: "capture.text.translate_quota_in_place",
                       .offline: "capture.text.translate_offline_in_place"][why] ?? "capture.text.translate_failed_in_place"
            showToast(key)
            return
        }
        let key = [TranslateFailure.key: "capture.text.translate_key", .quota: "capture.text.translate_quota",
                   .offline: "capture.text.translate_offline"][why] ?? "capture.text.translate_failed"
        deliver(text, target: nil) { _ in showToast(key) }
    }

    /// No model to translate with: where to get one (Settings → Models, or Settings → Text & Translation for Apple pack).
    private func needsModel(inPlace: Bool = false, overlayToken: Int? = nil, appleNeedsDownload: Bool = false) {
        if inPlace { ScreenTextOverlay.shared.close(why: "no_model", token: overlayToken) }
        emit(["event": "screen_translate_unavailable", "apple_needs_download": appleNeedsDownload])
        let msgKey = appleNeedsDownload ? "capture.text.translate_apple_pack" : "capture.text.translate_needs_model"
        let pane = appleNeedsDownload ? "screentext/screentext.translate_engine" : "speech/speech.services"
        island.toast(Loc.t(msgKey, table: "Capture"), key: Self.toastKey, icon: .warning, seconds: 8,
                     actionTitle: Loc.t("dictation.translate.toast.setup", table: "Dictation"), action: {
            AppEnvironment.settings?.show(pane: pane)
        })
    }

    /// A fixed language the text is in already: in copy mode the original is copied; in in-place mode neither clipboard nor history is touched.
    private func alreadyIn(_ setting: DictationTranslateTarget, _ text: String, inPlace: Bool = false, overlayToken: Int? = nil) {
        if inPlace {
            ScreenTextOverlay.shared.close(why: "already", token: overlayToken)
            island.toast(Loc.t("capture.text.already_in_place", table: "Capture", Dictation.languageName(setting)),
                         key: Self.toastKey, icon: .check, seconds: 4)
            return
        }
        deliver(text, target: nil) { [weak self] o in
            self?.remember(ScreenTextEntry(translated: false, text: text, outcome: o.rawValue))
            island.toast(Loc.t(ScreenTextPaste.lineKey(.alreadyInTarget, translate: true), table: "Capture", Dictation.languageName(setting)),
                         key: Self.toastKey, icon: .check, seconds: 5)
        }
    }
}

// MARK: - The drag

/// A crosshair and the loupe (Loupe.swift) until the drag starts, as Bob's: transparent windows over every screen take
/// the mouse, invisible until the screen's stills are in (so no still holds the picker itself); the selection is the
/// one solid line every area picker draws (BrandColor.Island.selection) with a faint fill of it, the same while it is
/// drawn and after; the loupe's label says the point, then the selection's size. Letting go reads the selection from
/// the same still (what the user saw, no second capture); Esc or a click without a drag cancels.
final class TextDragPicker {
    private var windows: [KeyWindow] = []
    private let done: (CGRect?, NSRect?, CGImage?) -> Void
    /// ⌥C's or ⌥T's: what a stale grant's line names
    private let use: ScreenHelp.Use
    private var finished = false
    var start: NSPoint?
    var current: NSPoint?
    /// the pointer, global AppKit points
    var pointer = NSEvent.mouseLocation
    let stills = LoupeStills()
    var selection: NSRect? {
        guard let a = start, let b = current else { return nil }
        // Whole-point coordinates so the drag border, LoupeStills crop, and ScreenTextOverlay panel align 1:1 on Retina.
        let minX = min(a.x, b.x).rounded(.down)
        let minY = min(a.y, b.y).rounded(.down)
        let maxX = max(a.x, b.x).rounded(.up)
        let maxY = max(a.y, b.y).rounded(.up)
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    init(use: ScreenHelp.Use = .text, done: @escaping (CGRect?, NSRect?, CGImage?) -> Void) { self.use = use; self.done = done }

    func show() {
        for screen in NSScreen.screens {
            let w = KeyWindow(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            w.level = .screenSaver
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.ignoresMouseEvents = false
            w.acceptsMouseMovedEvents = true
            w.alphaValue = 0
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let v = TextDragView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.picker = self
            w.contentView = v
            w.setFrame(screen.frame, display: false)
            w.orderFrontRegardless()
            windows.append(w)
        }
        stills.capture(NSScreen.screens) { [weak self] in
            guard let self = self, !self.finished else { return }
            self.windows.forEach { $0.alphaValue = 1 }
            self.redraw()
            // no still at all with Screen Recording allowed: a stale grant, said before the drag
            Snapper.checkStills(self.stills.stills.count, use: self.use) { [weak self] in
                guard let self = self, !self.finished else { return }
                self.start = nil
                self.finish()
            }
        }
        // the key window under the pointer takes Esc without activating Blurt; the crosshair from the first move
        windows.first { $0.frame.contains(NSEvent.mouseLocation) }?.makeKey()
        NSCursor.crosshair.push()
        emit(["event": "screen_text_picker", "screens": windows.count])
    }

    func moved(to p: NSPoint) {
        let old = pointer
        pointer = p
        for w in windows {
            guard let v = w.contentView else { continue }
            if selection != nil { v.needsDisplay = true; continue }
            v.setNeedsDisplay(Loupe.frame(for: old, in: v).insetBy(dx: -12, dy: -12))
            v.setNeedsDisplay(Loupe.frame(for: p, in: v).insetBy(dx: -12, dy: -12))
        }
    }

    func redraw() { windows.forEach { $0.contentView?.needsDisplay = true } }

    func finish() {
        let r = selection
        guard let s = r, s.width >= 4, s.height >= 4 else {
            close()
            return done(nil, nil, nil)
        }
        var finalRect = s
        var crop = stills.crop(s)
        // Edge-of-screen drags can overshoot a display bound by <= 2 pt: clamp to that display's still
        // so in-place mode keeps the zero-flicker handoff instead of falling back to an async recapture.
        if crop == nil, let st = stills.still(at: NSPoint(x: s.midX, y: s.midY)) {
            let clipped = s.intersection(st.frame)
            if clipped.width >= 4, clipped.height >= 4,
               s.width - clipped.width <= 2, s.height - clipped.height <= 2,
               let c = stills.crop(clipped) {
                finalRect = clipped
                crop = c
            }
        }
        // When the frozen still is already captured, hand off BEFORE ordering out the picker windows so
        // in-place mode keeps the selection box on screen continuously with zero blink or disappearance.
        if crop != nil {
            done(toCG(finalRect).integral, finalRect, crop)
            close()
        } else {
            close()
            done(toCG(finalRect).integral, finalRect, nil)
        }
    }

    func close() {
        guard !finished else { return }
        finished = true
        stills.cancel()
        NSCursor.pop()
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
    }
}

final class TextDragView: NSView {
    weak var picker: TextDragPicker?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func keyDown(with event: NSEvent) { if event.keyCode == UInt16(kVK_Escape) { picker?.close(); ScreenTextCopy.shared.cancel() } }

    private func global(_ e: NSEvent) -> NSPoint { window!.convertPoint(toScreen: e.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { NSCursor.crosshair.set(); picker?.moved(to: global(event)) }
    override func mouseDown(with event: NSEvent) { picker?.start = global(event); picker?.current = global(event); picker?.moved(to: global(event)) }
    override func mouseDragged(with event: NSEvent) { picker?.current = global(event); picker?.moved(to: global(event)) }
    override func mouseUp(with event: NSEvent) { picker?.current = global(event); picker?.finish() }

    override func draw(_ dirty: NSRect) {
        guard let p = picker, let w = window else { return }
        if let s = p.selection {
            let r = s.offsetBy(dx: -w.frame.minX, dy: -w.frame.minY)
            if !r.intersection(bounds).isEmpty {
                BrandColor.Island.selection.withAlphaComponent(0.10).setFill()
                r.intersection(bounds).fill()
                // the one line, just outside the area (nothing of it lands in what is read)
                let edge = NSBezierPath(rect: r.insetBy(dx: -1, dy: -1))
                edge.lineWidth = 2
                BrandColor.Island.selection.setStroke()
                edge.stroke()
            }
        }
        Loupe.draw(pointer: p.pointer, in: self, stills: p.stills, label: p.selection.map(Loupe.sizeLabel))
    }
}
