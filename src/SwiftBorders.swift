// SwiftBorders -- an independent border daemon for macOS.
//
// Written from scratch in Swift against AppKit/CoreGraphics, the public
// Accessibility API for window events, and a small number of SkyLight
// entry points loaded via dlsym (window corner radii query).
//
// Behavioural contract (shared with the tray app that drives it):
//   borders_bin [key=value ...]   starts the daemon, or, if one is already
//                                 running, forwards the options to it and exits.
// Options: width=<float>, order=above|below,
//   hidpi=on|off, enabled=on|off, ax_focus=on|off,
//   active_color=<color>,
//   blacklist=<name,...>, whitelist=<name,...>, apply-to=<window id>
// Colors: 0xAARRGGBB, glow(0xAARRGGBB)
//
// Architecture:
//   * Focused-window tracking is event-driven through AXObserver
//     (focused/moved/resized notifications, logical frames); a slower
//     CGWindowList reconciliation poll is the fallback when the process
//     is not Accessibility-trusted and as a safety net (e.g. recreating a
//     border window that ended up in the wrong Space).
//   * Border windows belong to the Space of their target window (no
//     canJoinAllSpaces), so WindowServer animates them together with the
//     target across Space switches instead of the daemon chasing
//     presentation frames.
//   * The ring is drawn *outside* the target window; per-corner radii are
//     queried from WindowServer (SLSWindowQuery) so the ring hugs the
//     window's actual corners.
//   * Settings IPC between invocations is a Unix domain socket carrying a
//     JSON array of the argument strings.

import AppKit
import ApplicationServices
import QuartzCore
import Darwin

private let versionString = "swiftborders v0.1.0"

private func logLine(_ message: String) {
    let url = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Logs/swiftborders.log")
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: url.path) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }
    if let handle = try? FileHandle(forWritingTo: url),
       let data = "[\(Date())] \(message)\n".data(using: .utf8) {
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(data)
    }
}

// MARK: - SkyLight (loaded lazily, used only for corner radii)

private enum SkyLight {
    private static let library: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let library, let pointer = dlsym(library, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    private typealias MainCIDFn = @convention(c) () -> UInt32
    private typealias QueryCreateFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias QueryRunFn = @convention(c) (UInt32, UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
    private typealias CopyWindowsFn = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
    private typealias IteratorCountFn = @convention(c) (UnsafeMutableRawPointer) -> Int
    private typealias IteratorWindowIDFn = @convention(c) (UnsafeMutableRawPointer, Int) -> UInt32
    private typealias IteratorRadiiFn = @convention(c) (UnsafeMutableRawPointer, Int) -> CFArray?

    /// Per-window corner radii [topLeft, topRight, bottomRight, bottomLeft]
    /// for every window WindowServer currently knows about.
    static func cornerRadiiByWindow() -> [CGWindowID: [CGFloat]] {
        guard let mainCID = symbol("SLSMainConnectionID", as: MainCIDFn.self),
              let create = symbol("SLSWindowQueryCreate", as: QueryCreateFn.self),
              let run = symbol("SLSWindowQueryRun", as: QueryRunFn.self),
              let copyWindows = symbol("SLSWindowQueryResultCopyWindows", as: CopyWindowsFn.self),
              let count = symbol("SLSWindowIteratorGetCount", as: IteratorCountFn.self),
              let windowID = symbol("SLSWindowIteratorGetWindowID", as: IteratorWindowIDFn.self),
              let radii = symbol("SLSWindowIteratorGetCornerRadii", as: IteratorRadiiFn.self),
              let query = create(nil, nil),
              let result = run(mainCID(), query),
              let iterator = copyWindows(result) else {
            return [:]
        }
        defer {
            Unmanaged<AnyObject>.fromOpaque(iterator).release()
            Unmanaged<AnyObject>.fromOpaque(result).release()
            Unmanaged<AnyObject>.fromOpaque(query).release()
        }

        var output: [CGWindowID: [CGFloat]] = [:]
        for index in 0..<count(iterator) {
            let id = CGWindowID(windowID(iterator, index))
            guard let array = radii(iterator, index) else { continue }
            var values: [CGFloat] = []
            for corner in 0..<min(4, CFArrayGetCount(array)) {
                let number = unsafeBitCast(
                    CFArrayGetValueAtIndex(array, corner), to: CFNumber.self)
                var value: CGFloat = 0
                CFNumberGetValue(number, .cgFloatType, &value)
                values.append(value)
            }
            if values.count == 4 {
                output[id] = values
            }
        }
        return output
    }

    private typealias TxCreateFn = @convention(c) (UInt32) -> UnsafeMutableRawPointer?
    private typealias TxMoveFn = @convention(c) (UnsafeMutableRawPointer, UInt32, CGPoint) -> Void
    private typealias TxCommitFn = @convention(c) (UnsafeMutableRawPointer, UInt32) -> Void

    /// Moves a window to an exact origin via a SkyLight transaction
    /// (CGS coordinates: top-left of the main display, y down). Used for
    /// pure translations during drags: cheaper and lower-latency than an
    /// AppKit setFrame per tick, and not subject to AppKit's frame
    /// constraining.
    static func moveWindow(_ wid: UInt32, toCGSOrigin origin: CGPoint) {
        guard let mainCID = symbol("SLSMainConnectionID", as: MainCIDFn.self),
              let create = symbol("SLSTransactionCreate", as: TxCreateFn.self),
              let move = symbol("SLSTransactionMoveWindowWithGroup", as: TxMoveFn.self),
              let commit = symbol("SLSTransactionCommit", as: TxCommitFn.self),
              let transaction = create(mainCID()) else { return }
        move(transaction, wid, origin)
        commit(transaction, 0)
        Unmanaged<AnyObject>.fromOpaque(transaction).release()
    }
}

// MARK: - Settings

enum ColorKind: Equatable {
    case solid
    case glow
}

struct ColorStyle {
    var kind: ColorKind = .solid
    var color: UInt32 = 0xffe1e3e4

    var alpha: UInt8 { UInt8((color >> 24) & 0xff) }
    var isVisible: Bool { alpha > 0 }

    func nsColor(_ value: UInt32) -> NSColor {
        NSColor(
            red: CGFloat((value >> 16) & 0xff) / 255.0,
            green: CGFloat((value >> 8) & 0xff) / 255.0,
            blue: CGFloat(value & 0xff) / 255.0,
            alpha: CGFloat((value >> 24) & 0xff) / 255.0
        )
    }
}

struct Settings {
    var enabled = true
    var width: CGFloat = 4
    var orderAbove = true
    var hidpi = false
    var axFocus = false
    var active = ColorStyle(kind: .solid, color: 0xffe1e3e4)
    var blacklist: Set<String> = []
    var whitelist: Set<String> = []
    var overrides: [CGWindowID: Settings] = [:]
}

private func parseHexColor(_ text: String) -> UInt32? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") else { return nil }
    return UInt32(trimmed.dropFirst(2), radix: 16)
}

private func parseColorStyle(_ value: String) -> ColorStyle? {
    let v = value.trimmingCharacters(in: .whitespaces)
    if v.hasPrefix("glow(") && v.hasSuffix(")") {
        guard let c = parseHexColor(String(v.dropFirst(5).dropLast())) else { return nil }
        return ColorStyle(kind: .glow, color: c)
    }
    guard let c = parseHexColor(v) else { return nil }
    return ColorStyle(kind: .solid, color: c)
}

/// Applies `key=value` arguments onto `settings`. Returns true if any
/// argument was understood. `apply-to=<id>` redirects the following
/// options of the same invocation into a per-window override.
@discardableResult
private func applyArguments(_ args: [String], to settings: inout Settings) -> Bool {
    var understood = false
    var segment = settings
    var pendingOverride: CGWindowID?

    func flushSegment() {
        if let id = pendingOverride {
            settings.overrides[id] = segment
        } else {
            let overrides = settings.overrides
            settings = segment
            settings.overrides = overrides
        }
    }

    for arg in args {
        guard let eq = arg.firstIndex(of: "=") else { continue }
        let key = String(arg[..<eq])
        let value = String(arg[arg.index(after: eq)...])
        switch key {
        case "active_color":
            if let c = parseColorStyle(value) { segment.active = c; understood = true }
        case "width":
            if let w = Double(value) { segment.width = CGFloat(w); understood = true }
        case "order":
            segment.orderAbove = value != "below"; understood = true
        case "hidpi":
            segment.hidpi = value == "on"; understood = true
        case "ax_focus":
            segment.axFocus = value == "on"; understood = true
        case "enabled":
            segment.enabled = value == "on"; understood = true
        case "blacklist":
            segment.blacklist = Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
            understood = true
        case "whitelist":
            segment.whitelist = Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
            understood = true
        case "apply-to":
            if let id = UInt32(value) {
                flushSegment()
                pendingOverride = CGWindowID(id)
                segment = settings.overrides[pendingOverride!] ?? settings
                understood = true
            }
        case "blur_radius":
            understood = true // accepted for compatibility; glow uses a fixed soft halo
        default:
            break
        }
    }
    flushSegment()
    return understood
}

// MARK: - Unix socket IPC

private var socketPath: String {
    (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("macframe.swiftborders.sock")
}

private func makeUnixAddress(path: String) -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    withUnsafeMutablePointer(to: &addr.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { chars in
            _ = strncpy(chars, path, capacity - 1)
        }
    }
    return addr
}

private func connectToSocket(path: String) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    var addr = makeUnixAddress(path: path)
    let result = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if result != 0 { close(fd); return -1 }
    return fd
}

private func sendAll(fd: Int32, data: Data) {
    data.withUnsafeBytes { raw in
        var sent = 0
        while sent < raw.count {
            let n = raw.baseAddress!.advanced(by: sent).assumingMemoryBound(to: CChar.self)
            let written = send(fd, n, raw.count - sent, 0)
            if written <= 0 { break }
            sent += written
        }
    }
}

/// If a daemon is already listening, forwards the arguments and returns
/// true (the caller should exit). Otherwise returns false.
private func forwardArgumentsIfDaemonRunning(_ args: [String]) -> Bool {
    let fd = connectToSocket(path: socketPath)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var payload = Data()
    if let json = try? JSONSerialization.data(withJSONObject: args) { payload = json }
    payload.append(0x0a)
    sendAll(fd: fd, data: payload)
    shutdown(fd, SHUT_WR)
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var sink = [UInt8](repeating: 0, count: 256)
    while recv(fd, &sink, sink.count, 0) > 0 {}
    return true
}

private func listenSocket(path: String) -> Int32 {
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    var addr = makeUnixAddress(path: path)
    let bound = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bound == 0, listen(fd, 16) == 0 else { close(fd); return -1 }
    return fd
}

// MARK: - Border windows

private final class BorderPanel: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class BorderWindow {
    let window: BorderPanel
    let createdAt = Date()
    private var lastSize = NSSize.zero
    private var lastSignature = ""
    private var drawingContainer: CALayer?
    var lastDesiredFrame: CGRect?

    /// Extra frame outset on glow styles so the halo/shadow has room
    /// outside the ring instead of being clipped by the window frame.
    static let glowPadding: CGFloat = 26

    init() {
        window = BorderPanel(
            contentRect: .zero,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        // Per-Space windows (no canJoinAllSpaces): WindowServer animates
        // them together with their target window across Space switches.
        window.collectionBehavior = [.fullScreenAuxiliary]
        let content = NSView(frame: .zero)
        content.wantsLayer = true
        window.contentView = content
    }

    // radii: [topLeft, topRight, bottomRight, bottomLeft] of the target
    // window. The border window frame is the target frame outset by
    // width (+ glow padding); the ring band hugs the target's outline.
    func configure(style: ColorStyle, width: CGFloat, radii: [CGFloat], frame: CGRect, contentOffset: CGPoint = .zero, contentSize: NSSize? = nil) {
        let size = frame.size
        let drawSize = contentSize ?? size
        let signature = "\(style.kind)|\(style.color)|\(width)|\(radii)|\(drawSize.width)x\(drawSize.height)"
        let needsRebuild = signature != lastSignature || size != lastSize
        lastSignature = signature
        lastSize = size

        guard let root = window.contentView?.layer else { return }
        root.frame = CGRect(origin: .zero, size: size)

        // Layers live in a container sized to the *desired* (unclamped)
        // frame; clamping the AppKit window to the screen only shifts the
        // container origin -- an offset-only change during a drag must not
        // rebuild layers (that reads as jitter).
        let container: CALayer
        if !needsRebuild, let existing = drawingContainer {
            container = existing
        } else {
            root.sublayers?.forEach { $0.removeFromSuperlayer() }
            let created = CALayer()
            created.frame = CGRect(origin: contentOffset, size: drawSize)
            root.addSublayer(created)
            drawingContainer = created
            container = created
            buildLayers(style: style, width: width, radii: radii, drawSize: drawSize, into: container)
        }
        container.frame = CGRect(origin: contentOffset, size: drawSize)
    }

    private func buildLayers(style: ColorStyle, width: CGFloat, radii: [CGFloat], drawSize: NSSize, into root: CALayer) {
        let pad = style.kind == .glow ? Self.glowPadding : 0
        let bounds = CGRect(origin: .zero, size: drawSize)
        let outerRect = bounds.insetBy(dx: pad, dy: pad)
        let innerRect = outerRect.insetBy(dx: width, dy: width)
        let outerRadii = radii.map { $0 + width }

        let outerPath = Self.roundedPath(outerRect, radii: outerRadii)
        let innerPath = Self.roundedPath(innerRect, radii: radii)
        let ringPath = CGMutablePath()
        ringPath.addPath(outerPath)
        ringPath.addPath(innerPath)

        func addGlowStrokes(color: UInt32) {
            // Gradient from the window edge outward, under the ring:
            // many thin overlapping strokes with a smooth (cosine)
            // falloff. A blurred shadow of the thin ring alone turns
            // out nearly invisible (its alpha dilutes over the blur
            // radius), so the glow is drawn explicitly. Alpha at the
            // ring's outer edge is constant at any border width, and
            // the visible tail beyond the ring grows with the width.
            let extent = min(22, max(10, width * 1.4))
            let steps = 24
            let total = width + extent
            for i in 0..<steps {
                let distance = total * (CGFloat(i) + 0.5) / CGFloat(steps)
                let rect = innerRect.insetBy(dx: -distance, dy: -distance)
                let strokeRadii = radii.map { $0 + distance }
                let layer = CAShapeLayer()
                layer.path = Self.roundedPath(rect, radii: strokeRadii)
                layer.fillColor = NSColor.clear.cgColor
                let alpha: CGFloat
                if distance <= width {
                    alpha = 0.42 - 0.08 * (width > 0 ? distance / width : 1)
                } else {
                    let t = (distance - width) / extent
                    alpha = 0.34 * 0.5 * (1 + cos(.pi * min(1, t)))
                }
                layer.strokeColor = style.nsColor(color)
                    .withAlphaComponent(alpha).cgColor
                layer.lineWidth = total / CGFloat(steps) * 1.8
                root.addSublayer(layer)
            }
        }

        switch style.kind {
        case .solid, .glow:
            if style.kind == .glow {
                addGlowStrokes(color: style.color)
            }
            let ring = CAShapeLayer()
            ring.path = ringPath
            ring.fillRule = .evenOdd
            ring.fillColor = style.nsColor(style.color).cgColor
            root.addSublayer(ring)
        }
    }

    /// Rounded-rect path with independent per-corner radii.
    /// radii order: [topLeft, topRight, bottomRight, bottomLeft];
    /// layer coordinates have origin bottom-left, y up.
    static func roundedPath(_ rect: CGRect, radii: [CGFloat]) -> CGPath {
        let tl = radii.count > 0 ? radii[0] : 0
        let tr = radii.count > 1 ? radii[1] : 0
        let br = radii.count > 2 ? radii[2] : 0
        let bl = radii.count > 3 ? radii[3] : 0
        let path = CGMutablePath()
        let minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        path.move(to: CGPoint(x: minX + tl, y: maxY))
        path.addLine(to: CGPoint(x: maxX - tr, y: maxY))
        path.addArc(center: CGPoint(x: maxX - tr, y: maxY - tr), radius: tr,
                    startAngle: .pi / 2, endAngle: 0, clockwise: true)
        path.addLine(to: CGPoint(x: maxX, y: minY + br))
        path.addArc(center: CGPoint(x: maxX - br, y: minY + br), radius: br,
                    startAngle: 0, endAngle: -.pi / 2, clockwise: true)
        path.addLine(to: CGPoint(x: minX + bl, y: minY))
        path.addArc(center: CGPoint(x: minX + bl, y: minY + bl), radius: bl,
                    startAngle: -.pi / 2, endAngle: .pi, clockwise: true)
        path.addLine(to: CGPoint(x: minX, y: maxY - tl))
        path.addArc(center: CGPoint(x: minX + tl, y: maxY - tl), radius: tl,
                    startAngle: .pi, endAngle: .pi / 2, clockwise: true)
        path.closeSubpath()
        return path
    }
}

// MARK: - Daemon

private func axObserverCallback(
    _ observer: AXObserver?,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let daemon = Unmanaged<BorderDaemon>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    // AXObserver callbacks run on the main runloop (the observer source
    // is added there), so move/resize can be applied synchronously --
    // an extra main-queue hop per event is what made the border trail
    // and jitter while dragging.
    if name == kAXWindowMovedNotification || name == kAXResizedNotification {
        daemon.handleAXNotification(name: name, element: element)
    } else {
        DispatchQueue.main.async { daemon.synchronize() }
    }
}

final class BorderDaemon {
    var settings = Settings()
    private var borders: [CGWindowID: BorderWindow] = [:]
    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?
    private var pollTimer: Timer?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private var axObserver: AXObserver?
    private var axObservedPID: pid_t?
    private var axWindowElement: AXUIElement?
    private var axTrusted = false
    private var lastLoggedFocusedID: CGWindowID?
    private var nilFocusStreak = 0
    private var wrongSpaceSince: [CGWindowID: Date] = [:]
    private var dragTimer: Timer?
    private var dragTrackingStartedAt: Date?
    private var radiiCache: [CGWindowID: [CGFloat]] = [:]
    private var radiiRefreshedAt = Date.distantPast

    func start(listenFD: Int32) {
        self.listenFD = listenFD
        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: .main)
        source.setEventHandler { [weak self] in self?.acceptClient() }
        source.resume()
        listenSource = source

        axTrusted = AXIsProcessTrusted()
        if !axTrusted {
            // Accessibility trust is per-executable identity: this daemon
            // (borders_bin) is not covered by the tray app's grant. One
            // harmless AX query makes the system register this executable
            // in the Accessibility list so the user can allow it there.
            var probe: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(
                AXUIElementCreateSystemWide(),
                kAXFocusedApplicationAttribute as CFString,
                &probe
            )
        }
        logLine("AX trusted: \(axTrusted)")

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.synchronize()
        }
        center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            // Do not touch windows synchronously here (Space teardown is in
            // flight); just re-check shortly after the switch settles. The
            // wrong-Space recreation in synchronize() handles the rest.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.synchronize() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.synchronize() }
        }

        // AX events drive focus/move updates when trusted; the timer is
        // a safety net and also detects drags (see below), so it stays
        // at 10 Hz regardless -- a snapshot copy at that rate is cheap.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.synchronize()
        }
        synchronize()
    }

    private func acceptClient() {
        var clientAddr = sockaddr()
        var length = socklen_t(MemoryLayout<sockaddr>.size)
        let fd = accept(listenFD, &clientAddr, &length)
        guard fd >= 0 else { return }
        defer { close(fd) }

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let read = recv(fd, &buffer, buffer.count, 0)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let args = object as? [String] else {
            logLine("Ignored malformed IPC payload (\(data.count) bytes)")
            return
        }
        if args == ["__quit"] {
            logLine("Quit requested via IPC")
            exit(0)
        }
        var updated = settings
        if applyArguments(args, to: &updated) {
            settings = updated
            logLine("Applied settings via IPC: \(args.joined(separator: " "))")
            synchronize()
        }
    }

    // MARK: Accessibility tracking

    private func ensureAXObserver(for pid: pid_t) {
        if axObserver != nil, axObservedPID == pid { return }
        axTrusted = AXIsProcessTrusted()
        guard axTrusted else { return }
        if let old = axObserver {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(old),
                .commonModes
            )
            axObserver = nil
            axWindowElement = nil
        }
        var observer: AXObserver?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverCreate(pid, axObserverCallback, &observer) == .success,
              let observer else { return }
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXObserverAddNotification(observer, appElement, kAXFocusedWindowChangedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, appElement, kAXMainWindowChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        axObserver = observer
        axObservedPID = pid
    }

    private func axFocusedWindow(pid: pid_t) -> (element: AXUIElement, id: CGWindowID)? {
        let appElement = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(value, to: AXUIElement.self)
        guard let windowID = axWindowID(of: element) else { return nil }
        return (element, windowID)
    }

    private func updateAXWindowNotifications(element: AXUIElement) {
        guard let observer = axObserver else { return }
        if let previous = axWindowElement, previous !== element {
            _ = AXObserverRemoveNotification(observer, previous, kAXWindowMovedNotification as CFString)
            _ = AXObserverRemoveNotification(observer, previous, kAXResizedNotification as CFString)
            _ = AXObserverRemoveNotification(observer, previous, kAXWindowMiniaturizedNotification as CFString)
            _ = AXObserverRemoveNotification(observer, previous, kAXWindowDeminiaturizedNotification as CFString)
        }
        guard axWindowElement !== element else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        _ = AXObserverAddNotification(observer, element, kAXWindowMovedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, element, kAXResizedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, element, kAXWindowMiniaturizedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, element, kAXWindowDeminiaturizedNotification as CFString, refcon)
        axWindowElement = element
    }

    func handleAXNotification(name: String, element: AXUIElement) {
        let isMoveOrResize = name == kAXWindowMovedNotification || name == kAXResizedNotification
        if isMoveOrResize, let current = axWindowElement, CFEqual(current, element) {
            // Cheap path while dragging/resizing: update only this
            // window's border frame from the event's element, without a
            // full snapshot (two CGWindowList copies per event is what
            // made the border trail and jitter during drags).
            applyAXMoveFastPath(element: element)
            return
        }
        synchronize()
    }

    private func applyAXMoveFastPath(element: AXUIElement) {
        guard let windowID = axWindowID(of: element),
              windowID == lastLoggedFocusedID,
              let border = borders[windowID],
              let info = snapshot().first(where: { $0.id == windowID }) else {
            synchronize()
            return
        }
        // Geometry always comes from CGWindowList, never from AX: some
        // apps (Electron/Chromium) report transiently wrong AX frames
        // (e.g. including window-shadow insets on click), which made the
        // border briefly swell. AX is only used for event timing and
        // focused-window identity.
        let targetFrame = quartzToAppKit(info.frame)
        let effective = settings.overrides[windowID] ?? settings
        let glowPad = effective.active.kind == .glow ? BorderWindow.glowPadding : 0
        let outset = effective.width + glowPad
        positionBorder(border, targetFrame: targetFrame, outset: outset, effective: effective)
        border.configure(
            style: effective.active,
            width: effective.width,
            radii: radii(for: windowID),
            frame: border.lastDesiredFrame ?? targetFrame
        )
    }

    private func axWindowID(of element: AXUIElement) -> CGWindowID? {
        guard let library = dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/HIServices",
            RTLD_LAZY),
              let symbolPointer = dlsym(library, "_AXUIElementGetWindow") else { return nil }
        typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32
        let getWindow = unsafeBitCast(symbolPointer, to: GetWindowFn.self)
        var windowID = CGWindowID(0)
        return getWindow(element, &windowID) == 0 && windowID != 0 ? windowID : nil
    }

    // MARK: Window snapshot

    private struct WindowInfo {
        var id: CGWindowID
        var pid: pid_t
        var owner: String
        var frame: CGRect // Quartz (top-left origin) coordinates
    }

    private func snapshot() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        var result: [WindowInfo] = []
        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID else { continue }
            let owner = entry[kCGWindowOwnerName as String] as? String ?? ""
            if !settings.blacklist.isEmpty && settings.blacklist.contains(owner.lowercased()) { continue }
            if !settings.whitelist.isEmpty && !settings.whitelist.contains(owner.lowercased()) { continue }

            var frame = CGRect.zero
            if let bounds = entry[kCGWindowBounds as String] as? [String: Any] {
                frame = CGRect(
                    x: (bounds["X"] as? NSNumber)?.doubleValue ?? 0,
                    y: (bounds["Y"] as? NSNumber)?.doubleValue ?? 0,
                    width: (bounds["Width"] as? NSNumber)?.doubleValue ?? 0,
                    height: (bounds["Height"] as? NSNumber)?.doubleValue ?? 0
                )
            }
            guard frame.width >= 40, frame.height >= 40 else { continue }
            result.append(WindowInfo(id: id, pid: pid, owner: owner, frame: frame))
        }
        return result
    }

    private func onscreenWindowIDs() -> Set<CGWindowID> {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }
        return Set(list.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
    }

    private func quartzToAppKit(_ rect: CGRect) -> CGRect {
        let screens = NSScreen.screens
        guard let main = screens.first(where: { $0.frame.minX == 0 && $0.frame.minY == 0 }) ?? screens.first else {
            return rect
        }
        return CGRect(x: rect.minX, y: main.frame.height - rect.maxY, width: rect.width, height: rect.height)
    }

    private func level(for settings: Settings, isFocused: Bool = true) -> NSWindow.Level {
        // Just above normal windows (0), but below floating panels, the
        // Dock (20), notifications (23) and the menu bar (24): the border
        // must never draw over those. Trade-off: at the very top edge the
        // top band is clipped by the menu bar instead of drawing over it.
        if isFocused && settings.orderAbove {
            return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.normalWindow)) + 1)
        }
        return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.normalWindow)) - 1)
    }

    private func radii(for windowID: CGWindowID) -> [CGFloat] {
        radiiCache[windowID] ?? [12, 12, 12, 12]
    }

    /// Sets the border window to the target frame outset by `outset`.
    /// AppKit constrains window frames to the screen's visible frame,
    /// silently shifting a frame that extends past the menu bar back
    /// inside -- which would move the ring off the target's edges when
    /// the target is pushed against/under the menu bar. After setFrame,
    /// restore the exact desired origin with a SkyLight transaction
    /// (AppKit keeps the size, only the origin was shifted). Also
    /// re-applied after orderFront in synchronize(), which can re-assert
    /// AppKit's clamped frame. Returns the desired (unclamped) frame.
    private func positionBorder(_ border: BorderWindow, targetFrame: CGRect, outset: CGFloat, effective: Settings, isFocused: Bool = true) -> CGRect {
        let desired = targetFrame.insetBy(dx: -outset, dy: -outset)
        border.lastDesiredFrame = desired
        border.window.level = level(for: effective, isFocused: isFocused)
        if border.window.frame != desired {
            border.window.setFrame(desired, display: false)
        }
        restoreDesiredOrigin(border: border, desired: desired, targetFrame: targetFrame)
        return desired
    }

    private func restoreDesiredOrigin(border: BorderWindow, desired: CGRect, targetFrame: CGRect) {
        guard let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(CGPoint(x: targetFrame.midX, y: targetFrame.midY)) }) ?? NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: targetFrame.midX, y: targetFrame.midY)) }),
              !screen.visibleFrame.contains(desired) else { return }
        let mainHeight = NSScreen.screens.first(where: { $0.frame.minX == 0 && $0.frame.minY == 0 })?.frame.height ?? screen.frame.height
        let origin = CGPoint(x: desired.minX, y: mainHeight - desired.maxY)
        SkyLight.moveWindow(UInt32(border.window.windowNumber), toCGSOrigin: origin)
    }

    // While the user drags a window, update its border from CGWindowList
    // presentation frames at display rate. AX moved notifications do not
    // fire for many windows (e.g. Electron/Chromium), which otherwise
    // leaves the border trailing the drag at poller cadence.
    private func startDragTracking() {
        guard dragTimer == nil else { return }
        dragTrackingStartedAt = Date()
        dragTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.dragTick()
        }
    }

    private func stopDragTracking() {
        dragTimer?.invalidate()
        dragTimer = nil
        dragTrackingStartedAt = nil
    }

    private func dragTick() {
        guard let started = dragTrackingStartedAt,
              Date().timeIntervalSince(started) < 30 else {
            stopDragTracking()
            return
        }
        guard let fid = lastLoggedFocusedID,
              let info = snapshot().first(where: { $0.id == fid }) else {
            stopDragTracking()
            synchronize()
            return
        }
        let effective = settings.overrides[fid] ?? settings
        let targetFrame = quartzToAppKit(info.frame)
        let glowPad = effective.active.kind == .glow ? BorderWindow.glowPadding : 0
        let outset = effective.width + glowPad
        if let border = borders[fid] {
            let desired = targetFrame.insetBy(dx: -outset, dy: -outset)
            if let last = border.lastDesiredFrame, last.size == desired.size,
               border.window.frame.size == desired.size, last.origin != desired.origin {
                // Pure translation at unchanged size: a SkyLight
                // transaction move is far cheaper than an AppKit
                // setFrame + configure cycle and lands in the same
                // WindowServer commit as the target window's own move.
                let mainHeight = NSScreen.screens.first(where: { $0.frame.minX == 0 && $0.frame.minY == 0 })?.frame.height
                    ?? NSScreen.main?.frame.height ?? 0
                let origin = CGPoint(x: desired.minX, y: mainHeight - desired.maxY)
                SkyLight.moveWindow(UInt32(border.window.windowNumber), toCGSOrigin: origin)
                border.lastDesiredFrame = desired
            } else {
                let desired = positionBorder(border, targetFrame: targetFrame, outset: outset, effective: effective)
                border.configure(
                    style: effective.active,
                        width: effective.width,
                    radii: radii(for: fid),
                    frame: desired
                )
            }
        }
        if NSEvent.pressedMouseButtons == 0 {
            stopDragTracking()
        }
    }

    func synchronize() {
        let windows = snapshot()
        guard settings.enabled else {
            for border in borders.values { border.window.orderOut(nil) }
            return
        }

        if dragTimer == nil, NSEvent.pressedMouseButtons != 0 {
            startDragTracking()
        }

        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var focused = windows.first { $0.pid == frontmostPID }

        // Accessibility supplies the exact focused window identity;
        // geometry always comes from the CGWindowList snapshot below
        // (AX frames transiently include shadow insets in some apps).
        var axUsed = false
        if let pid = frontmostPID {
            // Re-checks trust each time (also enables AX live when the user
            // grants it in System Settings without restarting the daemon).
            ensureAXObserver(for: pid)
        }
        if axTrusted, let pid = frontmostPID {
            if let ax = axFocusedWindow(pid: pid) {
                updateAXWindowNotifications(element: ax.element)
                if let match = windows.first(where: { $0.id == ax.id }) {
                    focused = match
                    axUsed = true
                }
            }
        }

        let focusedID = focused?.id
        // Snapshot/focus can briefly vanish mid-switch (app activation or
        // Space animation); keep the previous borders until the absence
        // persists for a few cycles instead of flashing everything off.
        if focusedID == nil {
            nilFocusStreak += 1
            if nilFocusStreak < 3 { return }
        } else {
            nilFocusStreak = 0
        }
        if focusedID != lastLoggedFocusedID {
            lastLoggedFocusedID = focusedID
            logLine("Focused window: \(focusedID.map(String.init) ?? "none") source=\(axUsed ? "AX" : "poll") tracked=\(windows.count)")
        }

        if Date().timeIntervalSince(radiiRefreshedAt) > 2.0 {
            radiiRefreshedAt = Date()
            let queried = SkyLight.cornerRadiiByWindow()
            if !queried.isEmpty { radiiCache = queried }
        }

        let onscreenIDs = onscreenWindowIDs()
        let visibleIDs = Set(windows.map(\.id))

        for (id, border) in borders where !visibleIDs.contains(id) {
            border.window.orderOut(nil)
            borders.removeValue(forKey: id)
        }

        for info in windows {
            let effective = settings.overrides[info.id] ?? settings
            let style = effective.active
            guard info.id == focusedID, style.isVisible else {
                if let border = borders[info.id] {
                    border.window.orderOut(nil)
                    borders.removeValue(forKey: info.id)
                }
                continue
            }

            // A border created during a Space-switch animation may belong
            // to the wrong Space and stay invisible; recreate it now that
            // the target is present in this Space.
            if let existing = borders[info.id],
               Date().timeIntervalSince(existing.createdAt) > 1.0,
               !onscreenIDs.contains(CGWindowID(UInt32(existing.window.windowNumber))) {
                // Only recreate once the border has been missing from the
                // current Space for a while -- during Space/app switches
                // borders legitimately leave and re-enter the onscreen
                // list, and recreating on the first missing glimpse
                // flashed every border off around the switch.
                let firstMissing = wrongSpaceSince[info.id] ?? Date()
                wrongSpaceSince[info.id] = firstMissing
                if Date().timeIntervalSince(firstMissing) > 0.6 {
                    logLine("Recreating border for window \(info.id) (not onscreen in current Space)")
                    existing.window.close()
                    borders.removeValue(forKey: info.id)
                    wrongSpaceSince.removeValue(forKey: info.id)
                }
            } else {
                wrongSpaceSince.removeValue(forKey: info.id)
            }

            let isNew = borders[info.id] == nil
            let border = borders[info.id] ?? BorderWindow()
            borders[info.id] = border
            if isNew {
                logLine("Created border for window \(info.id) owner=\(info.owner) focused=\(info.id == focusedID)")
            }

            let glowPad = style.kind == .glow ? BorderWindow.glowPadding : 0
            let targetFrame = quartzToAppKit(info.frame)
            let outset = effective.width + glowPad
            let desired = positionBorder(border, targetFrame: targetFrame, outset: outset, effective: effective, isFocused: info.id == focusedID)
            border.configure(
                style: style,
                width: effective.width,
                radii: radii(for: info.id),
                frame: desired
            )
            if !border.window.isVisible {
                border.window.orderFrontRegardless()
                restoreDesiredOrigin(border: border, desired: desired, targetFrame: targetFrame)
            }
        }
    }
}

// MARK: - Entry point

// The daemon runs inside the tray executable (invoked with
// --swiftborders-daemon by the tray) so that Accessibility and Screen
// Recording trust -- which macOS grants per code identity -- apply to
// the daemon process through the app bundle's identity.
enum SwiftBordersMain {
    static func run(arguments: [String]) -> Never {
        if arguments.contains("--version") || arguments.contains("-v") {
            print(versionString)
            exit(0)
        }
        if arguments.contains("--help") || arguments.contains("-h") {
            print("Usage: borders_bin [key=value ...]\nSee the man page for options.")
            exit(0)
        }

        signal(SIGPIPE, SIG_IGN)

        if !arguments.isEmpty && forwardArgumentsIfDaemonRunning(arguments) {
            exit(0)
        }
        if arguments.contains("__quit") {
            exit(0)
        }

// No daemon yet: become it. With no arguments try the bordersrc script
// once, matching the documented behaviour.
if arguments.isEmpty {
    let rcPath = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".config/borders/bordersrc")
    if FileManager.default.fileExists(atPath: rcPath) {
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/bin/sh")
        script.arguments = [rcPath]
        var environment = ProcessInfo.processInfo.environment
        let ownDirectory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
        environment["PATH"] = ownDirectory + ":" + (environment["PATH"] ?? "")
        script.environment = environment
        try? script.run()
        script.waitUntilExit()
        if forwardArgumentsIfDaemonRunning(arguments) { exit(0) }
    }
}

let listenFD = listenSocket(path: socketPath)
if listenFD < 0 {
    // Lost a startup race: another daemon won, forward and exit.
    if forwardArgumentsIfDaemonRunning(arguments) { exit(0) }
    logLine("Failed to create listening socket; exiting")
    exit(1)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let daemon = BorderDaemon()
applyArguments(arguments, to: &daemon.settings)
daemon.start(listenFD: listenFD)
logLine("Daemon started: \(arguments.joined(separator: " "))")
withExtendedLifetime(daemon) {
    app.run()
}
        exit(0)
    }
}
