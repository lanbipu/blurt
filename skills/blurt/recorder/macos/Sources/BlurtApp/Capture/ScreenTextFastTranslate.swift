// Ultra-fast ⌥T translation engines for macOS:
//   1. AppleSystemTranslator (macOS 15+ Translation.framework):
//      on-device Neural Machine Translation (~50–250 ms on Apple Silicon, offline, free, batch 1:1 aligned).
//   2. FastCloudTranslator (native URLSession HTTP/2):
//      bypasses uv/Python cold starts, pre-warms TLS on ⌥T key-down while dragging, translates multi-block selections
//      in parallel via TaskGroup, and streams SSE deltas for progressive in-place rendering.
import AppKit
import BlurtCore
import Foundation
import SwiftUI
#if canImport(Translation)
import Translation
#endif

// MARK: - Shared Result Types

enum FastTranslateOutcome {
    case success(text: String, ms: Int, engine: String, model: String?)
    /// Apple system translation pack is not downloaded or language pair unsupported (caller falls back cleanly).
    case unavailable(needsDownload: Bool)
    /// Definite cloud failure (auth / quota / offline / timeout / server) with `polish.py`-compatible error code.
    case failed(code: String, error: String)
}

enum ApplePackStatus: Equatable {
    case unsupportedOS
    case installed
    case needsDownload
    case unsupportedPair
}

// MARK: - 1. Apple On-Device Neural Translation (macOS 15+)

final class AppleSystemTranslator {
    static let shared = AppleSystemTranslator()

    /// True on macOS 15+ where Apple's native Translation.framework is available.
    static var isSupportedOS: Bool {
        #if canImport(Translation)
        if #available(macOS 15.0, *) { return true }
        #endif
        return false
    }

    private init() {}

    /// Checks whether Apple's offline language pack for `(sourceCode, targetCode)` is already downloaded on this Mac.
    func packStatus(sourceCode: String?, targetCode: String, sampleText: String? = nil) async -> ApplePackStatus {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            let availability = LanguageAvailability()
            let dst = Locale.Language(identifier: ScreenTextFastCore.appleLanguageIdentifier(for: targetCode))
            let status: LanguageAvailability.Status
            if let s = sourceCode {
                let src = Locale.Language(identifier: ScreenTextFastCore.appleLanguageIdentifier(for: s))
                status = await availability.status(from: src, to: dst)
            } else if let text = sampleText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                do {
                    status = try await availability.status(for: text, to: dst)
                } catch {
                    status = .unsupported
                }
            } else {
                // Default check for Settings UI: home ↔ other (e.g. en → zh-Hans)
                let fallbackSrc = Locale.Language(identifier: targetCode == "en" ? "zh-Hans" : "en")
                status = await availability.status(from: fallbackSrc, to: dst)
            }
            switch status {
            case .installed: return .installed
            case .supported: return .needsDownload
            case .unsupported: return .unsupportedPair
            @unknown default: return .unsupportedPair
            }
        }
        #endif
        return .unsupportedOS
    }

    /// Batch-translates all units in `plan` on-device if the language pack is installed (~50–250 ms).
    /// Never triggers unexpected download popups mid-⌥T; returns `.unavailable(needsDownload: true)` if pack isn't installed yet.
    func translate(plan: ScreenTextFastCore.AppleBatchPlan, sourceCode: String?, targetCode: String,
                   sampleText: String) async -> FastTranslateOutcome {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            let t0 = CACurrentMediaTime()
            if plan.units.isEmpty {
                return .success(text: plan.reassemble(with: [:]), ms: 0, engine: "apple", model: "apple-translation")
            }
            let st = await packStatus(sourceCode: sourceCode, targetCode: targetCode, sampleText: sampleText)
            switch st {
            case .installed:
                break
            case .needsDownload:
                return .unavailable(needsDownload: true)
            case .unsupportedPair, .unsupportedOS:
                return .unavailable(needsDownload: false)
            }

            let srcLang = sourceCode.map { Locale.Language(identifier: ScreenTextFastCore.appleLanguageIdentifier(for: $0)) }
            let dstLang = Locale.Language(identifier: ScreenTextFastCore.appleLanguageIdentifier(for: targetCode))
            let resultMap = await AppleTranslationHost.shared.runBatch(units: plan.units, source: srcLang, target: dstLang)
            guard let map = resultMap else {
                return .unavailable(needsDownload: false)
            }
            let reassembled = plan.reassemble(with: map)
            let ms = Int((CACurrentMediaTime() - t0) * 1000)
            return .success(text: reassembled, ms: ms, engine: "apple", model: "apple-translation")
        }
        #endif
        return .unavailable(needsDownload: false)
    }
}

#if canImport(Translation)
@available(macOS 15.0, *)
@MainActor
private final class AppleTranslationHost: ObservableObject {
    static let shared = AppleTranslationHost()

    private final class SilentPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private struct PendingJob {
        let units: [ScreenTextFastCore.BatchUnit]
        let continuation: CheckedContinuation<[String: String]?, Never>
    }

    @Published var configuration: TranslationSession.Configuration?
    private var panel: NSPanel?
    private var currentJob: PendingJob?
    private var queued: [(units: [ScreenTextFastCore.BatchUnit], source: Locale.Language?, target: Locale.Language,
                          continuation: CheckedContinuation<[String: String]?, Never>)] = []

    private struct HostView: View {
        @ObservedObject var host: AppleTranslationHost
        var body: some View {
            Color.clear
                .frame(width: 4, height: 4)
                .translationTask(host.configuration) { session in
                    await host.execute(with: session)
                }
        }
    }

    private func ensurePanel() {
        if panel != nil { return }
        // Tiny fully-transparent on-screen panel gives SwiftUI's `.translationTask` an active display context without stealing focus.
        let origin = NSScreen.main?.frame.origin ?? .zero
        let p = SilentPanel(contentRect: NSRect(x: origin.x, y: origin.y, width: 4, height: 4),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.alphaValue = 1
        p.ignoresMouseEvents = true
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: HostView(host: self))
        p.orderFrontRegardless()
        panel = p
    }

    func runBatch(units: [ScreenTextFastCore.BatchUnit], source: Locale.Language?,
                  target: Locale.Language) async -> [String: String]? {
        await withCheckedContinuation { cont in
            if currentJob != nil {
                queued.append((units, source, target, cont))
                return
            }
            start(units: units, source: source, target: target, continuation: cont)
        }
    }

    private func start(units: [ScreenTextFastCore.BatchUnit], source: Locale.Language?,
                       target: Locale.Language, continuation: CheckedContinuation<[String: String]?, Never>) {
        ensurePanel()
        currentJob = PendingJob(units: units, continuation: continuation)
        let nextConfig = TranslationSession.Configuration(source: source, target: target)
        if var existing = configuration, existing.source == nextConfig.source, existing.target == nextConfig.target {
            existing.invalidate()
            configuration = existing
        } else {
            configuration = nextConfig
        }
    }

    private func execute(with session: TranslationSession) async {
        guard let job = currentJob else { return }
        var map: [String: String]? = nil
        do {
            let requests = job.units.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id) }
            let responses = try await session.translations(from: requests)
            var out: [String: String] = [:]
            out.reserveCapacity(responses.count)
            for (idx, resp) in responses.enumerated() {
                let id = resp.clientIdentifier ?? (idx < job.units.count ? job.units[idx].id : "u\(idx)")
                out[id] = resp.targetText
            }
            map = out
        } catch {
            map = nil
        }
        currentJob = nil
        job.continuation.resume(returning: map)

        if !queued.isEmpty {
            let next = queued.removeFirst()
            start(units: next.units, source: next.source, target: next.target, continuation: next.continuation)
        }
    }
}
#endif

// MARK: - 2. Native Swift HTTP/2 Cloud Translator (Prewarm + Parallel Chunks + SSE Streaming)

final class FastCloudTranslator {
    static let shared = FastCloudTranslator()

    private let session: URLSession
    private let lock = NSLock()
    /// Endpoints that rejected optional parameters (`temperature`, `thinking`, `enable_thinking`) with HTTP 400.
    private var bareEndpoints: Set<String> = []
    /// Last pre-warm timestamp per host so repeated drags reuse existing HTTP/2 connections cleanly.
    private var lastPrewarm: [String: CFTimeInterval] = [:]

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 35
        cfg.timeoutIntervalForResource = 45
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
    }

    /// Pre-warms TCP + TLS + HTTP/2 connection when the user presses ⌥T (while dragging the selection box).
    func prewarm(cloudPayload: [String: Any]?) {
        guard let payload = cloudPayload,
              let endpoint = ScreenTextFastCore.CloudEndpoint(payload: payload),
              let url = URL(string: endpoint.baseURL) else { return }
        let host = endpoint.host
        guard !host.isEmpty else { return }
        let now = CACurrentMediaTime()
        lock.lock()
        let prev = lastPrewarm[host] ?? 0
        if now - prev < 25 { lock.unlock(); return }
        lastPrewarm[host] = now
        lock.unlock()

        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4
        let task = session.dataTask(with: req) { _, _, _ in }
        task.resume()
    }

    /// Translates `document` using native HTTP/2:
    /// - Multi-block selections (`chunks.count >= 2`): translates chunks concurrently and invokes `onProgress` as each chunk lands.
    /// - Single-block selections: streams SSE deltas and invokes `onProgress` progressively as lines/tokens arrive.
    func translateDocument(_ document: ScreenTextDocument, target: String, cloudPayload: [String: Any],
                           onProgress: @escaping @Sendable (_ partialBlocks: [Int: String], _ streamPartialText: String?) -> Void) async -> FastTranslateOutcome {
        guard let endpoint = ScreenTextFastCore.CloudEndpoint(payload: cloudPayload) else {
            return .unavailable(needsDownload: false)
        }
        let t0 = CACurrentMediaTime()
        let chunks = ScreenTextFastCore.parallelBlockChunks(for: document, maxChunks: 4)
        guard !chunks.isEmpty else {
            return .success(text: "", ms: 0, engine: "cloud_fast", model: endpoint.model)
        }

        // Single chunk: stream SSE directly for lowest time-to-first-text.
        if chunks.count == 1 {
            let fullText = document.blocks.map(\.text).joined(separator: "\n\n")
            return await streamSingle(
                endpoint: endpoint,
                text: fullText,
                target: target,
                t0: t0,
                onDelta: { accumulated in
                    onProgress([:], accumulated)
                }
            )
        }

        // Multiple blocks: fan out parallel HTTP/2 requests and surface each completed chunk immediately.
        let chunkInputs: [(idx: Int, range: Range<Int>, text: String)] = chunks.enumerated().map { idx, r in
            let chunkText = document.blocks[r].map(\.text).joined(separator: "\n\n")
            return (idx, r, chunkText)
        }

        var results = Array<String?>(repeating: nil, count: chunkInputs.count)
        var blockMap: [Int: String] = [:]
        var firstError: FastTranslateOutcome?

        await withTaskGroup(of: (Int, Range<Int>, FastTranslateOutcome).self) { group in
            for item in chunkInputs {
                group.addTask { [self] in
                    let outcome = await self.streamSingle(endpoint: endpoint, text: item.text, target: target, t0: t0, onDelta: nil)
                    return (item.idx, item.range, outcome)
                }
            }
            for await (idx, range, outcome) in group {
                switch outcome {
                case .success(let chunkOut, _, _, _):
                    results[idx] = chunkOut
                    let split = chunkOut.components(separatedBy: "\n\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    if split.count == range.count {
                        for (offset, bIdx) in range.enumerated() {
                            blockMap[bIdx] = split[offset]
                        }
                    } else if range.count == 1 {
                        blockMap[range.lowerBound] = chunkOut
                    } else {
                        // Chunk spans multiple blocks and blank-line count differed: still deliver progressive update when all finish.
                        blockMap[range.lowerBound] = chunkOut
                    }
                    if results.contains(where: { $0 == nil }) {
                        onProgress(blockMap, nil)
                    }
                case .failed:
                    if firstError == nil {
                        firstError = outcome
                        group.cancelAll()
                    }
                case .unavailable:
                    if firstError == nil {
                        firstError = outcome
                        group.cancelAll()
                    }
                }
            }
        }

        if let err = firstError { return err }
        let joined = results.compactMap { $0 }.joined(separator: "\n\n")
        let ms = Int((CACurrentMediaTime() - t0) * 1000)
        return .success(text: joined, ms: ms, engine: "cloud_fast", model: endpoint.model)
    }

    /// Translates plain text via pre-warmed native HTTP/2 SSE stream (for copy-mode ⌥T).
    func translatePlainText(_ text: String, target: String, cloudPayload: [String: Any]) async -> FastTranslateOutcome {
        guard let endpoint = ScreenTextFastCore.CloudEndpoint(payload: cloudPayload) else {
            return .unavailable(needsDownload: false)
        }
        return await streamSingle(endpoint: endpoint, text: text, target: target, t0: CACurrentMediaTime(), onDelta: nil)
    }

    // MARK: - Single HTTP/2 SSE Request with HTTP 400 bare-field retry

    private func isBare(_ endpoint: ScreenTextFastCore.CloudEndpoint) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return bareEndpoints.contains("\(endpoint.baseURL)|\(endpoint.model)")
    }

    private func markBare(_ endpoint: ScreenTextFastCore.CloudEndpoint) {
        lock.lock(); defer { lock.unlock() }
        bareEndpoints.insert("\(endpoint.baseURL)|\(endpoint.model)")
    }

    private func makeRequest(endpoint: ScreenTextFastCore.CloudEndpoint, text: String, target: String,
                             stream: Bool, bare: Bool) -> URLRequest? {
        guard let url = endpoint.chatURL else { return nil }
        let body = ScreenTextFastCore.cloudRequestBody(endpoint: endpoint, text: text, target: target, stream: stream, bare: bare)
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if endpoint.apiProtocol == "anthropic" {
            req.setValue(endpoint.apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            req.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func streamSingle(endpoint: ScreenTextFastCore.CloudEndpoint, text: String, target: String,
                              t0: CFTimeInterval, onDelta: ((String) -> Void)?) async -> FastTranslateOutcome {
        let bare = isBare(endpoint)
        let first = await executeStream(endpoint: endpoint, text: text, target: target, t0: t0, bare: bare, onDelta: onDelta)
        if case .failed(let code, _) = first, code == "cloud_bad_request", !bare {
            markBare(endpoint)
            return await executeStream(endpoint: endpoint, text: text, target: target, t0: t0, bare: true, onDelta: onDelta)
        }
        return first
    }

    private func executeStream(endpoint: ScreenTextFastCore.CloudEndpoint, text: String, target: String,
                               t0: CFTimeInterval, bare: Bool, onDelta: ((String) -> Void)?) async -> FastTranslateOutcome {
        guard let req = makeRequest(endpoint: endpoint, text: text, target: target, stream: true, bare: bare) else {
            return .failed(code: "cloud_config", error: "invalid cloud URL")
        }
        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse else {
                return .failed(code: "cloud_server", error: "non-HTTP response")
            }
            if http.statusCode != 200 {
                return mapHTTPStatus(http.statusCode)
            }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            // Some OpenAI-compatible gateways ignore `stream: true` and return plain JSON.
            if contentType.contains("application/json") {
                var data = Data()
                for try await byte in bytes { data.append(byte) }
                if let parsed = ScreenTextFastCore.parseNonStreamingResponse(data, apiProtocol: endpoint.apiProtocol) {
                    return .success(text: parsed, ms: Int((CACurrentMediaTime() - t0) * 1000), engine: "cloud_fast", model: endpoint.model)
                }
                return .failed(code: "cloud_empty", error: "empty JSON answer")
            }

            var accumulated = ""
            var lastEmit = CACurrentMediaTime()
            var lastLineCount = 0
            for try await line in bytes.lines {
                if Task.isCancelled { return .failed(code: "cancelled", error: "cancelled") }
                let piece: String? = (endpoint.apiProtocol == "anthropic")
                    ? ScreenTextFastCore.parseAnthropicSSELine(line)
                    : ScreenTextFastCore.parseOpenAISSELine(line)
                guard let delta = piece else { continue }
                accumulated += delta

                if let onDelta = onDelta {
                    let cleanSoFar = ScreenTextFastCore.cleanModelOutput(accumulated)
                    let lineCount = cleanSoFar.filter { $0 == "\n" }.count
                    let now = CACurrentMediaTime()
                    // Emit immediately when a line finishes, or smoothly every 120 ms once meaningful text has arrived.
                    if (lineCount > lastLineCount && !cleanSoFar.isEmpty)
                        || (cleanSoFar.count >= 6 && now - lastEmit >= 0.12) {
                        lastLineCount = lineCount
                        lastEmit = now
                        onDelta(cleanSoFar)
                    }
                }
            }
            let cleaned = ScreenTextFastCore.cleanModelOutput(accumulated)
            guard !cleaned.isEmpty else {
                return .failed(code: "cloud_empty", error: "empty stream answer")
            }
            return .success(text: cleaned, ms: Int((CACurrentMediaTime() - t0) * 1000), engine: "cloud_fast", model: endpoint.model)
        } catch is CancellationError {
            return .failed(code: "cancelled", error: "cancelled")
        } catch let e as URLError {
            if e.code == .cancelled { return .failed(code: "cancelled", error: "cancelled") }
            if e.code == .timedOut { return .failed(code: "cloud_timeout", error: e.localizedDescription) }
            return .failed(code: "cloud_network", error: e.localizedDescription)
        } catch {
            return .failed(code: "cloud_server", error: error.localizedDescription)
        }
    }

    private func mapHTTPStatus(_ status: Int) -> FastTranslateOutcome {
        switch status {
        case 400: return .failed(code: "cloud_bad_request", error: "HTTP 400")
        case 401, 402, 403: return .failed(code: "cloud_auth", error: "HTTP \(status)")
        case 429: return .failed(code: "cloud_rate_limited", error: "HTTP 429")
        default: return .failed(code: "cloud_server", error: "HTTP \(status)")
        }
    }
}
