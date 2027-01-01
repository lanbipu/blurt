// Text & Translation → Settings (取字与翻译, MainWindow/FeaturePage.swift; 2026-12-11, before that a pane of Settings).
//   Copy (⌥C)       Extra accuracy: a switch (record.screen_text.refine, ScreenTextRefine); the line under it says which
//                   model reads ("Uses qwen3.6-flash · cloud") with Change… — the Copy Text from Screen row of
//                   Settings → Models picks it — or what is missing (this Mac's model to download).
//   Translate (⌥T)  "⌥T translates into" (record.screen_text.translate, ScreenTranslateConfig) and the model that
//                   translates (Settings → Models' Translate row, shared with dictation). Reading foreign text into your
//                   own language usually goes the other way from dictation's ⌘ (writing your own words in another
//                   language), so the two don't share a target. Under Auto, a line says where other languages go.
// How long the history is kept, and clearing it, are over the history itself (MainWindow/HistoryKeep.swift).
// docs/design/screen-text.md §1f.
import AppKit
import SwiftUI
import BlurtCore
#if canImport(Translation)
import Translation
#endif

@MainActor
final class ScreenTextModel: ObservableObject {
    @Published var on = false
    @Published var mode = ScreenTextRefine.Mode.off
    @Published var installed: Bool? = ScreenTextRefine.installed
    @Published var translate = ScreenTranslateConfig()
    @Published var applePackStatus: ApplePackStatus = AppleSystemTranslator.isSupportedOS ? .needsDownload : .unsupportedOS
    @Published var appleDownloadTick = 0

    init() { reload() }

    func reload() {
        on = ScreenTextRefine.on
        mode = ScreenTextRefine.mode
        translate = ScreenTextCopy.translateConfig
        ScreenTextRefine.refreshInstalled { [weak self] in self?.installed = ScreenTextRefine.installed }
        refreshApplePackStatus()
    }

    /// Active `(sourceCode, targetCode)` pair used for checking and downloading Apple's offline translation pack.
    var appleLanguagePair: (source: String, target: String) {
        let pair = TranslateTargets.pair
        switch translate.target {
        case .auto:
            let dst = pair.home.rawValue
            let src = pair.other?.rawValue ?? (dst == "en" ? "zh" : "en")
            return (src, dst)
        default:
            let dst = translate.target.rawValue
            let src = (translate.target.family == "en") ? "zh" : "en"
            return (src, dst)
        }
    }

    func refreshApplePackStatus() {
        guard AppleSystemTranslator.isSupportedOS else {
            applePackStatus = .unsupportedOS
            return
        }
        let pair = appleLanguagePair
        Task { [weak self] in
            let st = await AppleSystemTranslator.shared.packStatus(sourceCode: pair.source, targetCode: pair.target)
            self?.applePackStatus = st
        }
    }

    func requestApplePackDownload() {
        appleDownloadTick += 1
        emit(["event": "screen_text_setting", "key": "apple_pack_download", "source": appleLanguagePair.source, "target": appleLanguagePair.target])
    }

    func setOn(_ v: Bool) {
        ScreenTextRefine.setOn(v)
        on = v
        mode = ScreenTextRefine.mode
        emit(["event": "screen_text_setting", "key": "refine", "on": v, "mode": mode.rawValue])
    }

    func setTranslate(_ change: (inout ScreenTranslateConfig) -> Void) {
        var c = ScreenTextCopy.translateConfig
        change(&c)
        ScreenTextCopy.setTranslateConfig(c)
        translate = c
        refreshApplePackStatus()
        emit(["event": "screen_text_setting", "key": "translate", "target": c.target.rawValue,
              "display": c.displayMode.rawValue, "engine": c.engine.rawValue])
    }

    func download() {
        ModelDownloads.shared.download([.init(id: ScreenTextRefine.modelID, kind: .screenText, name: "PaddleOCR-VL",
                                              sizeMB: ScreenTextRefine.modelSizeMB, found: ScreenTextRefine.found)], via: "settings")
    }
}

struct ScreenTextPane: View {
    @StateObject var m = ScreenTextModel()
    @ObservedObject private var downloads = ModelDownloads.shared
    @ObservedObject private var ui = CloudModelsUI.shared

    var body: some View {
        SettingsPage(.screenText) {
            SettingsGroup("screentext.copy") { refineRow }
            SettingsGroup("screentext.translation") { translateRows }
        }
        .onAppear { m.reload() }
        .onChange(of: ui.tick) { _ in m.mode = ScreenTextRefine.mode }
        .modifier(ApplePackDownloadHost(tick: m.appleDownloadTick,
                                        sourceCode: m.appleLanguagePair.source,
                                        targetCode: m.appleLanguagePair.target,
                                        onFinished: { m.refreshApplePackStatus() }))
    }

    /// ⌥C's second reading (ScreenTextRefine): a switch; the line says which model reads (Change… → Settings → Models)
    /// or what is missing — this Mac's model to download.
    var refineRow: some View {
        let id = ScreenTextRefine.modelID
        let gb = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
        var detail = T("settings.general.screen_text.detail.off")
        var download = false
        if m.on {
            detail = CloudText.uses(.vision)
            if m.mode == .local {
                if downloads.isRunning(id) || downloads.isQueued(id) {
                    let p = downloads.progress(id)
                    detail = T("settings.general.screen_text.detail.downloading",
                               p.map { "\(modelSize($0.done)) / \(modelSize($0.total))" } ?? modelSize(ScreenTextRefine.modelSizeMB))
                } else if m.installed == false {
                    detail = ScreenTextRefine.found.map(foundLine)
                        ?? T("settings.general.screen_text.detail.download", modelSize(ScreenTextRefine.modelSizeMB))
                    download = true
                } else if gb < 16 {
                    detail += Loc.isChinese ? "。" : ". "
                    detail += T("settings.general.screen_text.detail.local_small", gb)
                }
            }
        }
        return SettingRow("screentext.refine", detail: detail) {
            HStack(spacing: 8) {
                if download {
                    Button(ScreenTextRefine.found.map { T("app.models.use_copy", $0) } ?? T("settings.general.screen_text.download")) { m.download() }.buttonStyle(SettingsOutlinedButtonStyle()).fixedSize()
                }
                if m.on { JobChangeButton(job: .vision).buttonStyle(SettingsOutlinedButtonStyle()).fixedSize() }
                Toggle(T("settings.general.screen_text"), isOn: Binding(get: { m.on }, set: { m.setOn($0) }))
                    .labelsHidden().toggleStyle(BrandSwitchStyle(label: T("settings.general.screen_text")))
            }
        }
    }

    /// ⌥T: into what (Auto: your own language ↔ the other one, named), display mode (copy vs in place),
    /// translation engine (fast Apple on-device vs model), and which model translates.
    @ViewBuilder var translateRows: some View {
        SettingRow("screentext.translate", detail: TranslateTargets.autoNote(m.translate.target) ?? TranslateTargets.autoOthers(m.translate.target)) {
            ChoicePopup(label: T("settings.screen_text.translate"), choices: TranslateTargets.choices(),
                        selection: Binding(get: { m.translate.target }, set: { v in m.setTranslate { $0.target = v } }),
                        width: TranslateTargets.popupWidth, dividers: [1])
        }
        SettingRow("screentext.translate_display") {
            ChoicePopup(label: T("settings.screen_text.display"),
                        choices: [(.copy, T("settings.screen_text.display.copy")),
                                  (.inPlace, T("settings.screen_text.display.in_place"))],
                        selection: Binding(get: { m.translate.displayMode }, set: { v in m.setTranslate { $0.displayMode = v } }),
                        width: TranslateTargets.popupWidth)
        }
        engineRow
        CloudObserving {
            SettingRow("screentext.translate_model", detail: CloudText.uses(.translate)) { JobChangeButton(job: .translate) }
        }
    }
    var engineRow: some View {
        let detail: String = {
            guard m.translate.engine == .apple else { return T("settings.screen_text.engine.detail.model") }
            switch m.applePackStatus {
            case .installed: return T("settings.screen_text.engine.detail.apple_ready")
            case .needsDownload: return T("settings.screen_text.engine.detail.apple_download")
            case .unsupportedPair: return T("settings.screen_text.engine.detail.apple_unsupported")
            case .unsupportedOS: return T("settings.screen_text.engine.detail.apple_os")
            }
        }()
        let needsDownload = m.translate.engine == .apple && m.applePackStatus == .needsDownload
        return SettingRow("screentext.translate_engine", detail: detail) {
            HStack(spacing: 8) {
                if needsDownload {
                    Button(T("settings.screen_text.engine.download")) { m.requestApplePackDownload() }
                        .buttonStyle(SettingsOutlinedButtonStyle()).fixedSize()
                }
                ChoicePopup(label: T("settings.screen_text.engine"),
                            choices: [(.apple, T("settings.screen_text.engine.apple")),
                                      (.model, T("settings.screen_text.engine.model"))],
                            selection: Binding(get: { m.translate.engine }, set: { v in m.setTranslate { $0.engine = v } }),
                            width: TranslateTargets.popupWidth)
            }
        }
    }
}

/// Hosts macOS 15's `.translationTask` on the visible Settings window so clicking "Download Pack" presents Apple's
/// native offline translation language download sheet cleanly anchored to Settings.
private struct ApplePackDownloadHost: ViewModifier {
    let tick: Int
    let sourceCode: String
    let targetCode: String
    let onFinished: @MainActor () -> Void

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            content.modifier(ApplePackDownloadHost15(tick: tick, sourceCode: sourceCode, targetCode: targetCode, onFinished: onFinished))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if canImport(Translation)
@available(macOS 15.0, *)
private struct ApplePackDownloadHost15: ViewModifier {
    let tick: Int
    let sourceCode: String
    let targetCode: String
    let onFinished: @MainActor () -> Void
    @State private var config: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .onChange(of: tick) { newTick in
                guard newTick > 0 else { return }
                let src = Locale.Language(identifier: ScreenTextFastCore.appleLanguageIdentifier(for: sourceCode))
                let dst = Locale.Language(identifier: ScreenTextFastCore.appleLanguageIdentifier(for: targetCode))
                if var existing = config, existing.source == src, existing.target == dst {
                    existing.invalidate()
                    config = existing
                } else {
                    config = TranslationSession.Configuration(source: src, target: dst)
                }
            }
            .translationTask(config) { session in
                do {
                    try await session.prepareTranslation()
                } catch {}
                await MainActor.run { onFinished() }
            }
    }
}
#endif
