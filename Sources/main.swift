import CoreImage
import Darwin
import Foundation
import ImageIO
import ScreenCaptureKit

let socketPath = "/tmp/screenshotter-\(getuid()).sock"

// Auto-named shots are `screenshotter_<timestamp>.png`. Pruning only ever touches
// files matching this prefix + suffix, so pointing SCREENSHOTTER_DIR at a directory
// holding other files is safe.
let autoPrefix = "screenshotter_"
let autoSuffix = ".png"
let defaultRetentionDays = 7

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
    guard w > 0, h > 0 else { return nil }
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

func err(_ msg: String) -> NSError {
    NSError(domain: "screenshotter", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
}

/// The bundle is ad-hoc signed, so its TCC grant is pinned to the code directory
/// hash — every rebuild invalidates it and ScreenCaptureKit reports a bare
/// "user declined". Say what actually needs doing instead.
func describe(_ error: Error) -> String {
    let ns = error as NSError
    guard ns.domain == SCStreamErrorDomain, ns.code == -3801 else { return ns.localizedDescription }
    return """
    Screen Recording permission is not granted to Screenshotter.app.
    If you just rebuilt: an ad-hoc signed build loses the grant every time, because
    the permission is tied to the signature. 'make cert' sets up a stable identity.

    Re-grant it:
      1. System Settings → Privacy & Security → Screen Recording
      2. Remove any existing Screenshotter entry, then '+' and add:
         ~/Applications/Screenshotter.app
      3. launchctl kickstart -k gui/$(id -u)/io.sweeney.screenshotter

    If it stays denied: tccutil reset ScreenCapture io.sweeney.screenshotter
    """
}

// ── window selection ──────────────────────────────────────────────────────────

// Windows smaller than this in either dimension are almost never what you asked
// for — they're status-item hosts, tooltips and other helper surfaces. Picking one
// yields a stream ScreenCaptureKit refuses to start ("audio/video capture failure").
let minWindowSide: CGFloat = 40

func isCapturable(_ w: SCWindow) -> Bool {
    w.frame.width >= minWindowSide && w.frame.height >= minWindowSide
}

func matches(_ w: SCWindow, _ query: String) -> Bool {
    (w.title?.lowercased().contains(query) ?? false) ||
    (w.owningApplication?.applicationName.lowercased().contains(query) ?? false)
}

/// Rank a matching window so the obvious candidate wins. `first(where:)` picked an
/// arbitrary window, which for apps with many surfaces (Finder, browsers) was often
/// an off-screen or helper window that then failed to capture.
func score(_ w: SCWindow, _ query: String) -> (Int, Int, CGFloat) {
    let app = w.owningApplication?.applicationName.lowercased() ?? ""
    let title = w.title?.lowercased() ?? ""

    var rank = 0
    if app == query { rank = 4 }                    // exact app name
    else if app.contains(query) { rank = 3 }        // partial app name
    else if title == query { rank = 2 }             // exact title
    else if title.contains(query) { rank = 1 }      // partial title

    // Normal document windows live on layer 0; panels and overlays sit above.
    if w.windowLayer == 0 { rank += 1 }

    return (rank, w.isOnScreen ? 1 : 0, w.frame.width * w.frame.height)
}

func pickWindow(_ windows: [SCWindow], query: String) -> SCWindow? {
    windows
        .filter { isCapturable($0) && matches($0, query) }
        .max { a, b in score(a, query) < score(b, query) }
}

/// Pixels per point for the display a window sits on, so the capture is written at
/// native resolution rather than being downsampled to points.
func backingScale(for window: SCWindow, displays: [SCDisplay]) -> CGFloat {
    let best = displays
        .map { d -> (SCDisplay, CGFloat) in
            let i = d.frame.intersection(window.frame)
            return (d, i.isNull ? 0 : i.width * i.height)
        }
        .max { $0.1 < $1.1 }?.0 ?? displays.first

    guard let d = best, d.frame.width > 0 else { return 1 }
    return CGFloat(d.width) / d.frame.width
}

/// Default output is on-screen windows only. Including background windows turns a
/// glanceable list into ~35 rows, most of them untitled 64x64 helper surfaces
/// (CursorUIViewService and friends) that nobody is trying to screenshot.
func windowList(_ content: SCShareableContent, includeBackground: Bool) -> [WindowInfo] {
    content.windows
        // Layer 0 is where normal document windows live. Everything else is system
        // furniture (wallpaper, Dock, menu bar, notification centre).
        .filter { isCapturable($0)
                  && $0.windowLayer == 0
                  && !($0.owningApplication?.applicationName ?? "").isEmpty
                  && (includeBackground || $0.isOnScreen) }
        .map { w in
            WindowInfo(app: w.owningApplication?.applicationName ?? "?",
                       title: w.title ?? "",
                       width: Int(w.frame.width),
                       height: Int(w.frame.height),
                       onScreen: w.isOnScreen)
        }
        .sorted { a, b in
            if a.onScreen != b.onScreen { return a.onScreen }
            if a.app != b.app { return a.app.localizedCaseInsensitiveCompare(b.app) == .orderedAscending }
            return a.title < b.title
        }
}

// ── capture ───────────────────────────────────────────────────────────────────

/// Off-screen windows are included so `--list` shows background apps and so a
/// window behind another can still be captured.
func shareableContent() async throws -> SCShareableContent {
    try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
}

func captureImage(filter: SCContentFilter, config: SCStreamConfiguration) async throws -> CGImage {
    if #available(macOS 15.0, *) {
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
    return try sampleBufferToCGImage(
        try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config))
}

/// Window enumeration and capture are two separate round trips, so a window can be
/// closed, minimised or moved between them and the capture fails on a handle that
/// was valid moments earlier. Retrying re-enumerates, which resolves that race.
/// Deliberately narrow: only ScreenCaptureKit's own errors, never a denied
/// permission (which will fail identically) or a no-match (our own error domain).
func isTransient(_ error: Error) -> Bool {
    let ns = error as NSError
    return ns.domain == SCStreamErrorDomain && ns.code != -3801
}

func capture(req: Req) async throws -> Data {
    do {
        return try await captureOnce(req: req)
    } catch where isTransient(error) {
        return try await captureOnce(req: req)
    }
}

func captureOnce(req: Req) async throws -> Data {
    let content = try await shareableContent()

    var cgImage: CGImage

    if let raw = req.window {
        let query = raw.lowercased()
        guard let window = pickWindow(content.windows, query: query) else {
            throw err("no window matching '\(raw)' — run 'screenshotter --list' to see what's available")
        }

        let scale = backingScale(for: window, displays: content.displays)
        let config = SCStreamConfiguration()
        // Without an explicit size this defaults to 1920x1080, which letterboxes the
        // window into a full-screen-sized canvas instead of cropping to it.
        config.width = max(1, Int((window.frame.width * scale).rounded()))
        config.height = max(1, Int((window.frame.height * scale).rounded()))
        config.scalesToFit = false
        config.showsCursor = false
        if #available(macOS 14.0, *) {
            config.captureResolution = .best
            config.ignoreShadowsSingleWindow = true
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        cgImage = try await captureImage(filter: filter, config: config)
    } else {
        let displays = content.displays
        guard !displays.isEmpty else { throw err("no displays found") }

        let display: SCDisplay
        if let idx = req.display {
            guard idx >= 0, idx < displays.count else {
                throw err("display \(idx) not found (\(displays.count) available)")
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
        cgImage = try await captureImage(filter: filter, config: config)
    }

    // Resize if requested — width takes precedence over scale
    if let w = req.width, w > 0, w < cgImage.width {
        cgImage = resize(cgImage, toWidth: w) ?? cgImage
    } else if let s = req.scale, s > 0, s < 1.0 {
        cgImage = resize(cgImage, toWidth: Int(Double(cgImage.width) * s)) ?? cgImage
    }

    return pngData(from: cgImage)
}

// ── retention ─────────────────────────────────────────────────────────────────

func retentionDays(from env: [String: String]) -> Int {
    guard let raw = env["SCREENSHOTTER_RETENTION_DAYS"], let n = Int(raw) else {
        return defaultRetentionDays
    }
    return max(0, n)   // 0 disables pruning
}

/// Precedence: --dir, then SCREENSHOTTER_DIR, then /tmp. --dir exists so a caller can
/// redirect output within a single `screenshotter ...` invocation: prefixing with
/// `env VAR=... screenshotter` changes argv[0], which defeats command allowlisting.
func shotDir(from env: [String: String], flag: String? = nil) -> String {
    if let d = flag, !d.isEmpty { return absolutePath(d) }
    guard let d = env["SCREENSHOTTER_DIR"], !d.isEmpty else { return "/tmp" }
    return absolutePath(d)
}

/// Delete auto-named shots older than `days`. Never touches anything that isn't
/// `screenshotter_*.png`, so a shared directory (or /tmp) stays intact.
@discardableResult
func prune(dir: String, olderThanDays days: Int) -> Int {
    guard days > 0 else { return 0 }
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return 0 }

    let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
    var removed = 0
    for name in entries where name.hasPrefix(autoPrefix) && name.hasSuffix(autoSuffix) {
        let path = (dir as NSString).appendingPathComponent(name)
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let modified = attrs[.modificationDate] as? Date,
              modified < cutoff else { continue }
        if (try? fm.removeItem(atPath: path)) != nil { removed += 1 }
    }
    return removed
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
    var op: String?         // "capture" (default) or "list"
    var all: Bool?          // list: include background windows too
    var output: String      // file path to write; ignored for "list"
    var display: Int?       // display index (0-based); ignored when window is set
    var window: String?     // capture window whose title/app name contains this string
    var width: Int?         // resize output to this width (preserving aspect ratio)
    var scale: Double?      // resize output by this factor, e.g. 0.5
    var pruneDir: String?   // directory of auto-named shots to prune after writing
    var retentionDays: Int? // age threshold for pruneDir
}

struct WindowInfo: Codable {
    var app: String
    var title: String
    var width: Int
    var height: Int
    var onScreen: Bool
}

struct Resp: Codable {
    var ok: Bool
    var error: String?
    var windows: [WindowInfo]?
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
        if req.op == "list" {
            let windows = windowList(try await shareableContent(), includeBackground: req.all ?? false)
            sendAll(fd: clientFd, data: jsonLine(Resp(ok: true, error: nil, windows: windows)))
            return
        }

        let png = try await capture(req: req)
        let url = URL(fileURLWithPath: req.output)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try png.write(to: url)
        sendAll(fd: clientFd, data: jsonLine(Resp(ok: true, error: nil)))

        // The client passes its own resolved directory, so pruning follows
        // SCREENSHOTTER_DIR from the caller's environment rather than launchd's.
        if let dir = req.pruneDir {
            prune(dir: dir, olderThanDays: req.retentionDays ?? defaultRetentionDays)
        }
    } catch {
        sendAll(fd: clientFd, data: jsonLine(Resp(ok: false, error: describe(error))))
    }
}

func runDaemon() -> Never {
    // launchd starts this binary directly, so the process has no window-server
    // connection until something asks CoreGraphics for one. SCContentFilter's
    // window initialiser calls into SkyLight, which asserts on an uninitialised
    // connection and aborts the whole daemon — the display path only worked by
    // accident, because CGMainDisplayID() happens to initialise it first.
    _ = CGMainDisplayID()

    let env = ProcessInfo.processInfo.environment
    let dir = shotDir(from: env)
    let days = retentionDays(from: env)
    let removed = prune(dir: dir, olderThanDays: days)
    if removed > 0 {
        fputs("pruned \(removed) shot(s) older than \(days)d from \(dir)\n", stderr)
    }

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

func autoOutputPath(dir: String) -> String {
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyyMMdd_HHmmss"
    return (dir as NSString).appendingPathComponent("\(autoPrefix)\(fmt.string(from: Date()))\(autoSuffix)")
}

/// The daemon runs with cwd `/`, so a relative path from the client would be
/// written somewhere the caller never asked for (and usually fails read-only).
func absolutePath(_ path: String) -> String {
    let expanded = (path as NSString).expandingTildeInPath
    guard !(expanded as NSString).isAbsolutePath else { return expanded }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(expanded).standardized.path
}

func connectToDaemon() -> Int32 {
    let fd = makeUnixSocket()
    guard withSockaddr(socketPath, { connect(fd, $0, $1) }) == 0 else {
        fputs("error: cannot connect to screenshotter daemon\n", stderr)
        fputs("Load it: launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/io.sweeney.screenshotter.plist\n", stderr)
        exit(1)
    }
    return fd
}

func request(_ req: Req) -> Resp {
    let fd = connectToDaemon()
    defer { close(fd) }

    sendAll(fd: fd, data: jsonLine(req))

    guard let line = recvLine(fd: fd), let resp = parseJSON(Resp.self, line) else {
        fputs("error: daemon closed the connection without replying (it may have crashed)\n", stderr)
        die("check /tmp/screenshotter-daemon.log")
    }
    return resp
}

func runList(all: Bool) -> Never {
    let resp = request(Req(op: "list", all: all, output: ""))
    guard resp.ok else { die(resp.error ?? "unknown error") }

    let windows = resp.windows ?? []
    guard !windows.isEmpty else {
        die(all ? "no capturable windows found"
                : "no on-screen windows found — try 'screenshotter --list --all'")
    }

    let appWidth = min(28, windows.map(\.app.count).max() ?? 3)
    for w in windows {
        let app = w.app.padding(toLength: max(appWidth, w.app.count), withPad: " ", startingAt: 0)
        let size = "\(w.width)x\(w.height)"
        let flag = w.onScreen ? "" : "  (background)"
        print("\(app)  \(size.padding(toLength: 11, withPad: " ", startingAt: 0))  \(w.title)\(flag)")
    }
    exit(0)
}

func runCapture(req: Req) -> Never {
    let resp = request(req)
    guard resp.ok else { die(resp.error ?? "unknown error") }
    print(req.output)
    exit(0)
}

// ── argument parsing & dispatch ───────────────────────────────────────────────

var isDaemon = false
var isList = false
var listAll = false
var dirFlag: String? = nil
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
    case "-l", "--list":
        isList = true
    case "-a", "--all":
        listAll = true
    case "-d", "--dir":
        guard let next = args.first else { die("--dir requires a PATH argument") }
        dirFlag = next
        args = args.dropFirst()
    case "-h", "--help":
        print("""
        Usage:
          screenshotter                         auto-named file, print path to stdout
          screenshotter -o PATH                 write to PATH, print path to stdout
          screenshotter --dir PATH              directory for auto-named files
          screenshotter --list                  list on-screen windows
          screenshotter --list --all            also list background windows
          screenshotter --window NAME           capture window matching NAME (title or app)
          screenshotter --display N             capture display N (0-based, default: main)
          screenshotter --width N               resize to N pixels wide
          screenshotter --scale N               resize by factor N (e.g. 0.5)
          screenshotter -h                      show this help

        Examples:
          screenshotter --list
          screenshotter --window "my app"
          screenshotter --window Safari --width 1200 -o /tmp/safari.png
          screenshotter --dir ~/shots --scale 0.5

        Environment:
          SCREENSHOTTER_DIR              directory for auto-named shots (default: /tmp)
          SCREENSHOTTER_RETENTION_DAYS   auto-delete shots older than this (default: \(defaultRetentionDays), 0 disables)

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
} else if isList {
    runList(all: listAll)
} else {
    let env = ProcessInfo.processInfo.environment
    let dir = shotDir(from: env, flag: dirFlag)

    // Only auto-named shots live in the managed directory, so only they get pruned.
    let output: String
    var pruneTarget: String? = nil
    if let explicit = outputPath {
        output = absolutePath(explicit)
    } else {
        output = autoOutputPath(dir: dir)
        pruneTarget = dir
    }

    runCapture(req: Req(
        op: "capture",
        output: output,
        display: displayIndex,
        window: windowQuery,
        width: targetWidth,
        scale: targetScale,
        pruneDir: pruneTarget,
        retentionDays: retentionDays(from: env)
    ))
}
