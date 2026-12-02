// Isolated worker protocol for Vision OCR (`blurt-recorder --ocr-serve`, docs/design/screen-text.md §Memory).
//
// Apple's Vision framework caches `VNCRImageReaderDetector` instances (~200 MB base, +18 MB per distinct customWords
// or language config, plus Espresso networks and H11ANEServicesThread threads) inside process-global
// `+[VNSession globalSession]` with no public API to release them. Running Vision inside a warm child process of
// `blurt-recorder` keeps repeat ⌥C/⌥T captures fast (~15–100 ms) while returning 100 % of Vision's memory when the
// worker exits after an idle timeout (5 min), on vocabulary changes, on memory pressure, or when the parent quits
// (stdin EOF).
import CoreGraphics
import Darwin
import Foundation

public enum ScreenTextWorker {
    /// Default idle timeout before the warm OCR worker exits to return Vision/Espresso memory to macOS (5 min).
    public static let defaultIdleSeconds: Double = 300
    /// Maximum single JSON line size accepted on the worker pipe (16 MiB).
    public static let maxLineBytes = 16 * 1024 * 1024

    public struct Request: Codable, Equatable {
        public var cmd: String
        public var path: String?
        public var width: Int?
        public var height: Int?
        public var bytesPerRow: Int?
        public var words: [String]?

        public init(cmd: String, path: String? = nil, width: Int? = nil, height: Int? = nil,
                    bytesPerRow: Int? = nil, words: [String]? = nil) {
            self.cmd = cmd
            self.path = path
            self.width = width
            self.height = height
            self.bytesPerRow = bytesPerRow
            self.words = words
        }
    }

    public struct Response: Codable, Equatable {
        public var ok: Bool
        public var document: ScreenTextDocument?
        public var ms: Int?
        public var secondRan: Bool?
        public var secondKept: Bool?
        public var error: String?

        public init(ok: Bool, document: ScreenTextDocument? = nil, ms: Int? = nil,
                    secondRan: Bool? = nil, secondKept: Bool? = nil, error: String? = nil) {
            self.ok = ok
            self.document = document
            self.ms = ms
            self.secondRan = secondRan
            self.secondKept = secondKept
            self.error = error
        }
    }

    /// Whether an existing warm worker should be recycled before handling a request with `nextWords` (canonicalized).
    /// Vision caches a new ~18 MB detector per distinct `customWords` array; recycling when the canonical set actually
    /// changes keeps the worker bounded to one vocabulary configuration at a time.
    public static func shouldRecycle(activeWords: [String]?, nextWords: [String]) -> Bool {
        guard let prev = activeWords else { return false }
        return prev != nextWords
    }

    /// Writes `image` as uncompressed 8-bit sRGB premultipliedLast RGBA bytes (mode 0600) for fast (< 1 ms)
    /// hand-off to the OCR worker with zero PNG/ImageIO overhead.
    public static func writeRGBA(_ image: CGImage, to url: URL) throws -> (width: Int, height: Int, bytesPerRow: Int) {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else {
            throw NSError(domain: "ScreenTextWorker", code: 1, userInfo: [NSLocalizedDescriptionKey: "empty image"])
        }
        let bpr = w * 4
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let ptr = ctx.data else {
            throw NSError(domain: "ScreenTextWorker", code: 2, userInfo: [NSLocalizedDescriptionKey: "bitmap alloc failed"])
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let total = h * bpr
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }
        var written = 0
        while written < total {
            let n = Darwin.write(fd, ptr.advanced(by: written), total - written)
            if n < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if n == 0 { break }
            written += n
        }
        guard written == total else {
            throw NSError(domain: "ScreenTextWorker", code: 3, userInfo: [NSLocalizedDescriptionKey: "short write"])
        }
        return (w, h, bpr)
    }

    /// Reconstructs a `CGImage` from raw RGBA bytes written by `writeRGBA(_:to:)`.
    public static func readRGBA(url: URL, width: Int, height: Int, bytesPerRow: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let minRow = width.multipliedReportingOverflow(by: 4)
        guard !minRow.overflow, bytesPerRow >= minRow.partialValue else { return nil }
        let expected = height.multipliedReportingOverflow(by: bytesPerRow)
        guard !expected.overflow else { return nil }
        guard let data = try? Data(contentsOf: url), data.count >= expected.partialValue else { return nil }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Parses `--idle <seconds>` from `--ocr-serve` CLI arguments.
    public static func parseIdleSeconds(_ args: [String], defaultValue: Double = defaultIdleSeconds) -> Double {
        if let i = args.firstIndex(of: "--idle"), i + 1 < args.count, let v = Double(args[i + 1]), v > 0 {
            return v
        }
        return defaultValue
    }

    /// Entry point for `blurt-recorder --ocr-serve [--idle N]`. Never returns: exits cleanly on stdin EOF, `"exit"`,
    /// or after `idleSeconds` without a request.
    public static func runCLI(_ args: [String]) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let idle = parseIdleSeconds(args)
        serve(idleSeconds: idle)
        _exit(0)
    }

    /// Serves newline-delimited JSON requests on `inFD` / `outFD` until EOF, `"exit"`, or `idleSeconds` of inactivity.
    public static func serve(idleSeconds: Double = defaultIdleSeconds, inFD: Int32 = STDIN_FILENO, outFD: Int32 = STDOUT_FILENO) {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var lastActivity = Date()

        func send(_ resp: Response) -> Bool {
            guard var data = try? encoder.encode(resp) else { return false }
            data.append(0x0A)
            return writeAll(outFD, data)
        }

        while true {
            // Process any complete lines already buffered before waiting for more bytes.
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
                if line.isEmpty { continue }
                lastActivity = Date()
                let (resp, shouldExit) = handleLine(line, decoder: decoder)
                if !send(resp) || shouldExit { return }
                lastActivity = Date()
            }
            if buffer.count > maxLineBytes { return }

            let elapsed = Date().timeIntervalSince(lastActivity)
            if elapsed >= idleSeconds { return }
            let waitMS = Int32(max(10, min(1000, (idleSeconds - elapsed) * 1000)))
            var pfd = pollfd(fd: inFD, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, waitMS)
            if pr < 0 {
                if errno == EINTR { continue }
                return
            }
            if pr == 0 { continue }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(inFD, &chunk, chunk.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if n == 0 { return } // parent closed stdin (quit or crash)
                buffer.append(chunk, count: n)
            } else if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                return
            }
        }
    }

    private static func handleLine(_ line: Data, decoder: JSONDecoder) -> (Response, Bool) {
        guard let req = try? decoder.decode(Request.self, from: line) else {
            return (Response(ok: false, error: "bad_request"), false)
        }
        switch req.cmd {
        case "ping":
            return (Response(ok: true), false)
        case "exit":
            return (Response(ok: true), true)
        case "ocr":
            guard let path = req.path, let w = req.width, let h = req.height, let bpr = req.bytesPerRow,
                  let img = readRGBA(url: URL(fileURLWithPath: path), width: w, height: h, bytesPerRow: bpr) else {
                return (Response(ok: false, error: "bad_image"), false)
            }
            let words = req.words ?? []
            return autoreleasepool {
                do {
                    let r = try ScreenText.document(in: img, words: words)
                    return (Response(ok: true, document: r.document, ms: r.ms,
                                     secondRan: r.second.ran, secondKept: r.second.kept), false)
                } catch {
                    return (Response(ok: false, error: error.localizedDescription), false)
                }
            }
        default:
            return (Response(ok: false, error: "unknown_cmd"), false)
        }
    }

    /// Writes all bytes in `data` to `fd`, retrying on `EINTR`. Returns false on pipe error.
    @discardableResult
    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
    }

    /// Reads one `\n`-terminated line from `fd` within `timeout` seconds using 16 KiB chunked reads, preserving any
    /// trailing bytes after `\n` inside `buffer` for subsequent calls. Returns nil on EOF, oversized line, or timeout.
    public static func readLine(_ fd: Int32, timeout: Double, buffer: inout Data) -> Data? {
        if let nl = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<nl])
            buffer.removeSubrange(buffer.startIndex...nl)
            return line
        }
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, Int32(max(1, min(1000, remaining * 1000))))
            if pr < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if pr == 0 { continue }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if n == 0 { return nil }
                buffer.append(chunk, count: n)
                if let nl = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<nl])
                    buffer.removeSubrange(buffer.startIndex...nl)
                    return line
                }
                if buffer.count > maxLineBytes { return nil }
            } else if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                return nil
            }
        }
    }

    /// Convenience overload for single lockstep request/response reads where no trailing bytes follow `\n`.
    public static func readLine(_ fd: Int32, timeout: Double) -> Data? {
        var scratch = Data()
        return readLine(fd, timeout: timeout, buffer: &scratch)
    }
}
