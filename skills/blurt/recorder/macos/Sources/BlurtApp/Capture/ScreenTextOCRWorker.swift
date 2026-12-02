// Warm, idle-exiting child process for Vision OCR (`blurt-recorder --ocr-serve`).
//
// Keeps Apple Vision's ~200–350 MB Espresso/ANE detector cache out of `blurt-recorder`'s main process:
//  • pre-spawned while the user drags the ⌥C / ⌥T crosshair (`warm()`), so the ~10 ms launch is hidden behind the drag;
//  • stays warm for 5 idle minutes so back-to-back captures run at full Vision speed (~15–100 ms);
//  • recycles automatically when the canonicalized vocabulary changes (preventing Vision from accumulating +18 MB
//    detectors), exits on 5 idle minutes, exits immediately on `MemoryPressure.relieve`, and dies on stdin EOF if
//    Blurt quits or crashes;
//  • retries once on a fresh worker if a warm worker exits right at the idle boundary, and falls back transparently to
//    in-process `ScreenText.document(in:words:)` only if the helper cannot spawn or communicate.
import BlurtCore
import CoreGraphics
import Darwin
import Foundation

final class ScreenTextOCRWorker {
    static let shared = ScreenTextOCRWorker()

    private enum Attempt {
        case ok(ScreenTextDocument, Int, Bool, Bool)
        case visionError(String)
        case transportFailed
    }

    private let q = DispatchQueue(label: "blurt.screentext.ocr", qos: .userInitiated)
    private let stateLock = NSLock()
    private var inFlight = 0
    private var activePID: pid_t = 0
    private var proc: Process?
    private var inPipe: Pipe?
    private var outPipe: Pipe?
    private var outBuf = Data()
    private var activeWords: [String]?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Spawns the helper process if not already running (called when the ⌥C / ⌥T drag begins).
    func warm() {
        q.async { [weak self] in
            _ = self?.ensureRunning()
        }
    }

    /// Runs `ScreenText.document(in:words:)` in the isolated worker, falling back to in-process only on helper failure.
    func document(in image: CGImage, words: [String]) throws
        -> (document: ScreenTextDocument, ms: Int, second: (ran: Bool, kept: Bool)) {
        let canonical = ScreenText.canonicalWords(words)
        stateLock.lock(); inFlight += 1; stateLock.unlock()
        defer { stateLock.lock(); inFlight -= 1; stateLock.unlock() }

        let outcome: Attempt = q.sync {
            if ScreenTextWorker.shouldRecycle(activeWords: activeWords, nextWords: canonical) {
                teardown()
            }
            let tmpDir = BlurtPaths.home.appendingPathComponent("tmp", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let rgbaURL = tmpDir.appendingPathComponent("ocr-\(UUID().uuidString).rgba")
            defer { try? FileManager.default.removeItem(at: rgbaURL) }
            guard let dims = try? ScreenTextWorker.writeRGBA(image, to: rgbaURL) else { return .transportFailed }
            let req = ScreenTextWorker.Request(cmd: "ocr", path: rgbaURL.path, width: dims.width, height: dims.height,
                                               bytesPerRow: dims.bytesPerRow, words: canonical)
            guard var payload = try? encoder.encode(req) else { return .transportFailed }
            payload.append(0x0A)

            let hadWarm = (proc?.isRunning == true)
            let first = sendAndReceive(payload)
            switch first {
            case .ok:
                activeWords = canonical
                return first
            case .visionError:
                return first
            case .transportFailed:
                teardown()
                // If an already-warm worker exited right at its idle timeout (TOCTOU race), retry once on a fresh
                // helper instead of permanently loading Vision (~200 MB) into `blurt-recorder`.
                guard hadWarm else { return .transportFailed }
                let second = sendAndReceive(payload)
                switch second {
                case .ok:
                    activeWords = canonical
                    return second
                case .visionError:
                    return second
                case .transportFailed:
                    teardown()
                    return .transportFailed
                }
            }
        }

        switch outcome {
        case .ok(let doc, let ms, let ran, let kept):
            return (doc, ms, (ran, kept))
        case .visionError(let message):
            throw NSError(domain: "ScreenTextOCRWorker", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        case .transportFailed:
            let fallback = try ScreenText.document(in: image, words: canonical)
            return (fallback.document, fallback.ms, fallback.second)
        }
    }

    /// Stops the worker immediately when idle (called by `MemoryPressure.relieve`). Returns true if one was running.
    @discardableResult
    func stopIfIdle() -> Bool {
        stateLock.lock()
        let busy = inFlight > 0
        stateLock.unlock()
        guard !busy else { return false }
        return q.sync {
            stateLock.lock()
            let stillBusy = inFlight > 0
            stateLock.unlock()
            guard !stillBusy, proc?.isRunning == true else { return false }
            teardown()
            return true
        }
    }

    /// Stops the worker unconditionally (called on app quit). Synchronous when idle; signals immediately if busy.
    func stop() {
        stateLock.lock()
        let busy = inFlight > 0
        let pid = activePID
        stateLock.unlock()
        if !busy {
            q.sync { teardown() }
        } else {
            if pid > 0 { kill(pid, SIGTERM) }
            q.async { [weak self] in self?.teardown() }
        }
    }

    private func sendAndReceive(_ payload: Data) -> Attempt {
        guard ensureRunning(), let inFD = inPipe?.fileHandleForWriting.fileDescriptor,
              let outFD = outPipe?.fileHandleForReading.fileDescriptor else {
            return .transportFailed
        }
        guard ScreenTextWorker.writeAll(inFD, payload),
              let line = ScreenTextWorker.readLine(outFD, timeout: 25, buffer: &outBuf),
              let resp = try? decoder.decode(ScreenTextWorker.Response.self, from: line) else {
            return .transportFailed
        }
        if resp.ok, let doc = resp.document {
            return .ok(doc, resp.ms ?? 0, resp.secondRan ?? false, resp.secondKept ?? false)
        }
        if let err = resp.error, err != "bad_image", err != "bad_request" {
            return .visionError(err)
        }
        return .transportFailed
    }

    private func ensureRunning() -> Bool {
        if let p = proc, p.isRunning, inPipe != nil, outPipe != nil { return true }
        teardown()
        guard let exe = Bundle.main.executableURL, FileManager.default.isExecutableFile(atPath: exe.path) else {
            return false
        }
        let p = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        p.executableURL = exe
        p.arguments = ["--ocr-serve", "--idle", "\(Int(ScreenTextWorker.defaultIdleSeconds))"]
        p.standardInput = stdinPipe
        p.standardOutput = stdoutPipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            try? stdinPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            return false
        }
        // Close parent copies of child-owned pipe ends immediately so EOF is delivered instantly if the helper exits.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        // Prevent SIGPIPE on writing to a crashed or idle-exited helper.
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        proc = p
        inPipe = stdinPipe
        outPipe = stdoutPipe
        outBuf.removeAll(keepingCapacity: false)
        activeWords = nil
        stateLock.lock()
        activePID = p.processIdentifier
        stateLock.unlock()
        return true
    }

    private func teardown() {
        stateLock.lock()
        activePID = 0
        stateLock.unlock()
        if let inFD = inPipe?.fileHandleForWriting.fileDescriptor, proc?.isRunning == true {
            _ = ScreenTextWorker.writeAll(inFD, Data("{\"cmd\":\"exit\"}\n".utf8))
        }
        try? inPipe?.fileHandleForWriting.close()
        try? outPipe?.fileHandleForReading.close()
        if let p = proc, p.isRunning {
            p.terminate()
        }
        proc = nil
        inPipe = nil
        outPipe = nil
        outBuf.removeAll(keepingCapacity: false)
        activeWords = nil
    }
}
