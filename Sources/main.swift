import CoreImage
import Darwin
import Foundation
import ImageIO
import ScreenCaptureKit

let socketPath = "/tmp/screenshotter-\(getuid()).sock"

// ── helpers ───────────────────────────────────────────────────────────────────

func die(_ msg: String) -> Never {
    fputs("error: \(msg)\n", stderr)
    exit(1)
}

func pngData(from image: CGImage) -> Data {
    let buf = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(buf as CFMutableData, "public.png" as CFString, 1, nil)
    else { die("could not create PNG encoder") }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { die("PNG encoding failed") }
    return buf as Data
}

func resize(_ image: CGImage, toWidth w: Int) -> CGImage? {
    let h = Int(Double(image.height) * Double(w) / Double(image.width))
    guard let ctx = CGContext(data: nil, width: w, height: h,
                              bitsPerComponent: image.bitsPerComponent, bytesPerRow: 0,
                              space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: image.bitmapInfo.rawValue) else { return nil }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()
}

func sampleBufferToCGImage(_ buf: CMSampleBuffer) throws -> CGImage {
    guard let pb = CMSampleBufferGetImageBuffer(buf) else {
        throw NSError(domain: "screenshotter", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "failed to get pixel buffer"])
    }
    let ci = CIImage(cvPixelBuffer: pb)
    guard let img = CIContext().createCGImage(ci, from: ci.extent) else {
        throw NSError(domain: "screenshotter", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "failed to convert pixel buffer to CGImage"])
    }
    return img
}

// ── capture ───────────────────────────────────────────────────────────────────

func capture(req: Req) async throws -> Data {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

    var cgImage: CGImage

    if let query = req.window?.lowercased() {
        guard let window = content.windows.first(where: { w in
            (w.title?.lowercased().contains(query) ?? false) ||
            (w.owningApplication?.applicationName.lowercased().contains(query) ?? false)
        }) else {
            let available = content.windows.compactMap { w -> String? in
                guard let title = w.title, !title.isEmpty else { return nil }
                let app = w.owningApplication?.applicationName ?? "?"
                return "\(app): \(title)"
            }.joined(separator: "\n  ")
            throw NSError(domain: "screenshotter", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "no window matching '\(req.window!)'\nAvailable windows:\n  \(available)"])
        }

        let config = SCStreamConfiguration()
        let filter = SCContentFilter(desktopIndependentWindow: window)

        if #available(macOS 15.0, *) {
            cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } else {
            cgImage = try sampleBufferToCGImage(
                try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config))
        }
    } else {
        let displays = content.displays
        guard !displays.isEmpty else {
            throw NSError(domain: "screenshotter", code: 1, userInfo: [NSLocalizedDescriptionKey: "no displays found"])
        }

        let display: SCDisplay
        if let idx = req.display {
            guard idx < displays.count else {
                throw NSError(domain: "screenshotter", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "display \(idx) not found (\(displays.count) available)"])
            }
            display = displays[idx]
        } else {
            let mainID = CGMainDisplayID()
            display = displays.first(where: { $0.displayID == mainID }) ?? displays[0]
        }

        let config = SCStreamConfiguration()
        config.width = display.width
        config.height = display.height
        config.scalesToFit = false

        let filter = SCContentFilter(display: display, excludingWindows: [])

        if #available(macOS 15.0, *) {
            cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } else {
            cgImage = try sampleBufferToCGImage(
                try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config))
        }
    }

    // Resize if requested — width takes precedence over scale
    if let w = req.width, w > 0, w < cgImage.width {
        cgImage = resize(cgImage, toWidth: w) ?? cgImage
    } else if let s = req.scale, s > 0, s < 1.0 {
        cgImage = resize(cgImage, toWidth: Int(Double(cgImage.width) * s)) ?? cgImage
    }

    return pngData(from: cgImage)
}

// ── socket helpers ────────────────────────────────────────────────────────────

func makeUnixSocket() -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { die("socket(): \(String(cString: strerror(errno)))") }
    return fd
}

func withSockaddr<R>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    _ = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        path.withCString { cstr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 108) { strncpy($0, cstr, 107) }
        }
    }
    return withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
}

func sendAll(fd: Int32, data: Data) {
    var data = data
    while !data.isEmpty {
        let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
        if n <= 0 { return }
        data = data.dropFirst(n)
    }
}

func recvLine(fd: Int32) -> String? {
    var result = Data()
    var byte = UInt8(0)
    while true {
        let n = Darwin.recv(fd, &byte, 1, 0)
        if n <= 0 { break }
        if byte == UInt8(ascii: "\n") { break }
        result.append(byte)
    }
    return result.isEmpty ? nil : String(data: result, encoding: .utf8)
}

// ── protocol ──────────────────────────────────────────────────────────────────
// Client → Daemon: JSON line with capture parameters
// Daemon → Client: JSON line with ok/error

struct Req: Codable {
    var output: String      // file path to write
    var display: Int?       // display index (0-based); ignored when window is set
    var window: String?     // capture window whose title/app name contains this string
    var width: Int?         // resize output to this width (preserving aspect ratio)
    var scale: Double?      // resize output by this factor, e.g. 0.5
}

struct Resp: Codable {
    var ok: Bool
    var error: String?
}

func jsonLine<T: Encodable>(_ v: T) -> Data {
    var d = (try? JSONEncoder().encode(v)) ?? Data("{}".utf8)
    d.append(UInt8(ascii: "\n"))
    return d
}

func parseJSON<T: Decodable>(_ type: T.Type, _ line: String) -> T? {
    try? JSONDecoder().decode(type, from: Data(line.utf8))
}

// ── daemon ────────────────────────────────────────────────────────────────────

func handleConnection(clientFd: Int32) async {
    defer { close(clientFd) }
    guard let line = recvLine(fd: clientFd), let req = parseJSON(Req.self, line) else {
        sendAll(fd: clientFd, data: jsonLine(Resp(ok: false, error: "invalid request")))
        return
    }
    do {
        let png = try await capture(req: req)
        try png.write(to: URL(fileURLWithPath: req.output))
        sendAll(fd: clientFd, data: jsonLine(Resp(ok: true, error: nil)))
    } catch {
        sendAll(fd: clientFd, data: jsonLine(Resp(ok: false, error: error.localizedDescription)))
    }
}

func runDaemon() -> Never {
    try? FileManager.default.removeItem(atPath: socketPath)

    let listenFd = makeUnixSocket()
    guard withSockaddr(socketPath, { bind(listenFd, $0, $1) }) == 0 else {
        die("bind(): \(String(cString: strerror(errno)))")
    }
    guard listen(listenFd, 10) == 0 else {
        die("listen(): \(String(cString: strerror(errno)))")
    }

    DispatchQueue.global(qos: .userInitiated).async {
        while true {
            let fd = accept(listenFd, nil, nil)
            if fd < 0 { continue }
            Task { await handleConnection(clientFd: fd) }
        }
    }

    dispatchMain()
}

// ── client ────────────────────────────────────────────────────────────────────

func autoOutputPath() -> String {
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyyMMdd_HHmmss"
    return "/tmp/screenshotter_\(fmt.string(from: Date())).png"
}

func runClient(req: Req) -> Never {
    let fd = makeUnixSocket()
    guard withSockaddr(socketPath, { connect(fd, $0, $1) }) == 0 else {
        fputs("error: cannot connect to screenshotter daemon\n", stderr)
        fputs("Load it: launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/io.sweeney.screenshotter.plist\n", stderr)
        exit(1)
    }
    defer { close(fd) }

    sendAll(fd: fd, data: jsonLine(req))

    guard let line = recvLine(fd: fd), let resp = parseJSON(Resp.self, line) else {
        die("invalid response from daemon")
    }
    guard resp.ok else { die(resp.error ?? "unknown error") }

    print(req.output)
    exit(0)
}

// ── argument parsing & dispatch ───────────────────────────────────────────────

var isDaemon = false
var outputPath: String? = nil
var displayIndex: Int? = nil
var windowQuery: String? = nil
var targetWidth: Int? = nil
var targetScale: Double? = nil

var args = CommandLine.arguments.dropFirst()
while let arg = args.first {
    args = args.dropFirst()
    switch arg {
    case "--daemon":
        isDaemon = true
    case "-h", "--help":
        print("""
        Usage:
          screenshotter                         auto-named file, print path to stdout
          screenshotter -o PATH                 write to PATH, print path to stdout
          screenshotter --window NAME           capture window matching NAME (title or app)
          screenshotter --display N             capture display N (0-based, default: main)
          screenshotter --width N               resize to N pixels wide
          screenshotter --scale N               resize by factor N (e.g. 0.5)
          screenshotter -h                      show this help

        Examples:
          screenshotter --window Safari --width 1200 -o /tmp/safari.png
          PATH=$(screenshotter --window "my app")
          screenshotter --scale 0.5

        The daemon runs as a LaunchAgent in the GUI session — works over SSH.
        Run 'make install' to set up. Permission: System Settings → Privacy & Security → Screen Recording.
        """)
        exit(0)
    case "-o", "--output":
        guard let next = args.first else { die("-o requires a PATH argument") }
        outputPath = next
        args = args.dropFirst()
    case "--display":
        guard let next = args.first, let n = Int(next) else { die("--display requires an integer") }
        displayIndex = n
        args = args.dropFirst()
    case "--window":
        guard let next = args.first else { die("--window requires a NAME argument") }
        windowQuery = next
        args = args.dropFirst()
    case "--width":
        guard let next = args.first, let n = Int(next), n > 0 else { die("--width requires a positive integer") }
        targetWidth = n
        args = args.dropFirst()
    case "--scale":
        guard let next = args.first, let s = Double(next), s > 0 else { die("--scale requires a positive number") }
        targetScale = s
        args = args.dropFirst()
    default:
        die("unknown argument '\(arg)' — try -h for help")
    }
}

if isDaemon {
    runDaemon()
} else {
    let req = Req(
        output: outputPath ?? autoOutputPath(),
        display: displayIndex,
        window: windowQuery,
        width: targetWidth,
        scale: targetScale
    )
    runClient(req: req)
}
