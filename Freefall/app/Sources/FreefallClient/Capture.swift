import AppKit
import Carbon.HIToolbox
import CoreImage
import CoreMedia
import Foundation
import FreefallCore
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One encoded screen frame, ready for the wire.
public struct CapturedFrame: Sendable {
    public var jpeg: Data
    public var seq: UInt32
    public var ts: Double
    public var width: Int
    public var height: Int
    /// The screen area this frame shows: the whole display, or (when cropped
    /// to the target app) the app's windows, as a display-like geometry so
    /// `Mapping` works unchanged.
    public var display: DisplayGeometry
    public var changedRect: [Int]?
    public var cropped = false
    /// Target-app capture: how many of the app's windows the frame shows.
    public var windows: Int?
    /// When ScreenCaptureKit captured the pixels (session clock, at most `ts`);
    /// nil when unknown, e.g. the gray placeholder frame.
    public var captured: Double?
    /// Local only, never sent: which cells of `changedRect` changed.
    public var changeMask: ChangeMask? = nil

    public var mapping: Mapping { Mapping(shotW: width, shotH: height, display: display) }
    public var meta: FrameMeta {
        FrameMeta(seq: seq, width: width, height: height, display: display.id, scale: display.scale, changedRect: changedRect,
                  region: cropped ? [display.x, display.y, display.widthPt, display.heightPt] : nil, windows: windows,
                  captured: captured.map { min($0, ts) })
    }
}

public struct CaptureOptions: Sendable {
    /// Opt in to low idle encode rate with a short full-rate burst on interaction.
    public var adaptive = false
    /// Use an inclusion filter when exclusions are requested. New processes
    /// cannot appear in captures until their identity has been checked.
    public var excludedBundles: Set<String> = []
    public var maxFPS: Double = 4
    public var maxEdge: Int = 1280
    public var jpegQuality: Double = 0.7
    /// Send at least one frame this often even when nothing changed (s).
    public var heartbeat: Double = 1.0
    /// Let the model see Freefall's own windows (overlay, popover).
    public var includeOwnWindows = false
    /// `screen`: the whole display, every window. `app` (Private mode): only
    /// `targetApp`'s windows, masked; nothing at all without a target app.
    public var mode: CaptureMode = .defaultMode
    /// The app input is aimed at (name, bundle id or pid). In `app` mode
    /// only its windows are captured, at their screen positions.
    public var targetApp: String?
    /// Private mode with a target app: mask, crop and bind to its process.
    public var guardsFrames: Bool { mode.guardsFrames(targetApp: targetApp) }
    /// How long a just-launched target app gets to appear on screen.
    public var targetWait: Double = 5
    /// With a target app, crop frames to the bounding box of its windows
    /// instead of sending the whole display with everything else black.
    /// Fewer pixels to encode and upload, fewer image tokens, and larger
    /// targets for the model to point at. The window mask still applies.
    public var cropToTarget = true
    public var displayID: CGDirectDisplayID = CGMainDisplayID()
    public init() {}
}

/// Continuous ScreenCaptureKit capture of one display, change-gated by
/// SCFrameStatus plus a cheap luma diff, downscaled, JPEG, session-clock
/// timestamped, with strictly increasing sequence numbers.
public final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    public let options: CaptureOptions
    let clock: SessionClock
    let onFrame: (CapturedFrame) -> Void
    public var onError: ((String) -> Void)?
    /// Diagnostics (target window changes, region switches), logged only,
    /// never sent to the brain.
    public var onLog: ((String) -> Void)?
    let queue = DispatchQueue(label: "freefall.capture")
    var gate = FrameGate()
    var seq: UInt32 = 0
    var lastSent: Double = -1
    let ci = CIContext(options: [.cacheIntermediates: false])
    var display: DisplayGeometry
    public private(set) var framesSeen = 0
    public private(set) var framesSent = 0

    public init(options: CaptureOptions, clock: SessionClock, onFrame: @escaping (CapturedFrame) -> Void) {
        self.options = options
        self.clock = clock
        self.onFrame = onFrame
        self.display = Displays.geometry(for: options.displayID)
        self.fullDisplay = display
    }

    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// The running process for `targetApp`: a pid, or the same lookup the
    /// executor uses (bundle id, then name), so capture and input agree on
    /// one process even when a second instance of the app is running.
    static func targetProcess(_ target: String) -> NSRunningApplication? {
        if let pid = Int32(target) { return NSRunningApplication(processIdentifier: pid) }
        return Apps.find(target)
    }

    /// The target's SCRunningApplication, matched by pid, when that process
    /// has a normal window on screen (all of its windows are searched).
    static func capturableApp(pid: pid_t, in content: SCShareableContent) -> SCRunningApplication? {
        let wins = content.windows.compactMap { w in
            w.owningApplication.map { CaptureSource.Window(pid: $0.processID, onScreen: w.isOnScreen, layer: w.windowLayer) }
        }
        guard CaptureSource.capturable(pid: pid, windows: wins) else { return nil }
        return content.applications.first { $0.processID == pid }
    }

    public func start() async throws {
        if stopped { throw Self.stoppedError }
        wireMaskLog()
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // A just-launched app can take a moment to appear in the shareable
        // content. Wait for it; never fall back to the whole display, or the
        // model would see everything else on screen.
        var targetApp: SCRunningApplication?
        var running: NSRunningApplication?
        if options.mode == .app, let target = options.targetApp {
            let deadline = Date().addingTimeInterval(options.targetWait)
            while true {
                if stopped { throw Self.stoppedError }
                running = Self.targetProcess(target)
                if let pid = running?.processIdentifier { targetApp = Self.capturableApp(pid: pid, in: content) }
                if targetApp != nil || !(Date() < deadline) { break }  // `<` only: see #1167
                try await Task.sleep(nanoseconds: 250_000_000)
                if stopped { throw Self.stoppedError }
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            }
        }
        if stopped { throw Self.stoppedError }  // stop() during the startup wait
        let plan = CaptureSource.choose(mode: options.mode, targetApp: options.targetApp, appCapturable: targetApp != nil)
        if plan == .refuse {
            let why = options.targetApp.map { "target app '\($0)' has no capturable window; not capturing anything else" }
                ?? "Private mode needs an app to share; not capturing anything"
            throw NSError(domain: "Freefall", code: 2, userInfo: [NSLocalizedDescriptionKey: why])
        }
        // With a target app, capture the display that holds its first
        // on-screen window (it may live on a secondary display).
        var displayID = options.displayID
        if let app = targetApp, let w = content.windows.first(where: {
            $0.owningApplication?.processID == app.processID && $0.isOnScreen && $0.windowLayer == 0
        }), let d = content.displays.first(where: { $0.frame.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) }) {
            displayID = d.displayID
        }
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID })
                ?? (plan == .targetApp ? content.displays.first : nil) else {
            throw NSError(domain: "Freefall", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display to capture"])
        }
        fullDisplay = Displays.geometry(for: scDisplay.displayID)
        display = fullDisplay
        let me = ProcessInfo.processInfo.processIdentifier
        let filter: SCContentFilter
        switch plan {
        case .targetApp:
            // Bind to this process instance (pid + start time) for the whole
            // capture; a later owner of the same pid is never captured.
            guard let app = targetApp, !options.excludedBundles.contains(app.bundleIdentifier), let id = ProcessIdentity.of(app.processID) else { throw Self.stoppedError }
            filter = Self.appFilter(scDisplay, app: app)
            bound = id
            // Crop only here, to the process matched and bound above.
            if options.cropToTarget {
                targetPID = id.pid
                if let r = Self.appRegion(pid: id.pid, in: fullDisplay) { display = r }
                onLog?("capture region \(Self.describe(display)); windows: \(Self.regionWindows(pid: id.pid))")
            }
        case .display:
            // Whole display: only in screen mode, never in Private mode.
            guard options.mode == .screen else { throw Self.stoppedError }
            filter = Self.displayFilter(scDisplay, content: content, includeOwn: options.includeOwnWindows, me: me, excluded: options.excludedBundles)
            followDrawLayer(scDisplay)
        case .refuse:
            throw Self.stoppedError  // handled above; never capture on refuse
        }
        let s = SCStream(filter: filter, configuration: configuration(for: display), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if stopped { throw Self.stoppedError }
        try await s.startCapture()
        guard await acceptStartedStream(s) else { return }
        lastRegionCheck = clock.now()
        queue.async { [self] in
            guard !stopped else { return }
            snapshotFilter = filter
            lastCallback = clock.now()
            startWatchdog()
        }
    }

    static let stoppedError = NSError(domain: "Freefall", code: 3, userInfo: [NSLocalizedDescriptionKey: "capture stopped"])

    /// A framework failure is terminal even during start. Only an explicit
    /// stop needs to ask the framework to stop a late successful start.
    private let stopLock = NSLock()
    private enum Lifetime { case live(SCStream?), stopped, failed }
    private var lifetime = Lifetime.live(nil)
    var stream: SCStream? {
        stopLock.withLock {
            if case .live(let value) = lifetime { return value }
            return nil
        }
    }
    var stopped: Bool {
        stopLock.withLock {
            if case .live = lifetime { return false }
            return true
        }
    }

    func acceptStartedStream(_ s: SCStream) async -> Bool {
        let prior = stopLock.withLock {
            let prior = lifetime
            if case .live(nil) = prior { lifetime = .live(s) }
            return prior
        }
        switch prior {
        case .live(nil): return true
        case .failed: return false
        default: try? await s.stopCapture(); return false
        }
    }

    static let streamFailure = "Screen sharing stopped. Reconnect to continue."

    func retire(failed: Bool) {
        stopLock.lock()
        guard case .live(let s) = lifetime else { stopLock.unlock(); return }
        lifetime = failed ? .failed : .stopped
        let launch = launchObserver
        launchObserver = nil
        let observer = drawObserver
        drawObserver = nil
        stopLock.unlock()
        gapReason = "lost_screen:retire"
        onGap?()
        if let launch { NSWorkspace.shared.notificationCenter.removeObserver(launch) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        queue.async { [self] in
            watchdog?.cancel()
            watchdog = nil
            snapshotFilter = nil
            nextDrawFilter = nil
        }
        if failed { onError?(Self.streamFailure) }
        else if let s { Task { try? await s.stopCapture() } }
    }

    var fullDisplay: DisplayGeometry
    var targetPID: pid_t?
    var lastRegionCheck: Double = 0

    /// `full`: the display the stream captures (default: the current one).
    func configuration(for area: DisplayGeometry, full: DisplayGeometry? = nil) -> SCStreamConfiguration {
        let full = full ?? fullDisplay
        let cfg = SCStreamConfiguration()
        let (w, h) = Mapping.frameSize(widthPt: area.widthPt, heightPt: area.heightPt, scale: area.scale, maxEdge: options.maxEdge)
        cfg.width = w
        cfg.height = h
        if area != full {
            cfg.sourceRect = CGRect(x: area.x - full.x, y: area.y - full.y, width: area.widthPt, height: area.heightPt)
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, options.maxFPS.rounded())))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        cfg.queueDepth = 3
        return cfg
    }

    /// The crop for `pid`: the bounding box of exactly the windows the mask
    /// keeps (on-screen, layer 0; `windowBounds`), padded and clipped to the
    /// display. Nil when the app shows no such window there.
    ///
    /// It used to take every window of the process in any state and most
    /// layers, so a popup opened by typing, the capture indicator or a window
    /// on another Space could stretch the crop (872x776, 1280x439 seen live)
    /// while the mask still blacked those windows out.
    public static func appRegion(pid: pid_t, in display: DisplayGeometry, pad: Double = 8) -> DisplayGeometry? {
        CaptureSource.cropRegion(windows: windowBounds(pid: pid), display: display, pad: pad)
    }

    /// Private mode's filter: only the bound app's windows on `d`.
    static func appFilter(_ d: SCDisplay, app: SCRunningApplication) -> SCContentFilter {
        SCContentFilter(display: d, including: [app], exceptingWindows: [])
    }

    /// The display the shared app moved to, or nil. A move only when every
    /// normal window has left the original display and all of them fit on
    /// one other display: a hidden, straddling or split app is not a move.
    /// (From public #852 by jiangjiangshishi123.)
    static func movedDisplay(from original: UInt32, displays: [DisplayGeometry],
                             windows: [(x: Double, y: Double, w: Double, h: Double)]) -> UInt32? {
        let rects = windows.filter { $0.w >= 8 && $0.h >= 8 }.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        guard !rects.isEmpty else { return nil }
        var destination: UInt32?
        for display in displays {
            let area = CGRect(x: display.x, y: display.y, width: display.widthPt, height: display.heightPt)
            if display.id == original && rects.contains(where: { area.intersects($0) }) { return nil }
            if rects.allSatisfy({ area.contains($0) }) {
                guard destination == nil else { return nil }
                destination = display.id
            }
        }
        return destination
    }

    // MARK: Display moves (public #844)

    /// A finished move: the new display, the area frames show, and the filter now on the stream.
    struct DisplayMove {
        var full: DisplayGeometry
        var area: DisplayGeometry
        var filter: SCContentFilter?
    }

    /// The bound app's on-screen normal windows (Quartz points). Replaceable in tests.
    var appWindows: (pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] = { ScreenCapturer.windowBounds(pid: $0) }
    /// Every connected display. Replaceable in tests.
    var displays: () -> [DisplayGeometry] = { Displays.all() }
    var activeGeometry: (UInt32) -> DisplayGeometry? = Displays.activeGeometry(for:)
    /// The display a move is waiting for; every frame is dropped meanwhile.
    var movingTo: UInt32?
    var moveFailReported: UInt32?
    /// Bumped whenever the filter changes: a snapshot asked for before is dropped.
    var filterGeneration = 0

    /// Point the running stream at display `dest` with the same Private-mode
    /// filter (only the bound process instance) and crop rule, then answer
    /// with the new geometry, or nil when it could not. Replaceable in tests.
    lazy var retarget: (UInt32, ProcessIdentity, @escaping (DisplayMove?) -> Void) -> Void = { [weak self] dest, id, done in
        guard let self, let s = self.stream else { return done(nil) }
        let crop = self.options.cropToTarget
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
                  let d = content.displays.first(where: { $0.displayID == dest }),
                  ProcessIdentity.stillBound(id, current: ProcessIdentity.of(id.pid)),
                  let app = ScreenCapturer.capturableApp(pid: id.pid, in: content) else { return done(nil) }
            let full = Displays.geometry(for: dest)
            let area = crop ? (ScreenCapturer.appRegion(pid: id.pid, in: full) ?? full) : full
            let filter = ScreenCapturer.appFilter(d, app: app)
            do {
                try await s.updateContentFilter(filter)
                try await s.updateConfiguration(self.configuration(for: area, full: full))
            } catch {
                return done(nil)
            }
            done(DisplayMove(full: full, area: area, filter: filter))
        }
    }

    /// The shared app's windows all moved to another display: the stream's
    /// filter stays on the display capture started on, so frames there show
    /// no window and the view stalls. Move the filter to the new display.
    /// From the moment the move is seen until the new filter and
    /// configuration are live, every frame is dropped, so nothing of the old
    /// display (or mapped with its geometry) goes out after the move. A failed
    /// move keeps dropping and is tried again a second later.
    /// Returns true while a move is in progress. Runs on the capture queue.
    func followDisplay(_ id: ProcessIdentity) -> Bool {
        guard let dest = Self.movedDisplay(from: fullDisplay.id, displays: displays(), windows: appWindows(id.pid)) else {
            movingTo = nil  // back on (or partly on) the capture display, or hidden: no move
            return false
        }
        if movingTo != dest { onLog?("capture display \(fullDisplay.id) -> \(dest): the shared app moved") }
        movingTo = dest
        regionPending = true
        filterGeneration &+= 1
        retarget(dest, id) { [weak self] move in
            guard let self else { return }
            let applied = mach_absolute_time()
            self.queue.async {
                self.regionPending = false
                guard let move, !self.stopped, self.movingTo == dest else {
                    if move == nil, self.moveFailReported != dest {
                        self.moveFailReported = dest
                        self.onError?("capture could not follow the shared app to another display; retrying, reconnect if it stays blank")
                    }
                    return
                }
                self.fullDisplay = move.full
                self.display = move.area
                if let filter = move.filter { self.snapshotFilter = filter }
                self.filterGeneration &+= 1
                self.regionSince = applied
                self.gate.reset()
                self.movingTo = nil
                self.moveFailReported = nil
                self.onLog?("capture region \(Self.describe(move.area)) on display \(move.full.id)")
            }
        }
        return true
    }

    /// Follow the target app's windows (moved to another display, moved,
    /// resized, a dialog opened). Runs on the capture queue at most once a second.
    func refreshRegionIfDue() {
        guard let id = bound, !regionPending, clock.now() - lastRegionCheck >= 1 else { return }
        lastRegionCheck = clock.now()
        if followDisplay(id) { return }
        guard let pid = targetPID, let s = stream else { return }
        if let onLog {
            // Diagnostics: every change in the process's windows (any layer,
            // on screen or not), even when the crop does not move.
            let wins = Self.regionWindows(pid: pid)
            if wins != lastWindowsLogged {
                lastWindowsLogged = wins
                onLog("capture windows: \(wins)")
            }
        }
        // No window to crop to (closed, minimised, screen locked): keep the
        // current crop instead of widening to the whole display. The mask
        // drops frames that show no window anyway.
        guard let next = Self.appRegion(pid: pid, in: fullDisplay), next != display else { return }
        onLog?("capture region \(Self.describe(display)) -> \(Self.describe(next))")
        // Until the new configuration is live, frames are dropped; afterwards
        // only frames captured after the switch (and of the new size) are
        // used, so no frame is masked or mapped with the other geometry.
        regionPending = true
        s.updateConfiguration(configuration(for: next)) { [weak self] error in
            guard let self else { return }
            let applied = mach_absolute_time()
            self.queue.async {
                if error == nil {
                    self.display = next
                    self.regionSince = applied
                    self.gate.reset()
                }
                self.regionPending = false
            }
        }
    }

    static func describe(_ g: DisplayGeometry) -> String {
        "\(Int(g.x)),\(Int(g.y)) \(Int(g.widthPt))x\(Int(g.heightPt))pt"
    }

    var lastWindowsLogged = ""

    /// Diagnostics: every window of `pid` (any layer, on screen or not), with
    /// the fields that decide whether the mask and crop (windowBounds) count it.
    static func regionWindows(pid: pid_t) -> String {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return "?" }
        return list.compactMap { w -> String? in
            guard (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 8, r.height >= 8 else { return nil }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            let on = w[kCGWindowIsOnscreen as String] as? Bool ?? false
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            return "[layer \(layer) onscreen \(on) alpha \(alpha) \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))]"
        }.joined(separator: " ")
    }

    /// Capture-queue state for region switches (see refreshRegionIfDue).
    private var lastDeliveredCapture: Double?
    // An unchanged callback can be newer than the last encoded frame.
    private var newestScreenSample = -1.0
    private var screenGap = -Double.infinity
    // Invalidate command evidence synchronously, independent of hold notification debounce.
    public var onGap: (() -> Void)?
    /// Why `onGap` was last called, for diagnostics (codes only).
    var gapReason = "lost_screen"
    /// Frames are held for a moment (the password check could not tell):
    /// no new picture until it passes, but what was sent is still the
    /// screen's. Unlike `onGap`, earlier frames stay usable once a newer
    /// sample shows their target unchanged. Without it, `onGap`.
    var onPause: ((SecureFieldMask.Hold) -> Void)?
    var regionPending = false { didSet { if regionPending { gapReason = "lost_screen:region"; onGap?() } } }
    var regionSince: UInt64 = 0
    private var resizing = false
    private var retryResizeAt = 0.0

    /// The display can move without any change in the pixel dimensions or stream status.
    /// Drop the transition frame. Only fresh pixels can be masked using the new origin.
    private func screenLayoutCurrent() -> Bool {
        let live = activeGeometry(fullDisplay.id)
        guard live != fullDisplay else { return true }
        let now = clock.now()
        loseScreen(at: now, interruption: true, reason: "display_layout")
        filterGeneration &+= 1
        guard let live, live.id == fullDisplay.id else { return false }
        let size = configuration(for: live, full: live)
        let prior = configuration(for: fullDisplay)
        if size.width == prior.width && size.height == prior.height {
            display = live
            fullDisplay = live
            gate.reset()
        } else if let stream, now >= retryResizeAt {
            resizing = true
            stream.updateConfiguration(size) { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    self.resizing = false
                    guard !self.stopped else { return }
                    self.loseScreen(at: self.clock.now(), interruption: true, reason: "display_resize")
                    if error != nil {
                        self.retryResizeAt = self.clock.now() + 1
                        return
                    }
                    self.display = live
                    self.fullDisplay = live
                    self.gate.reset()
                }
            }
        }
        return false
    }

    /// The geometry `pb` was captured with, or nil when the frame may belong
    /// to a configuration other than the current one.
    func geometry(of pb: CVPixelBuffer, displayTime: UInt64?) -> DisplayGeometry? {
        if regionPending || resizing || movingTo != nil { return nil }
        if let t = displayTime, t < regionSince { return nil }
        if options.mode == .screen, !screenLayoutCurrent() { return nil }
        let (w, h) = Mapping.frameSize(widthPt: display.widthPt, heightPt: display.heightPt, scale: display.scale, maxEdge: options.maxEdge)
        guard CVPixelBufferGetWidth(pb) == w, CVPixelBufferGetHeight(pb) == h else { return nil }
        return display
    }

    /// The whole display, with Freefall's own windows left out except the
    /// drawing layer while the model may see its drawings (OwnWindowFilter).
    /// How far a frame's display time may lead the callback (two refreshes at 30 Hz).
    static let displayLead = 0.066
    /// A display time up to `displayLead` ahead of `now` counts as now; one
    /// further ahead stays in the future (and is refused as invalid).
    static func clampLead(_ t: Double, now: Double) -> Double {
        t > now && t - now <= displayLead ? now : t
    }

    static func displayFilter(_ d: SCDisplay, content: SCShareableContent, includeOwn: Bool, me: pid_t, excluded: Set<String> = []) -> SCContentFilter {
        if !excluded.isEmpty {
            let allowed = content.applications.filter {
                $0.processID != me && !$0.bundleIdentifier.isEmpty && !excluded.contains($0.bundleIdentifier)
            }
            return SCContentFilter(display: d, including: allowed, exceptingWindows: [])
        }
        let layer = OwnWindows.drawLayer()
        let choice = OwnWindowFilter.choose(includeOwn: includeOwn, drawVisible: layer.visible, drawWindows: layer.ids)
        switch choice {
        case .excludeApp(let except):
            let own = content.applications.filter { $0.processID == me }
            let keep = content.windows.filter { except.contains($0.windowID) }
            return SCContentFilter(display: d, excludingApplications: own, exceptingWindows: keep)
        case .excludeWindows(let ids):
            return SCContentFilter(display: d, excludingWindows: content.windows.filter { ids.contains($0.windowID) })
        }
    }

    var drawObserver: NSObjectProtocol?
    var launchObserver: NSObjectProtocol?

    /// The drawing panels were rebuilt or the user hid or showed them to the
    /// model: rebuild the filter of a running full-display capture.
    func followDrawLayer(_ d: SCDisplay) {
        stopLock.lock(); defer { stopLock.unlock() }
        guard case .live = lifetime, drawObserver == nil else { return }
        let includeOwn = options.includeOwnWindows
        let excluded = options.excludedBundles
        let refresh: @Sendable (Notification) -> Void = { [weak self] _ in
            guard let self, let s = self.stream else { return }
            self.changeDrawFilter {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let me = ProcessInfo.processInfo.processIdentifier
                let filter = Self.displayFilter(d, content: content, includeOwn: includeOwn, me: me, excluded: excluded)
                try await s.updateContentFilter(filter)
                return filter
            }
        }
        if !excluded.isEmpty {
            launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: refresh)
        }
        drawObserver = NotificationCenter.default.addObserver(forName: DrawOverlayController.windowsChanged,
                                                               object: nil, queue: .main, using: refresh)
    }

    // Serialize filter applications. Keep only the newest pending request and
    // admit neither stream nor watchdog pixels until it succeeds.
    private var nextDrawFilter: (() async throws -> SCContentFilter)?
    private var applyingDrawFilter = false
    private var filterFailed = false
    var filterRetry = 1.0

    func changeDrawFilter(_ request: @escaping () async throws -> SCContentFilter) {
        queue.async { [self] in
            guard !stopped else { return }
            filterGeneration &+= 1
            regionPending = true
            nextDrawFilter = request
            applyDrawFilter()
        }
    }

    private func applyDrawFilter() {
        guard !applyingDrawFilter, let request = nextDrawFilter else { return }
        applyingDrawFilter = true
        nextDrawFilter = nil
        Task {
            let filter = try? await request()
            let applied = mach_absolute_time()
            queue.async { [self] in
                applyingDrawFilter = false
                guard !stopped else { nextDrawFilter = nil; return }
                if nextDrawFilter != nil { return applyDrawFilter() }
                guard let filter else {
                    // Say so once, and try again: nothing else would before the
                    // next app launch, and no frame goes out meanwhile.
                    if !filterFailed { onError?("Drawing filter unavailable. Screen sharing paused until a new filter is applied.") }
                    filterFailed = true
                    queue.asyncAfter(deadline: .now() + filterRetry) { [self] in
                        guard !stopped, !applyingDrawFilter, nextDrawFilter == nil, regionPending else { return }
                        nextDrawFilter = request
                        applyDrawFilter()
                    }
                    return
                }
                filterFailed = false
                snapshotFilter = filter
                gate.reset()
                regionSince = applied
                regionPending = false
            }
        }
    }

    public func stop() {
        retire(failed: false)
    }

    /// The target process instance this capture is bound to (nil without a target app).
    var bound: ProcessIdentity?

    /// Password fields to black out of every frame (SecureFieldMask): the
    /// shared app's in Private mode, the whole screen's otherwise. A held
    /// verdict sends nothing. Replaceable in tests.
    var secureFields: (SecureFieldMask.Scope) -> SecureFieldMask.Verdict = { SecureFieldMask.shared.verdict($0) }
    /// The last reason frames were held, so the log says it once per change.
    var lastHold: SecureFieldMask.Hold?
    /// When the current hold began (session clock), and whether it was
    /// reported: after `holdReportAfter` s of holding, `onHold` tells the
    /// session (reason, since), and again with nil once frames flow.
    var holdSince: Double?
    var holdReported: SecureFieldMask.Hold?
    var holdReportAfter = 2.0
    public var onHold: ((SecureFieldMask.Hold?, Double) -> Void)?
    /// The mask's own log lines go to this capturer's log.
    func wireMaskLog() {
        SecureFieldMask.shared.onLog = { [weak self] in self?.onLog?($0) }
    }
    public static let needsAccessibility = "Freefall needs Accessibility access to hide password fields, so no screen is sent until it is allowed in System Settings > Privacy & Security > Accessibility."

    /// The fields to mask, or nil when this frame is held.
    func maskFields(_ scope: SecureFieldMask.Scope) -> [CGRect]? {
        switch secureFields(scope) {
        case .mask(let fields):
            if lastHold != nil { onLog?("frames resumed: password fields can be hidden again") }
            lastHold = nil
            if holdReported != nil { onHold?(nil, holdSince ?? 0) }
            holdSince = nil
            holdReported = nil
            return fields
        case .hold(let why):
            // Changes were measured against pixels the recipient never got:
            // measure the next ones against the last published picture again.
            unpublished()
            let now = clock.now()
            if holdSince == nil {
                if let onPause { onPause(why) } else { gapReason = "lost_screen:hold:\(why)"; onGap?() }
            }
            let since = holdSince ?? now
            holdSince = since
            if now - since >= holdReportAfter, holdReported != why {
                holdReported = why
                onHold?(why, since)
            }
            if lastHold != why {
                lastHold = why
                onLog?(why.rawValue)
                if why == .noAccess { onError?(Self.needsAccessibility) }
            }
            return nil
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        retire(failed: true)
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopped, sb.isValid else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        sample(info, image: sb.imageBuffer)
    }

    /// Frames dropped because their display time led the callback by more
    /// than `displayLead`, and the largest lead of any frame (seconds).
    public var leadSeen: (max: Double, drops: Int) { leadLock.withLock { (leadMax, leadDrops) } }
    private let leadLock = NSLock()
    private var leadMax = 0.0, leadDrops = 0

    /// One stream callback: its frame info and picture (split from the
    /// sample buffer so tests can feed the metadata checks).
    func sample(_ info: [SCStreamFrameInfo: Any]?, image: CVPixelBuffer?) {
        let screen = options.mode == .screen
        let tick = info?[.displayTime] as? NSNumber
        let displayTime = screen ? (tick as? UInt64) : tick?.uint64Value
        let now = clock.now()
        // The display time is when the frame is scheduled for the screen, which
        // can run a few milliseconds ahead of this callback. Within two
        // refreshes that is the current picture, not a frame from the future.
        let scheduled = displayTime.flatMap { clock.at(hostTicks: $0) }
        let captured = scheduled.map { Self.clampLead($0, now: now) }
        let status = (info?[.status] as? Int).flatMap { SCFrameStatus(rawValue: $0) }
        if let lead = scheduled.map({ $0 - now }), lead > 0 { leadLock.withLock { leadMax = max(leadMax, lead) } }
        if screen {
            let prior = max(newestScreenSample, lastDeliveredCapture ?? -1)
            if let t = captured, t < prior { return }
            // Known non-image statuses invalidate even without a pixel buffer.
            if let status, [SCFrameStatus.blank, .suspended, .stopped, .started].contains(status) {
                lastCallback = now
                loseScreen(at: now, interruption: true, reason: "status:\(status.rawValue)")
                return
            }
            // A complete picture scheduled further ahead than the clamp is not
            // evidence of a lost screen either: drop it like a late one,
            // without invalidating, and say so once per session.
            if let tick, CFGetTypeID(tick) != CFBooleanGetTypeID(), let t = captured, t - now > Self.displayLead,
               status == .complete || info?[.status] == nil, image != nil {
                let first = leadLock.withLock { leadDrops += 1; return leadDrops == 1 }
                if first { onLog?(String(format: "capture: dropped a frame %.0f ms ahead of its callback", (t - now) * 1000)) }
                return
            }
            if let t = captured, t == prior || t <= screenGap { return }
            // A missing status has historically meant complete. Explicit
            // unknown status codes and bridged booleans are not evidence.
            if let raw = info?[.status] as? NSNumber, CFGetTypeID(raw) == CFBooleanGetTypeID() {
                loseScreen(at: now, reason: "status:bool")
                return
            }
            // A complete picture delivered late (the GPU was busy) is old, not
            // a lost screen: drop it without invalidating. Under load this
            // recurred on each late callback and kept moving the session's
            // gap past every new sample. Commands wait for a newer sample
            // instead, and the next frame's change rect, diffed against the
            // last frame that went out, still shows whatever changed meanwhile.
            if let tick, CFGetTypeID(tick) != CFBooleanGetTypeID(), let t = captured, t >= 0, t <= now,
               now - t > 2.5, status == .complete || info?[.status] == nil, image != nil { return }
            guard let tick, CFGetTypeID(tick) != CFBooleanGetTypeID(),
                  let t = captured, t >= 0, t <= now, now - t <= (status == .idle ? options.heartbeat : 2.5),
                  status == .complete || status == .idle || info?[.status] == nil, let pb = image else {
                if status != .idle { loseScreen(at: now, reason: "metadata:" + Self.metadataProblem(tick: tick, captured: captured, now: now, status: status, raw: info?[.status], image: image != nil)) }
                return
            }
            process(pb, status: status, displayTime: displayTime, captured: t, screenCallback: now)
            return
        }
        guard let pb = image else { return }
        if let captured, let prior = lastDeliveredCapture, captured < prior { return }
        // A repeated idle timestamp must not starve the quiet-stream watchdog.
        if status == .idle {
            guard let captured, captured > (lastDeliveredCapture ?? -1),
                  captured <= now, now - captured <= options.heartbeat else { return }
        } else if let status, status != .complete {
            gapReason = "lost_screen:status:\(status.rawValue)"
            onGap?()
            gate.reset()
        }
        lastCallback = now
        process(pb, status: status, displayTime: displayTime, captured: captured)
    }

    // MARK: Quiet streams (public #1307)

    /// When the stream last called back (session clock).
    var lastCallback: Double = -1
    /// Which metadata check failed, for diagnostics (codes only).
    static func metadataProblem(tick: NSNumber?, captured: Double?, now: Double, status: SCFrameStatus?,
                                raw: Any?, image: Bool) -> String {
        guard let tick, CFGetTypeID(tick) != CFBooleanGetTypeID() else { return "no_time" }
        guard let t = captured, t >= 0 else { return "bad_time" }
        if t > now { return "future" }
        if now - t > 2.5 { return "late" }
        if let status, status != .complete && status != .idle { return "status_\(status.rawValue)" }
        if status == nil && raw != nil { return "status_unknown" }
        return image ? "other" : "no_image"
    }

    private func loseScreen(at now: Double, interruption: Bool = false, reason: String = "lost_screen") {
        // Coalesce the notification, but do not reopen on pixels from
        // between two blank or suspended signals. Invalid metadata alone
        // must not keep postponing a fresh watchdog response.
        let first = screenGap < (lastDeliveredCapture ?? -1)
        if first || interruption { screenGap = now }
        guard first else { return }
        gate.reset()
        gapReason = "lost_screen:" + reason
        onGap?()
    }
    var snapshotPending = false
    var watchdog: DispatchSourceTimer?
    /// The stream's current content filter, for `snapshot`.
    var snapshotFilter: SCContentFilter?
    /// One fresh picture with the stream's own filter and `cfg`, or nil.
    /// Replaceable in tests.
    lazy var snapshot: (SCStreamConfiguration, @escaping (CVPixelBuffer?) -> Void) -> Void = { [weak self] cfg, done in
        guard let filter = self?.snapshotFilter else { return done(nil) }
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: cfg) { sb, _ in done(sb?.imageBuffer) }
    }

    /// ScreenCaptureKit can stop calling back on a quiet display (a still
    /// window on a 1x external display sent no idle frames for 8.9 s), and
    /// the heartbeat only runs inside a callback. When neither a callback nor
    /// a frame came for a whole heartbeat, ask once for a fresh screenshot
    /// with the same filter and configuration and handle it like a stream
    /// frame: same geometry check, Private-mode binding and password mask.
    /// New pixels, never an old frame with a new time. Runs on the capture queue.
    // Capture-queue only. Keep the SCStream configuration stable across
    // interactions so rate changes cannot race region/display updates.
    var fastUntil = -1.0
    var idle: Bool { options.adaptive && clock.now() >= fastUntil }
    var heartbeat: Double { idle ? max(1, options.heartbeat) : options.heartbeat }
    var quality: Double { idle ? min(options.jpegQuality, 0.7) : options.jpegQuality }
    var requestingFresh = false

    public func interact(refresh: Bool = false) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.fastUntil = self.clock.now() + 4
            if refresh {
                self.requestingFresh = true
                self.quietTick(force: true)
            }
        }
    }

    func quietTick(force: Bool = false) {
        guard !stopped, !snapshotPending, !regionPending, !resizing else { return }
        let asked = clock.now()
        guard force || (asked - lastCallback >= heartbeat && asked - lastSent >= heartbeat) else { return }
        snapshotPending = true
        let generation = filterGeneration
        snapshot(configuration(for: display)) { [weak self] pb in
            guard let self else { return }
            self.queue.async {
                self.snapshotPending = false
                // A stream callback since speaks for the screen itself; a
                // filter change since (display move) makes the picture stale.
                guard let pb, !self.stopped, self.lastCallback < asked, self.filterGeneration == generation else { return }
                if self.options.mode == .screen, asked <= self.screenGap || self.clock.now() - asked > 2.5 { return }
                // The pixels were taken after `asked`: that is the earliest they can date from.
                self.process(pb, status: nil, displayTime: nil, captured: asked)
            }
        }
    }

    func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + options.heartbeat, repeating: max(0.1, options.heartbeat / 2))
        t.setEventHandler { [weak self] in self?.quietTick() }
        t.resume()
        watchdog = t
    }

    /// One picture from the stream or a quiet-stream snapshot. `status` nil:
    /// a complete frame.
    func process(_ pb: CVPixelBuffer, status: SCFrameStatus?, displayTime: UInt64?, captured: Double?, screenCallback: Double? = nil) {
        guard !stopped else { return }
        if let captured, let prior = lastDeliveredCapture, captured < prior { return }
        refreshRegionIfDue()
        // This frame's own geometry: masking and mapping never use another config's.
        guard let area = geometry(of: pb, displayTime: displayTime) else {
            if let screenCallback, status != .idle, !regionPending, (displayTime ?? 0) >= regionSince {
                loseScreen(at: screenCallback, reason: "geometry")
            }
            return
        }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let pitch = CVPixelBufferGetBytesPerRow(pb), bytes = CVPixelBufferGetDataSize(pb)
        func unusable() {
            if options.mode == .screen, status != .idle { loseScreen(at: clock.now(), reason: "pixels") }
        }
        // A row must hold all BGRA pixels. The final row need not include padding.
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA, !CVPixelBufferIsPlanar(pb),
              w > 0, h > 0, w <= pitch / 4, bytes >= w * 4, h - 1 <= (bytes - w * 4) / pitch else {
            return unusable()
        }
        if options.adaptive && IsSecureEventInputEnabled() {
            gate.reset()
            onGap?()
            return
        }
        // At rest inspect at most four samples/sec. Drop before advancing
        // the change baseline; the next sample still sees the full delta.
        if idle && !requestingFresh && clock.now() - lastSent < 0.25 { return }
        var grid: [UInt8]?
        if status != .idle {
            guard status == nil || status == .complete else { return }
            guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return unusable() }
            grid = CVPixelBufferGetBaseAddress(pb).map {
                FrameGate.grid(bytes: $0, width: w, height: h, bytesPerRow: pitch)
            }
            guard CVPixelBufferUnlockBaseAddress(pb, .readOnly) == kCVReturnSuccess, grid != nil else { return unusable() }
        }
        if let screenCallback, let captured {
            newestScreenSample = captured
            lastCallback = screenCallback
        }
        var changed: [Int]?
        let published = gate.last
        if let grid {
            framesSeen += 1
            changed = gate.feed(grid, width: w, height: h)
        }
        if changed != nil || requestingFresh || clock.now() - lastSent >= heartbeat {
            // Idle before the first sample needs a full rect. Later heartbeats use an empty one.
            let rect = changed ?? (gate.last == nil ? [0, 0, w, h] : [])
            publishedBaseline = .some(published)
            pendingMask = changed != nil ? gate.lastMask : nil
            emit(pb, width: w, height: h, changed: rect, area: area, captured: captured)
            publishedBaseline = nil
            pendingMask = nil
        }
    }

    /// The change baseline before the frame being emitted (`process`).
    private var publishedBaseline: [UInt8]??
    /// The changed cells of the frame being emitted, measured against the
    /// last published picture like its rectangle.
    private var pendingMask: ChangeMask?
    /// The frame being emitted will not go out: measure the next frame's
    /// change against the last picture that did. Outside `process`, forget it.
    func unpublished() {
        if case .some(let baseline) = publishedBaseline { gate.restore(baseline) } else { gate.reset() }
    }

    func emit(_ pb: CVPixelBuffer, width: Int, height: Int, changed: [Int]?, area: DisplayGeometry, captured: Double? = nil) {
        guard !stopped else { return }
        let jpeg: Data?
        var windows: Int?
        if options.guardsFrames {
            // Private mode: only while the bound process instance is
            // alive, and only the pixels inside its own window rectangles,
            // whatever the capture filter returned. No window here: send nothing.
            guard let id = bound, boundAlive(id), let fields = maskFields(.app(id.pid)) else { return unpublished() }
            let image = Self.redacted(CIImage(cvPixelBuffer: pb), fields: fields, width: width, height: height, area: area)
            guard let out = Self.maskedJPEG(image, windows: appWindows(id.pid),
                                            width: width, height: height, area: area, quality: quality, context: ci)
            else { return unpublished() }
            windows = out.windows
            jpeg = out.jpeg
            // The process may have exited while encoding: drop the frame.
            guard boundAlive(id) else { return }
        } else {
            guard let fields = maskFields(.screen(front: Apps.frontmost?.processIdentifier)) else { return unpublished() }
            let image = Self.redacted(CIImage(cvPixelBuffer: pb), fields: fields, width: width, height: height, area: area)
            jpeg = Self.jpeg(image, quality: quality, context: ci)
        }
        guard let jpeg, !stopped else { return unpublished() }
        send(jpeg, width: width, height: height, changed: changed, area: area, windows: windows, captured: captured)
    }

    /// True while the bound process still runs under its pid. Once it exits
    /// (or the pid now belongs to another process) capture stops for good:
    /// a relaunch needs an explicit new session.
    func boundAlive(_ id: ProcessIdentity) -> Bool {
        if ProcessIdentity.stillBound(id, current: ProcessIdentity.of(id.pid)) { return true }
        stop()
        onError?("capture stopped: the target app exited")
        return false
    }

    /// On-screen normal windows of one process, Quartz global points.
    static func windowBounds(pid: pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return (Double(b["X"] ?? 0), Double(b["Y"] ?? 0), Double(b["Width"] ?? 0), Double(b["Height"] ?? 0))
        }
    }

    /// The pure part of emit() for target-app capture: black out everything
    /// outside the app's window rectangles (Quartz points) in a frame showing
    /// `area`, then encode. Nil when no window is in the frame (send nothing).
    static func maskedJPEG(_ img: CIImage, windows: [(x: Double, y: Double, w: Double, h: Double)], width: Int, height: Int,
                           area: DisplayGeometry, quality: Double, context: CIContext) -> (jpeg: Data, windows: Int)? {
        let rects = CaptureSource.maskRects(windows: windows, mapping: Mapping(shotW: width, shotH: height, display: area))
        guard !rects.isEmpty, let data = jpeg(masked(img, rects: rects, height: height), quality: quality, context: context) else {
            return nil
        }
        return (data, rects.count)
    }

    /// Black out `fields` (Quartz global points) in a frame showing `area`,
    /// rounded outward with a 2 px margin; fields off this frame are ignored.
    static func redacted(_ img: CIImage, fields: [CGRect], width: Int, height: Int, area: DisplayGeometry) -> CIImage {
        guard !fields.isEmpty, area.widthPt > 0, area.heightPt > 0 else { return img }
        let sx = Double(width) / area.widthPt, sy = Double(height) / area.heightPt
        var out = img
        for f in fields where [f.origin.x, f.origin.y, f.size.width, f.size.height].allSatisfy(\.isFinite) && f.size.width > 0 && f.size.height > 0 {
            let top = (Double(f.minY) - area.y) * sy
            let px = CGRect(x: (Double(f.minX) - area.x) * sx, y: Double(height) - top - Double(f.height) * sy,
                            width: Double(f.width) * sx, height: Double(f.height) * sy)  // CI is bottom-left
            let r = px.insetBy(dx: -2, dy: -2).integral.intersection(img.extent)
            if !r.isNull && !r.isEmpty { out = CIImage(color: .black).cropped(to: r).composited(over: out) }
        }
        return out
    }

    /// Black frame with only `rects` (frame pixels, top-left origin) copied in.
    static func masked(_ img: CIImage, rects: [[Int]], height: Int) -> CIImage {
        var out = CIImage(color: .black).cropped(to: img.extent)
        for r in rects {
            let ci = CGRect(x: r[0], y: height - r[1] - r[3], width: r[2], height: r[3])  // CI is bottom-left
            out = img.cropped(to: ci).composited(over: out)
        }
        return out
    }

    func send(_ jpeg: Data, width: Int, height: Int, changed: [Int]?, area: DisplayGeometry, windows: Int?, captured: Double? = nil) {
        guard !stopped else { return }
        guard seq < UInt32.max else {
            stop()
            onError?("Frame sequence exhausted. Reconnect to resume sharing.")
            return
        }
        seq += 1
        let ts = clock.now()
        if let captured { lastDeliveredCapture = min(captured, ts) }
        requestingFresh = false
        lastSent = ts
        framesSent += 1
        var frame = CapturedFrame(jpeg: jpeg, seq: seq, ts: ts, width: width, height: height, display: area, changedRect: changed,
                                  cropped: area != fullDisplay, windows: windows, captured: captured)
        if let mask = pendingMask, mask.width == width, mask.height == height { frame.changeMask = mask }
        onFrame(frame)
    }

    static func jpeg(_ pb: CVPixelBuffer, quality: Double, context: CIContext) -> Data? {
        jpeg(CIImage(cvPixelBuffer: pb), quality: quality, context: context)
    }

    static func jpeg(_ img: CIImage, quality: Double, context: CIContext) -> Data? {
        guard let cg = context.createCGImage(img, from: img.extent) else { return nil }
        return jpeg(cg, quality: quality)
    }

    static func jpeg(_ cg: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
