import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import FreefallCore

/// What happened when one command ran.
public struct ExecOutcome: Sendable {
    public var ok: Bool
    public var error: String?
    /// How it was done: "ax-press", "ax-focus", "ax-insert", "ax-value", "ax-confirm", "pid-events",
    /// "hid-events", "dry-run", "virtual", "noop".
    public var via: String
    /// Session-clock time when the OS event (or AX call) was issued.
    public var postedAt: Double?
    /// AX read-back and other facts for `computer.command.results.observed`.
    public var observed: [String: String]
    /// The OS events this command maps to (always filled, also in dry-run).
    public var planned: [OSEvent]
    /// Global point the companion should fly to, if any.
    public var cursor: CGPoint?
    /// For the user only (client log, pill), never sent to the brain: may
    /// name other apps, e.g. "Blocked by Slack".
    public var localNote: String?
    /// Why a command failed as stale_target and how old its frame and the
    /// newest sample were, for local diagnostics only: never sent, never shown.
    /// Codes and seconds only, no screen content.
    public var diagnostic: String?
    /// `point #N`: the element's frame now (global points), for the overlay.
    /// Local only, never sent.
    public var area: CGRect?
    /// Drive `open`: the process it brought forward (the app, or the app
    /// that handles the link or folder) when known. Local only, never sent.
    public var openedPID: pid_t?

    public init(ok: Bool, error: String? = nil, via: String, postedAt: Double? = nil, observed: [String: String] = [:],
                planned: [OSEvent] = [], cursor: CGPoint? = nil)
    {
        self.ok = ok
        self.error = error
        self.via = via
        self.postedAt = postedAt
        self.observed = observed
        self.planned = planned
        self.cursor = cursor
    }

    public var observedJSON: JSONValue {
        var o: [String: JSONValue] = ["via": .string(via)]
        for (k, v) in observed { o[k] = .string(v) }
        return .object(o)
    }
}

/// Runs parsed commands in one of three modes.
///
/// * dry-run: plans OS events, posts nothing.
/// * background: AX first (press, focus, insert text, confirm), else
///   `CGEventPostToPid` to the target app; the real pointer never moves.
/// * drive: real `CGEventPost` to the HID stream (moves the pointer).
///
/// Tracks held keys and buttons and releases them on stop, NACK or crash.
/// Every posted event carries `Freefall.eventTag`.
public final class Executor {
    public var mode: InputMode
    /// App name or bundle id to aim background input at; nil = the app under the point.
    public var targetApp: String?
    /// Without a target app, element lines may act on the app in front (the
    /// one their table was read from). Off: they need a target app.
    public var frontElements = false
    /// The process an element line may act on: the target app, or the app the
    /// element belongs to while that app is in front.
    func elementPID(_ expected: ElementSnapshot) -> pid_t? {
        if let name = targetApp { return Apps.find(name)?.processIdentifier }
        return frontElements && frontmostPID() == expected.pid ? expected.pid : nil
    }
    public let poster: EventPoster
    public let clock: SessionClock
    public private(set) var held = HeldState()
    /// Where the last posted pointer event went, and where the held mouse
    /// button went down (global points). A stop lets go there, not over
    /// whatever the pointer was dragged onto.
    var lastPoint: CGPoint?
    public private(set) var pressedAt: CGPoint?
    /// Our own pid, never targeted.
    let ownPID = ProcessInfo.processInfo.processIdentifier
    /// Where the last pid-targeted command went (keyboard follows the last click).
    public private(set) var lastPID: pid_t?
    /// Background mode tries AX before events. Off = always CGEventPostToPid.
    public var preferAX = true
    /// OS events actually posted (not planned), for proofs and tests.
    public private(set) var postedCount = 0
    /// Only the next command can use a verified background Cmd+A.
    private(set) var selectedAll: SelectedAll?
    /// Drive mode with a target app refuses clicks that would land on another
    /// app's window. Sessions set this from the capture mode: on in Private
    /// mode, off when the whole screen is shared (the agent may act on any window).
    public var restrictClicksToTarget = true
    /// Drive mode with a target app: every on-screen window that can take the
    /// click now, front to back, marked when the target owns it; nil when the
    /// target is not running. Replaceable in tests.
    public lazy var windowStack: () -> [StackedWindow]? = { [unowned self] in
        guard let name = self.targetApp, let pid = Apps.find(name)?.processIdentifier else { return nil }
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let own = OwnWindows.snapshot()
        return Self.clickStack(info, target: pid, own: self.ownPID, ownClickThrough: own.clickThrough, ownTakingClicks: own.takingClicks)
    }

    /// The windows a HID click can land on, front to back, from
    /// CGWindowListCopyWindowInfo rows (already front to back, all layers):
    /// floating panels, banners, the Dock, menus and popovers count like any
    /// window, so another app's on top of the target blocks the point. Rows
    /// with alpha 0 are dropped. Freefall's own windows are dropped only when
    /// they ignore mouse events (`ownClickThrough`, by window number), and
    /// the parts of those that still take clicks (`ownTakingClicks`, Quartz
    /// global points) go on top as blocking.
    static func clickStack(_ info: [[String: Any]], target pid: pid_t, own: pid_t,
                           ownClickThrough: Set<Int>, ownTakingClicks: [CGRect]) -> [StackedWindow] {
        var out = ownTakingClicks.map {
            StackedWindow(x: Double($0.minX), y: Double($0.minY), w: Double($0.width), h: Double($0.height), isTarget: false, owner: "Freefall")
        }
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            if owner == own, let n = (w[kCGWindowNumber as String] as? NSNumber)?.intValue, ownClickThrough.contains(n) { continue }
            out.append(StackedWindow(x: Double(b["X"] ?? 0), y: Double(b["Y"] ?? 0), w: Double(b["Width"] ?? 0), h: Double(b["Height"] ?? 0),
                                     isTarget: owner == pid && owner != own, owner: w[kCGWindowOwnerName as String] as? String))
        }
        return out
    }
    /// The `off_target_window` error line for the brain, plus a note for the
    /// user only. Another app's name never goes to the brain or a model: the
    /// error says just "blocked by another app's window", and the owner's name
    /// (kCGWindowOwnerName; "Window Server" for the menu bar) goes into the
    /// local note for the client log and the pill.
    static func offTarget(app: String, blocker: StackedWindow?) -> (error: String, localNote: String?) {
        guard let blocker else {
            return ("off_target_window: that point is not on a visible part of \(app)'s windows (a gap or the border "
                + "around them); aim inside a visible part of the app", nil)
        }
        let name = blocker.owner.flatMap { $0.isEmpty ? nil : $0 }
        return ("off_target_window: blocked by another app's window", name.map { "Blocked by \($0)" } ?? "Blocked by another window")
    }

    /// The real pointer (Quartz points), where a press without a point lands.
    public var pointerLocation: () -> (x: Double, y: Double) = {
        let p = CGEvent(source: nil)?.location ?? .zero
        return (Double(p.x), Double(p.y))
    }

    // A hover or a drag can expose a different window within the same app.
    // Pin both ends of a drag, even without a visible approach.
    struct DriveWindow: Equatable {
        let pid: pid_t
        let number: Int
        let bounds: CGRect
        /// The process instance, so a reused pid never matches.
        var process: ProcessIdentity? = nil
        /// The windows under it at the same point, down to the first normal
        /// one: an overlay across the screen must not hide a change below it.
        var behind: [DriveWindow] = []

        /// The same window, wherever it is now.
        func isSame(as other: DriveWindow) -> Bool {
            pid == other.pid && number == other.number && process == other.process
        }
    }
    /// The windows on screen at one moment, front to back.
    struct WindowList {
        /// `window` nil: a click there is not ours to make (one of our own
        /// windows, or one with no owner).
        var rows: [(window: DriveWindow?, bounds: CGRect, layer: Int)]
        /// Where our own windows take clicks.
        var ownTakingClicks: [CGRect] = []

        /// The window a click at `p` lands on.
        func at(_ p: CGPoint) -> DriveWindow? {
            guard !ownTakingClicks.contains(where: { $0.contains(p) }) else { return nil }
            var top: DriveWindow?
            for row in rows where row.bounds.contains(p) {
                if let window = row.window {
                    if top == nil { top = window } else { top?.behind.append(window) }
                } else if top == nil {
                    return nil
                }
                if row.layer == 0 { break }
            }
            return top
        }

        /// The list without `held`, a window the pointer is dragging; nil once it is gone.
        func without(_ held: DriveWindow) -> WindowList? {
            var out = self
            out.rows.removeAll { $0.window?.isSame(as: held) == true }
            return out.rows.count < rows.count ? out : nil
        }
        /// The list without drag images, which never take the drop.
        func withoutDragImages() -> WindowList {
            var out = self
            out.rows.removeAll { $0.layer == Int(CGWindowLevelForKey(.draggingWindow)) }
            return out
        }

        static func now() -> WindowList? {
            guard let info = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
            let own = OwnWindows.snapshot()
            return read(info, own: getpid(), ownClickThrough: own.clickThrough, ownTakingClicks: own.takingClicks)
        }

        /// `info`: CGWindowListCopyWindowInfo rows. Invisible windows and our
        /// own that ignore the mouse are left out.
        static func read(_ info: [[String: Any]], own: pid_t, ownClickThrough: Set<Int>, ownTakingClicks: [CGRect],
                         process: (pid_t) -> ProcessIdentity? = ProcessIdentity.of) -> WindowList {
            var known: [pid_t: ProcessIdentity?] = [:]
            var out = WindowList(rows: [], ownTakingClicks: ownTakingClicks)
            for row in info {
                if let a = row[kCGWindowAlpha as String] as? NSNumber, a.doubleValue <= 0 { continue }
                guard let b = row[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
                let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                let owner = row[kCGWindowOwnerPID as String] as? pid_t, id = row[kCGWindowNumber as String] as? Int
                if owner == own, let id, ownClickThrough.contains(id) { continue }
                var window: DriveWindow?
                if let owner, let id, owner != own {
                    if known[owner] == nil { known[owner] = .some(process(owner)) }
                    window = DriveWindow(pid: owner, number: id, bounds: rect, process: known[owner] ?? nil)
                }
                out.rows.append((window, rect, row[kCGWindowLayer as String] as? Int ?? 0))
            }
            return out
        }
    }
    struct DriveTarget {
        let point: CGPoint
        let points: [CGPoint]
        let windows: [DriveWindow]
        let bound: ProcessIdentity?
    }
    var approachGuard: (() -> Bool)?
    var screenGuard: (() -> Bool)?
    private var monitoredDisplay: Bool { mode == .drive && targetApp == nil && screenGuard != nil }
    static func approaches(_ command: Command) -> Bool {
        switch command {
        case .click, .double, .drag, .pressElement, .focusElement: return true
        default: return false
        }
    }

    /// The windows on screen now. Replaced in tests.
    var shownWindows: () -> WindowList? = WindowList.now
    lazy var driveWindows: ([CGPoint]) -> [DriveWindow] = { [unowned self] points in
        self.windowsNow(points).compactMap { $0 }
    }
    /// The window at each point now; nil where one of our own takes the click.
    func windowsNow(_ points: [CGPoint]) -> [DriveWindow?] {
        guard let list = shownWindows() else { return points.map { _ in nil } }
        return points.map(list.at)
    }

    /// Read-only preflight on the executor queue. Reuse the actual event
    /// plan for coordinates and the element table's normal stale checks.
    func driveTarget(_ cmd: Command, mapping: Mapping?, entry: ElementEntry<AXNode>?) -> DriveTarget? {
        guard mode == .drive, Self.approaches(cmd), let mapping else { return nil }
        if !held.isEmpty {
            // A modified drag skips approach. Never replace a prior mouse press.
            guard case .drag = cmd, held.button == nil, held.keys == held.modifiers else { return nil }
        }
        let points: [CGPoint]
        if let entry {
            guard let pid = elementPID(entry.snapshot),
                  pid == entry.ref.pid, pid == entry.snapshot.pid,
                  let now = ElementReader.snapshot(entry.ref), now.enabled,
                  ElementCheck.changed(entry.snapshot, now) == nil, let c = now.center,
                  mapping.display.contains(c.x, c.y) else { return nil }
            points = [CGPoint(x: c.x, y: c.y)]
        } else {
            var copy = held
            guard let plan = try? EventPlanner.plan(cmd, mapping: mapping, held: &copy) else { return nil }
            if targetApp != nil, restrictClicksToTarget {
                guard let stack = windowStack(), CaptureSource.offTarget(plan, stack: stack, pointer: pointerLocation()) == nil
                else { return nil }
            }
            points = plan.filter { $0.kind == .mouseDown || $0.kind == .mouseUp }
                .compactMap { event in event.x.flatMap { x in event.y.map { CGPoint(x: x, y: $0) } } }
                .reduce(into: []) { if $0.last != $1 { $0.append($1) } }
        }
        guard let point = points.first else { return nil }
        let windows = driveWindows(points)
        guard windows.count == points.count else { return nil }
        if let entry, windows.first?.pid != entry.snapshot.pid { return nil }
        let bound = boundTarget()
        if targetApp != nil, restrictClicksToTarget {
            guard let bound, targetAlive(bound), windows.allSatisfy({ $0.pid == bound.pid }) else { return nil }
        }
        return DriveTarget(point: point, points: points, windows: windows, bound: bound)
    }

    func sameWindows(_ target: DriveTarget) -> Bool {
        mode == .drive && boundTarget() == target.bound && (target.bound.map(targetAlive) ?? true)
            && driveWindows(target.points) == target.windows
    }

    func stillAt(_ target: DriveTarget) -> Bool { notStillAt(target) == nil }

    /// Why the pointer is no longer where an approach left it, for
    /// diagnostics: keys_held, window_changed or pointer_off_<N>pt; nil while it is.
    func notStillAt(_ target: DriveTarget) -> String? {
        guard held.isEmpty else { return "keys_held" }
        guard sameWindows(target) else { return "window_changed" }
        let p = pointerLocation()
        let off = hypot(p.x - target.point.x, p.y - target.point.y)
        return off <= 1.5 ? nil : "pointer_off_\(Int(off.rounded()))pt"
    }

    /// The frontmost app's pid: where drive-mode key events land.
    public var frontmostPID: () -> pid_t? = { Apps.frontmost?.processIdentifier }
    /// The app with focus, read live from Accessibility (not AppKit's
    /// cached frontmost app, which lags off the main thread): an `open` in
    /// Drive is done only once the app it opened has it.
    /// Waits at most 0.1 s, so an app that does not answer cannot hold this
    /// queue (and Stop with it).
    public var liveFrontPID: () -> pid_t? = { FrontApp.focusedPID() }
    /// How long `open` hears nothing from Accessibility before the frontmost
    /// app decides: on some Macs that read fails every time (public #1217).
    var focusSilence = 0.3
    /// Private mode: the process instance capture is bound to (the app the
    /// user shares). The session sets it; nil falls back to the target app
    /// by name, taken once per command.
    public var boundTarget: () -> ProcessIdentity? = { nil }
    /// The process instance is still the one running under its pid.
    public var targetAlive: (ProcessIdentity) -> Bool = { ProcessIdentity.stillBound($0, current: ProcessIdentity.of($0.pid)) }

    func keyTarget() -> ProcessIdentity? {
        if let bound = boundTarget() { return bound }
        return targetApp.flatMap { Apps.find($0)?.processIdentifier }.flatMap { ProcessIdentity.of($0) }
    }

    struct TargetLeftFront: Error {}
    struct StaleDrag: Error {}
    struct LostScreen: Error {}
    /// Keys refused before they are posted; `message` is the outcome's error.
    struct RefusedKeys: Error { let message: String }
    static let sessionChordRefused = "bad_command: system chord (lock, log out or Force Quit) is never sent"
    static let appOnlyChordRefused = "bad_command: system shortcut (app search, app switcher, screenshot, Dock, "
        + "VoiceOver or a focus key) is not sent while keys go only to the shared app"
    static let modifiedTypeRefused = "bad_command: text is not typed while cmd or control is held (it would run "
        + "shortcuts); release them first"
    /// Chords loginwindow handles even when posted to one process (control+cmd+q
    /// posted to one pid locked a Mac): refused in every acting mode.
    static let sessionChords: [Set<String>] = [
        ["control", "cmd", "q"], ["cmd", "shift", "q"], ["cmd", "option", "shift", "q"],
        ["cmd", "option", "escape"], ["cmd", "option", "shift", "escape"],
    ]
    /// System shortcuts refused where keys go only to the shared app (Private
    /// Drive, Background), whether or not posting to a process reaches the
    /// system: app search, the app switcher, screenshots, the Dock, VoiceOver
    /// and the keyboard focus keys (menu bar, Dock, status menus).
    static let appOnlyChords: [Set<String>] = [
        ["cmd", "space"], ["cmd", "option", "space"], ["cmd", "tab"], ["cmd", "shift", "tab"],
        ["cmd", "option", "d"], ["cmd", "f5"], ["cmd", "option", "f5"],
        ["control", "f2"], ["control", "f3"], ["control", "f8"],
    ] + ["3", "4", "5"].flatMap { k -> [Set<String>] in [["cmd", "shift", k], ["cmd", "shift", "control", k]] }
    /// The chord as compared: names normalized, right-hand modifiers as left,
    /// fn and globe dropped (only control, cmd, option, shift and the main key count).
    static func chordKeys(_ keys: [String]) -> Set<String> {
        Set(keys.compactMap { name in
            let k = Keys.normalize(name) ?? name.lowercased()
            let base = k.hasPrefix("right") && k != "right" ? String(k.dropFirst(5)) : k
            return base == "fn" || base == "globe" ? nil : base
        })
    }
    /// Why these keys down together are never sent, or nil.
    static func refusedChord(_ keys: [String], appOnly: Bool) -> String? {
        let set = chordKeys(keys)
        if sessionChords.contains(set) { return sessionChordRefused }
        return appOnly && appOnlyChords.contains(set) ? appOnlyChordRefused : nil
    }
    static func isSessionChord(_ keys: [String]) -> Bool { sessionChords.contains(chordKeys(keys)) }
    /// Keys go only to the shared app: Private Drive and Background.
    var keysStayInApp: Bool { mode == .background || (mode == .drive && targetApp != nil && restrictClicksToTarget) }
    /// cmd or control is down, so typed text would run shortcuts.
    var shortcutModifierHeld: Bool { !Self.chordKeys(held.keys).isDisjoint(with: ["cmd", "control"]) }
    static let shortcutFlags = (Keys.modifierFlags["cmd"] ?? 0) | (Keys.modifierFlags["control"] ?? 0)
    /// Private Drive: the shared app's pid once keys went to it.
    private(set) var keyPID: pid_t?
    static func isKey(_ e: OSEvent) -> Bool { e.kind == .keyDown || e.kind == .keyUp || e.kind == .unicode }
    static let keysOffTarget = "target_not_front: the shared app is not in front; keys would reach another app"
    static let targetChanged = "target_changed: the shared app left the front while typing; stopped and released held keys"
    /// How long drive mode waits for the target to come forward after a click.
    public var frontmostWait: Double = 0.5
    /// How long `axType` polls `AXValue` after an AX write returns success, so
    /// asynchronous AX trees (Chromium/Electron `contenteditable`) settle before
    /// falling back to key events (which would otherwise insert a duplicate copy).
    public var axTypeSettleTimeout: Double = 0.2
    var axTypeSleep: (useconds_t) -> Void = { usleep($0) }

    public init(mode: InputMode, targetApp: String? = nil, poster: EventPoster? = nil, clock: SessionClock = SessionClock()) {
        self.mode = mode
        self.targetApp = targetApp
        // Dry-run and Guide never get a poster that can reach the OS.
        self.poster = poster ?? (mode == .dryRun || mode == .guide ? RecordingPoster() : CGEventPoster())
        self.clock = clock
    }

    public var inputBackend: String {
        switch mode {
        case .dryRun, .guide: return "none"
        case .background: return "ax+pid"
        case .drive: return "cgevent"
        }
    }

    /// Guide mode's refusal, for every command that is not guide-safe.
    public static let guideRefusal = "guide_mode: Guide never acts; point, circle or say instead"

    // MARK: - Target resolution

    public func targetPID(at point: CGPoint?) -> pid_t? {
        if let name = targetApp {
            return Apps.find(name)?.processIdentifier
        }
        if let p = point, let pid = Apps.pidAt(p, excluding: [ownPID]) { return pid }
        if let last = lastPID { return last }
        if let f = Apps.frontmost?.processIdentifier, f != ownPID { return f }
        return nil
    }

    // MARK: - Execute

    /// Marks the time this executor acts, so nothing it posts can approve
    /// the confirmation pill.
    var injected = InjectedInput.shared

    private typealias Recipient = (pid: pid_t, matches: () -> Bool)

    public func execute(_ cmd: Command, mapping: Mapping?) -> ExecOutcome {
        execute(cmd, mapping: mapping, recipient: nil)
    }

    private func execute(_ cmd: Command, mapping: Mapping?, recipient: Recipient?) -> ExecOutcome {
        injected.begin()
        defer { injected.end() }
        let selection = selectedAll
        selectedAll = nil
        // Guide never acts: refused before planning, so nothing is posted or held.
        if mode == .guide && !cmd.isGuideSafe {
            return ExecOutcome(ok: false, error: Self.guideRefusal, via: "none")
        }
        // Lock, log out and Force Quit chords: never, whatever the mode or the
        // path (AX, pid or HID), including keys held earlier. Where keys go only
        // to the shared app, no system shortcut either. Text typed while cmd or
        // control is held would be shortcuts too.
        if mode != .dryRun && mode != .guide {
            if case .press(let keys) = cmd, let why = Self.refusedChord(held.keys + keys, appOnly: keysStayInApp) {
                return ExecOutcome(ok: false, error: why, via: "none")
            }
            if case .type = cmd, shortcutModifierHeld {
                return ExecOutcome(ok: false, error: Self.modifiedTypeRefused, via: "none")
            }
        }
        if cmd.element != nil {  // only executeElement acts on table ids
            return ExecOutcome(ok: false, error: "bad_command: element commands need an element table", via: "none")
        }
        if case .open(let name) = cmd { return open(name) }
        // The picture travels with the wire command; the session calls copyPicture.
        if case .copyRegion = cmd { return copyPicture(nil) }
        var input = cmd
        if monitoredDisplay {
            switch cmd {
            case .click, .double:
                guard held.button == nil else { return ExecOutcome(ok: false, error: "button_held", via: "none") }
            case .press(let keys):
                // Only release modifiers pressed by this line. Held flags are already in the plan.
                var modifiers = Set(held.modifiers)
                let fresh = keys.filter { !Keys.isModifier($0) || modifiers.insert($0).inserted }
                guard !fresh.isEmpty, !fresh.contains(where: held.keys.contains) else {
                    return ExecOutcome(ok: false, error: "key_held", via: "none")
                }
                input = .press(keys: fresh)
            default: break
            }
        }
        var planHeld = held
        let planned: [OSEvent]
        do {
            planned = try EventPlanner.plan(input, mapping: mapping, held: &planHeld)
        } catch {
            return ExecOutcome(ok: false, error: "no_frame_mapping", via: "none")
        }
        let cursor: CGPoint? = cmd.point.flatMap { p in
            mapping.map { m in let g = m.toGlobal(Double(p.x), Double(p.y)); return CGPoint(x: g.x, y: g.y) }
        }
        if cmd.isShow {  // points and ink: the overlay draws them, in every mode
            return ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), cursor: cursor)
        }
        switch mode {
        case .guide:
            // Only guide-safe commands get here, and they plan no input
            // (a wait plans a sleep, which the session runs off this queue).
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), cursor: cursor)
        case .dryRun:
            held = planHeld
            for e in planned { try? poster.post(e, to: .system) }
            return ExecOutcome(ok: true, via: cmd.isMutating || cursor != nil ? "dry-run" : "noop", postedAt: clock.now(),
                               planned: planned, cursor: cursor)
        case .drive:
            // A release without a point (`release_mouse`) always goes through.
            if targetApp != nil, restrictClicksToTarget, planned.contains(where: { $0.kind == .mouseDown || $0.kind == .scroll || ($0.kind == .mouseUp && $0.x != nil) }) {
                // HID events land on the frontmost window under the point:
                // refuse any where that is not the target app's.
                guard let stack = windowStack() else {
                    return ExecOutcome(ok: false, error: "no_target_app", via: "none", planned: planned, cursor: cursor)
                }
                if let off = CaptureSource.offTarget(planned, stack: stack, pointer: pointerLocation()) {
                    let msg = Self.offTarget(app: targetApp ?? "the target app", blocker: off.blocker)
                    var out = ExecOutcome(ok: false, error: msg.error, via: "none", planned: planned, cursor: cursor)
                    out.localNote = msg.localNote
                    return out
                }
            }
            // Private mode: HID keys go to whatever app is in front, and focus
            // can move between the chunks of one long `type`. Each key down
            // and each typed chunk first checks the bound target is still the
            // frontmost app; on a change nothing more is typed and held keys
            // are let go. (Whole-display Drive acts on any app, as before.)
            // Keys go to the shared app's process, not the HID stream, so a
            // panel that takes keyboard focus while the app stays in front
            // (Spotlight, Alfred, the emoji picker) and system shortcuts
            // (screenshots) never get them. Clicks stay HID events.
            var keyGuard = recipient?.matches
            if monitoredDisplay, case .type = cmd, recipient == nil, planned.count > 1 {
                let pid = frontmostPID()
                keyGuard = { [unowned self] in pid != nil && self.frontmostPID() == pid }
            }
            var keysTo: PostTarget?
            if targetApp != nil, restrictClicksToTarget {
                if planned.contains(where: { $0.kind == .keyDown || $0.kind == .unicode }) {
                    guard let target = keyTarget() else {
                        releaseAll()  // keys an earlier `hold` line left down
                        return ExecOutcome(ok: false, error: "no_target_app", via: "none", planned: planned, cursor: cursor)
                    }
                    // A click just before may still be bringing it forward: wait
                    // for the first key only, never once anything was typed.
                    guard waitFrontmost(target.pid), targetAlive(target) else {
                        releaseAll()
                        return ExecOutcome(ok: false, error: Self.keysOffTarget, via: "none", planned: planned, cursor: cursor)
                    }
                    keyGuard = { [unowned self] in
                        self.frontmostPID() == target.pid && self.targetAlive(target)
                            && (recipient.map { $0.pid == target.pid && $0.matches() } ?? true)
                    }
                    keyPID = target.pid
                }
                // A release goes where its key went down.
                keysTo = keyPID.map { .process($0) }
            }
            let t = clock.now()
            do {
                if approachGuard?() == false { return ExecOutcome(ok: false, error: "stale_target", via: "none") }
                try postAll(planned, to: .system, keysTo: keysTo, beforeKey: keyGuard, command: cmd)
            } catch is LostScreen {
                // The first chunk could already be in the target. Never signal a replayable stale action.
                return ExecOutcome(ok: false, error: "target_changed: screen evidence lost during input", via: "hid-events", postedAt: t)
            } catch is StaleDrag {
                return ExecOutcome(ok: false, error: "stale_target", via: "hid-events", postedAt: t, planned: planned)
            } catch is TargetLeftFront {
                return ExecOutcome(ok: false, error: Self.targetChanged, via: keysTo != nil ? "pid-events" : "hid-events",
                                   postedAt: t, planned: planned, cursor: cursor)
            } catch let refused as RefusedKeys {
                return ExecOutcome(ok: false, error: refused.message, via: "none", planned: planned, cursor: cursor)
            } catch {
                return ExecOutcome(ok: false, error: "\(error)", via: "hid-events", planned: planned, cursor: cursor)
            }
            // Keys posted to the shared app's process are not HID events.
            let via = planned.isEmpty ? "noop"
                : keysTo != nil && planned.allSatisfy({ Self.isKey($0) || $0.kind == .sleep }) ? "pid-events" : "hid-events"
            return ExecOutcome(ok: true, via: via, postedAt: t, planned: planned, cursor: cursor)
        case .background:
            return background(cmd, planned: planned, planHeld: planHeld, cursor: cursor, selection: selection, recipient: recipient)
        }
    }

    /// `beforeKey`: checked before each key down and unicode chunk; false
    /// stops the batch (held keys are released) with `TargetLeftFront`.
    /// `keysTo`: where key and unicode events go instead of `target`
    /// (Private Drive: the shared app's pid).
    func postAll(_ evs: [OSEvent], to target: PostTarget, keysTo: PostTarget? = nil,
                 beforeKey: (() -> Bool)? = nil, command: Command? = nil) throws {
        do {
            for e in evs {
                // A stop invalidates the ticket before waiting on this queue.
                // Throw through releaseAll so recovery goes to the press point.
                if case .drag? = command {
                    if e.kind == .mouseDown || e.kind == .mouseDrag || e.kind == .mouseUp,
                       approachGuard?() == false { throw StaleDrag() }
                } else if monitoredDisplay, e.kind == .mouseDown, approachGuard?() == false {
                    throw LostScreen()
                }
                if let beforeKey, e.kind == .keyDown || e.kind == .unicode, !beforeKey() { throw TargetLeftFront() }
                // Lock, log out and Force Quit chords reach loginwindow even when
                // posted to one process: never, in any acting mode, however the
                // keys were held. Nor system shortcuts where keys stay in the
                // app, nor text while cmd or control is down.
                if e.kind == .keyDown, let key = e.key, let why = Self.refusedChord(held.keys + [key], appOnly: keysStayInApp) {
                    throw RefusedKeys(message: why)
                }
                if e.kind == .unicode, shortcutModifierHeld || e.flags & Self.shortcutFlags != 0 {
                    throw RefusedKeys(message: Self.modifiedTypeRefused)
                }
                if e.kind == .keyDown || e.kind == .unicode || e.kind == .mouseDown ||
                    (monitoredDisplay && (e.kind == .mouseMove || e.kind == .mouseDrag || e.kind == .scroll)),
                   screenGuard?() == false { throw LostScreen() }
                try poster.post(e, to: Self.isKey(e) ? keysTo ?? target : target)
                if e.kind != .sleep { postedCount += 1 }
                let at = e.x.flatMap { x in e.y.map { CGPoint(x: x, y: $0) } }
                // Track only events actually posted, including partial chords and drags.
                switch e.kind {
                case .keyDown:
                    if let key = e.key, !held.keys.contains(key) { held.keys.append(key) }
                case .keyUp: held.keys.removeAll { $0 == e.key }
                case .mouseDown:
                    held.button = e.button
                    pressedAt = at ?? lastPoint  // `hold mouse` goes down where the last move left the pointer
                case .mouseUp:
                    held.button = nil
                    pressedAt = nil
                default: break
                }
                if let at { lastPoint = at }
            }
        } catch {
            releaseAll()
            throw error
        }
    }

    private func background(_ cmd: Command, planned: [OSEvent], planHeld: HeldState, cursor: CGPoint?,
                            selection: SelectedAll?, recipient: Recipient?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none", planned: planned, cursor: cursor) }

        switch cmd {
        case .say, .done, .note, .taskAdd, .taskActivate, .taskDone:
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .wait(let ms):
            usleep(useconds_t(max(0, ms)) * 1000)
            return ExecOutcome(ok: true, via: "noop", postedAt: clock.now(), planned: planned)
        case .inspect:
            guard let p = cursor, let pid = targetPID(at: p) else { return fail("no_target_app") }
            let node = AXNode.application(pid: pid).element(at: p)
            return ExecOutcome(ok: true, via: "ax-read", postedAt: clock.now(), observed: node?.summary ?? [:], planned: planned, cursor: cursor)
        default:
            break
        }

        guard let pid = recipient?.pid ?? targetPID(at: cursor) else { return fail("no_target_app") }
        if !held.isEmpty && lastPID != pid {
            releaseAll()
            return fail("target_changed")
        }
        lastPID = pid
        if let selection, case .type(let text) = cmd {
            return replaceSelection(selection, text: text, pid: pid, requested: nil, planned: planned)
        }
        lazy var app = AXNode.application(pid: pid)

        // A named field reaching this point already declined AX insertion.
        switch preferAX && recipient == nil ? cmd : .wait(ms: 0) {
        case .click(_, _, let button, let count) where button == .left && count == 1:
            if let p = cursor, let hit = app.elementOrDeepest(at: p) {
                if let out = axClick(hit, planned: planned, cursor: p) { return out }
            }
        case .type(let text):
            if let out = axType(text, app: app, planned: planned) { return out }
        case .press(let keys) where Self.isSelectAll(keys, held: planHeld):
            if let node = app.focused, node.pid == pid, node.isText, !node.isSecure {
                guard let process = ProcessIdentity.of(pid) else { return fail("stale_target") }
                return selectAll(field: AXTextField(node), pid: pid, planned: planned) { requested in
                    guard ProcessIdentity.stillBound(process, current: ProcessIdentity.of(pid)),
                          let focused = app.focused, focused.pid == pid, CFEqual(focused.element, node.element),
                          focused.isText, !focused.isSecure, focused.enabled else { return false }
                    return requested.map { CFEqual($0.element, focused.element) } ?? true
                }
            }
        case .press(let keys) where keys.count == 1:
            if let out = axPress(keys[0], app: app, planned: planned) { return out }
        default:
            break
        }

        // Fallback: events to the process; the real pointer stays put.
        let t = clock.now()
        do {
            try postAll(planned, to: .process(pid), beforeKey: recipient?.matches, command: cmd)
        } catch is StaleDrag {
            return fail("stale_target")
        } catch is TargetLeftFront {
            return ExecOutcome(ok: false, error: "stale_target", via: "pid-events", postedAt: t, planned: planned)
        } catch let refused as RefusedKeys {
            return fail(refused.message)
        } catch {
            return fail("\(error)")
        }
        var observed: [String: String] = ["pid": String(pid)]
        if recipient == nil, let f = app.focused { observed.merge(f.summary.mapValues { $0 }, uniquingKeysWith: { a, _ in a }) }
        return ExecOutcome(ok: true, via: planned.isEmpty ? "noop" : "pid-events", postedAt: t, observed: observed, planned: planned, cursor: cursor)
    }

    /// Press a button-like element, or focus a text element.
    func axClick(_ hit: AXNode, planned: [OSEvent], cursor: CGPoint) -> ExecOutcome? {
        var node: AXNode? = hit
        for _ in 0..<4 {
            guard let n = node else { break }
            if n.isText {
                let t = clock.now()
                guard n.set(kAXFocusedAttribute, kCFBooleanTrue) else { return nil }
                var obs = n.summary
                obs["focused"] = String(AXNode.application(pid: n.pid).focused.map { CFEqual($0.element, n.element) } ?? false)
                return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: obs, planned: planned, cursor: cursor)
            }
            if AXNode.pressRoles.contains(n.role), n.actions.contains(kAXPressAction) {
                let t = clock.now()
                guard n.perform(kAXPressAction) else { return nil }
                return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: n.summary, planned: planned, cursor: cursor)
            }
            node = n.parent
        }
        return nil
    }

    /// Testable seam for `axType`: wraps the AX attributes of one focused text field.
    struct AXTextField {
        var isSecure: Bool
        var readValue: () -> String?
        var isSettable: (String) -> Bool
        var set: (String, String) -> Bool
        var summary: () -> [String: String]
        var readRange: () -> NSRange? = { nil }
        var readSelection: () -> String? = { nil }
        var setRange: (NSRange) -> Bool = { _ in false }

        init(_ node: AXNode) {
            isSecure = node.isSecure
            readValue = { node.value }
            readSelection = { node.attr(kAXSelectedTextAttribute) as? String }
            isSettable = { node.isSettable($0) }
            set = { node.set($0, $1 as CFString) }
            summary = { node.summary }
            readRange = {
                guard let raw = node.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
                var r = CFRange()
                guard AXValueGetValue(raw as! AXValue, .cfRange, &r) else { return nil }
                return NSRange(location: r.location, length: r.length)
            }
            setRange = { range in
                var r = CFRange(location: range.location, length: range.length)
                guard let value = AXValueCreate(.cfRange, &r) else { return false }
                return node.set(kAXSelectedTextRangeAttribute, value)
            }
        }

        init(isSecure: Bool = false, readValue: @escaping () -> String?, isSettable: @escaping (String) -> Bool,
             set: @escaping (String, String) -> Bool, summary: @escaping () -> [String: String] = { ["role": "AXTextArea"] })
        {
            self.isSecure = isSecure
            self.readValue = readValue
            self.isSettable = isSettable
            self.set = set
            self.summary = summary
        }
    }

    struct SelectedAll {
        let pid: pid_t
        let field: AXTextField
        let matchesFocus: (AXNode?) -> Bool
        let range: NSRange
        // String.hashValue collapses distinct, canonically equivalent selections.
        let valueHash: SHA256.Digest
    }

    static func isSelectAll(_ keys: [String], held: HeldState) -> Bool {
        held.isEmpty && keys.count == 2 && keys.contains("a") && (keys.contains("cmd") || keys.contains("rightcmd"))
    }

    /// A background app can ignore posted shortcuts. Verify the selection
    /// in the field before acknowledging Cmd+A.
    func selectAll(field: AXTextField, pid: pid_t, planned: [OSEvent], matchesFocus: @escaping (AXNode?) -> Bool) -> ExecOutcome {
        selectedAll = nil
        let t = clock.now()
        guard !field.isSecure, matchesFocus(nil), let value = field.readValue() else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let range = NSRange(location: 0, length: value.utf16.count)
        guard field.isSettable(kAXSelectedTextRangeAttribute), field.setRange(range), field.readRange() == range else {
            return ExecOutcome(ok: false, error: "selection_unverified", via: "none")
        }
        selectedAll = SelectedAll(pid: pid, field: field, matchesFocus: matchesFocus, range: range,
                                  valueHash: SHA256.hash(data: Data(value.utf8)))
        return ExecOutcome(ok: true, via: "ax-select-all", postedAt: t, planned: planned)
    }

    /// Refocusing can collapse the selection. Replace in place and check the
    /// whole result, even when the original text already matched.
    func replaceSelection(_ selection: SelectedAll, text: String, pid: pid_t, requested: AXNode?, planned: [OSEvent]) -> ExecOutcome {
        let field = selection.field
        guard mode == .background, preferAX, held.isEmpty, selection.pid == pid, selection.matchesFocus(requested),
              let attribute = [kAXSelectedTextAttribute, kAXValueAttribute].first(where: field.isSettable),
              let value = field.readValue(), value.utf16.count == selection.range.length,
              SHA256.hash(data: Data(value.utf8)) == selection.valueHash,
              field.readRange() == selection.range, selection.matchesFocus(requested) else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let t = clock.now()
        let expected = Self.normalizeAXText(text)
        guard field.set(attribute, text), waitForAXValue(field, matching: { Self.normalizeAXText($0) == expected }) != nil,
              selection.matchesFocus(requested) else {
            // An ambiguous write must never be retried as an append.
            return ExecOutcome(ok: false, error: "replacement_unverified", via: "none")
        }
        return ExecOutcome(ok: true, via: attribute == kAXSelectedTextAttribute ? "ax-insert" : "ax-value",
                           postedAt: t, observed: field.summary(), planned: planned)
    }

    static func normalizeAXText(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    func waitForAXValue(_ field: AXTextField, matching accept: (String) -> Bool) -> String? {
        let stepUs: useconds_t = 10_000  // 10 ms
        let maxPolls = max(0, Int((axTypeSettleTimeout * 1000 / 10).rounded()))
        for attempt in 0...maxPolls {
            if let after = field.readValue(), accept(after) { return after }
            if attempt < maxPolls { axTypeSleep(stepUs) }
        }
        return nil
    }

    /// Plain background typing can use the current field only. A prior
    /// click's field can already belong to a different conversation.
    func axType(_ text: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        guard let node = app.focused, node.isText, node.pid == app.pid else { return nil }
        return axType(text, field: AXTextField(node), planned: planned) {
            app.focused.map { CFEqual($0.element, node.element) } == true
        }
    }

    /// nil means no AX write was attempted. After any setter call a failed
    /// acknowledgement or readback is terminal, including a renderer timeout.
    func axType(_ text: String, field: AXTextField, planned: [OSEvent],
                matchesFocus: () -> Bool = { true }) -> ExecOutcome? {
        guard !text.isEmpty else { return nil }
        let before = field.isSecure ? nil : field.readValue()
        let range = field.isSecure ? nil : field.readRange()
        let sentinel = (before == "\n" || before == "\r\n") && !text.hasPrefix("\n")
        let stale = ExecOutcome(ok: false, error: "stale_target", via: "none")
        var expected = text
        var selected: Substring?
        if !field.isSecure {
            guard let before else { return stale }
            if let range {
                // Range(_:in:) can accept an offset on a trailing UTF-16 surrogate.
                let units = before as NSString
                func boundary(_ offset: Int) -> Bool {
                    offset == units.length || !(0xDC00...0xDFFF).contains(units.character(at: offset))
                }
                guard range.location >= 0, range.location <= units.length,
                      range.length >= 0, range.length <= units.length - range.location,
                      boundary(range.location), boundary(range.location + range.length),
                      let span = Range(range, in: before) else { return stale }
                if range.length > 0 {
                    selected = before[span]
                    guard field.readSelection()?.utf8.elementsEqual(before[span].utf8) == true else { return stale }
                }
                if !sentinel { expected = before.replacingCharacters(in: span, with: text) }
            } else if !before.isEmpty && !sentinel {
                return stale  // Never infer an append from an unreadable caret.
            }
        }
        var attribute: String?
        if field.isSettable(kAXSelectedTextAttribute) {
            attribute = kAXSelectedTextAttribute
        } else if (before == "" || sentinel) && field.isSettable(kAXValueAttribute) {
            attribute = kAXValueAttribute
        }
        if let before {
            guard field.readValue()?.utf8.elementsEqual(before.utf8) == true,
                  field.readRange() == range else { return stale }
            if let selected, field.readSelection()?.utf8.elementsEqual(selected.utf8) != true { return stale }
        }
        guard matchesFocus() else { return stale }
        guard let attribute else { return selected == nil ? nil : stale }
        let t = clock.now()
        let uncertain = ExecOutcome(ok: false, error: "insertion_unverified", via: "none", postedAt: t, planned: planned)
        guard field.set(attribute, text) else { return uncertain }
        let via = attribute == kAXSelectedTextAttribute ? "ax-insert" : "ax-value"
        if field.isSecure {
            return ExecOutcome(ok: true, via: via, postedAt: t, observed: field.summary(), planned: planned)
        }
        let normalized = Self.normalizeAXText(expected)
        guard let after = waitForAXValue(field, matching: {
            let value = Self.normalizeAXText($0)
            return $0 != before && (value == normalized || (sentinel && value == normalized + "\n"))
        }), matchesFocus() else { return uncertain }
        var observed = field.summary()
        observed["value"] = after
        return ExecOutcome(ok: true, via: via, postedAt: t, observed: observed, planned: planned)
    }

    /// Return confirms and Escape cancels the focused element when it supports it.
    func axPress(_ key: String, app: AXNode, planned: [OSEvent]) -> ExecOutcome? {
        guard let f = app.focused else { return nil }
        let action: String
        switch key {
        case "return": action = kAXConfirmAction
        case "escape": action = kAXCancelAction
        default: return nil
        }
        guard f.actions.contains(action) else { return nil }
        let t = clock.now()
        guard f.perform(action) else { return nil }
        return ExecOutcome(ok: true, via: "ax-confirm", postedAt: t, observed: f.summary, planned: planned)
    }

    // MARK: - open "name"

    /// Name -> app or folder on this Mac (OpenTarget), else a running app by
    /// name or bundle id. Replaceable in tests.
    public var resolveOpen: (String) -> OpenTarget? = { request in
        let fm = FileManager.default
        let known = ApplicationNames.spokenApp(request)
        let name = known?.name ?? request
        if let known, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: known.id),
           url.pathExtension.lowercased() == "app", Bundle(url: url)?.bundleIdentifier == known.id {
            // Launch Services can locate nested or localized app bundles.
            return .app(path: url.path)
        }
        let isFolder: (String) -> Bool = { p in
            var dir: ObjCBool = false
            return fm.fileExists(atPath: p, isDirectory: &dir) && dir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: p)
        }
        if let t = OpenTarget.resolve(name, home: fm.homeDirectoryForCurrentUser.path, isFolder: isFolder,
                                      list: { (try? fm.contentsOfDirectory(atPath: $0)) ?? [] }) {
            return t
        }
        if !name.hasPrefix("/"), !name.hasPrefix("~"), let url = Apps.find(name)?.bundleURL { return .app(path: url.path) }
        return ApplicationNames.installed(name)
    }

    /// Opens the app (NSWorkspace) or the folder (in Finder). `activate`:
    /// bring it forward (drive); background opens without taking focus.
    /// Returns an error string or nil. Replaceable in tests.
    public var performOpen: (OpenTarget, Bool) -> String? = { target, activate in
        let ws = NSWorkspace.shared
        let cfg = NSWorkspace.OpenConfiguration()
#if SIDEKICK_LIVE_HARNESS
        // The test copy runs in a private home (CFFIXED_USER_HOME); apps it opens must use the real one.
        if let real = getpwuid(getuid())?.pointee.pw_dir { cfg.environment = ["CFFIXED_USER_HOME": String(cString: real)] }
#endif
        cfg.activates = activate
        let done = DispatchSemaphore(value: 0)
        var failed = false
        var launched: NSRunningApplication?
        switch target {
        case .link(let url, let browser):
            if let browser {
                ws.open([url], withApplicationAt: browser, configuration: cfg) { _, e in
                    failed = e != nil
                    done.signal()
                }
            } else {
                ws.open(url, configuration: cfg) { _, e in
                    failed = e != nil
                    done.signal()
                }
            }
        case .app(let path):
            ws.openApplication(at: URL(fileURLWithPath: path), configuration: cfg) { app, e in
                launched = app
                failed = e != nil || app == nil
                done.signal()
            }
        case .folder(let path):
            // Finder, never the folder's default handler: a folder only ever shows in Finder.
            guard let finder = ws.urlForApplication(withBundleIdentifier: "com.apple.finder") else { return "open_failed" }
            ws.open([URL(fileURLWithPath: path, isDirectory: true)], withApplicationAt: finder, configuration: cfg) { _, e in
                failed = e != nil
                done.signal()
            }
        }
        if done.wait(timeout: .now() + 5) == .timedOut { return "open_timeout" }
        if failed { return "open_failed" }
        // Workspace completion can precede focus. Do not report a successful
        // Drive handoff while the next keyboard shortcut would hit the old app.
        if activate, let launched {
            let deadline = ContinuousClock.now + .seconds(2)
            while !launched.isActive && !launched.isTerminated && ContinuousClock.now < deadline {
                usleep(20_000)
            }
            guard launched.isActive else { return "open_not_active" }
        }
        return nil
    }

    /// Set by the session. Missing capture identity must never select a default browser.
    public var targetBrowser: () -> URL? = { nil }
    public var defaultHandler: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }

    /// With a target app, `open` may only bring that app forward.
    func isTargetApp(_ path: String) -> Bool {
        guard let t = targetApp?.lowercased() else { return true }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let running = Apps.find(t)?.bundleURL, ApplicationNames.sameBundle(running, url) { return true }
        if url.deletingPathExtension().lastPathComponent.lowercased() == t { return true }
        return Bundle(url: url)?.bundleIdentifier?.lowercased() == t
    }

    /// `open "name"`: no input events. Dry-run resolves and reports only.
    /// Background opens without bringing anything forward; drive brings it
    /// forward. A session with a target app opens only that app. Drive
    /// reports only the opened app's display name for verification.
    func open(_ name: String) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        // execute() refuses this first in Guide; kept here too so no path opens an app.
        if mode == .guide { return fail(Self.guideRefusal) }
        let target: OpenTarget
        do {
            if let url = try OpenTarget.linkURL(name) {
                var browser: URL?
                if targetApp != nil {
                    guard url.scheme?.lowercased() != "mailto", let app = targetBrowser() else {
                        return fail("off_target_app")
                    }
                    browser = app
                }
                target = .link(url: url, browser: browser)
            } else {
                guard let resolved = resolveOpen(name) else { return fail("open_not_found") }
                target = resolved
            }
        } catch let error as OpenTarget.LinkError {
            return fail(error.rawValue)
        } catch {
            return fail("open_invalid_url")
        }
        let kind: String
        switch target {
        case .link(let url, _):
            kind = url.scheme?.lowercased() == "mailto" ? "draft" : "url"
        case .app(let path):
            kind = "app"
            if !isTargetApp(path) { return fail("off_target_app") }
        case .folder:
            kind = "folder"
            if targetApp != nil { return fail("off_target_app") }
        }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["open": kind])
        }
        let t = clock.now()
        if let err = performOpen(target, mode == .drive) { return fail(err) }
        // Background opens without bringing the app forward, so nothing says
        // where the next keys go: a `press cmd+l` straight after `open
        // "Safari"` came back as no_target_app, or went to the app used before.
        // The app just opened is now the one that receives pointless commands
        // (keys, typing) until a click names another.
        if mode == .background, held.isEmpty {
            switch target {
            case .app(let path):
                if let pid = runningPID(path) { lastPID = pid }
            case .link(let url, let browser):
                // A following key must not go to the app used before the link.
                lastPID = (browser ?? defaultHandler(url)).flatMap { runningPID($0.path) }
            case .folder: break
            }
        }
        var opened: pid_t?
        if mode == .drive {
            switch target {
            case .app(let path): opened = runningPID(path)
            case .link(let url, let browser): opened = (browser ?? defaultHandler(url)).flatMap { runningPID($0.path) }
            case .folder:
                opened = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder").flatMap { runningPID($0.path) }
            }
        }
        if mode == .drive, case .app(let path) = target {
            // Already running behind another app: the workspace call returns
            // and AppKit may still call it active from before. Wait for the
            // focus itself; while Accessibility names no app at all, the
            // frontmost app counts after `focusSilence`.
            guard let pid = runningPID(path) else { return fail("open_not_active") }
            let start = clock.now()
            var answered = false
            while true {
                let focused = liveFrontPID()
                if focused == pid { break }
                if focused != nil { answered = true }
                let waited = clock.now() - start
                if !answered, waited >= focusSilence, frontmostPID() == pid { break }
                guard waited < 2 else { return fail("open_not_active") }
                usleep(20_000)
            }
        }
        var observed = ["open": kind]
        if mode == .drive, case .app(let path) = target, let pid = runningPID(path),
           let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleURL,
           ApplicationNames.sameBundle(bundle, URL(fileURLWithPath: path)) {
            observed["opened_app"] = app.localizedName
        }
        var out = ExecOutcome(ok: true, via: "workspace", postedAt: t, observed: observed)
        out.openedPID = opened
        return out
    }

    // MARK: - copy X Y W H

    /// Largest picture accepted for the clipboard (a full 1280 px frame as PNG is well under this).
    public static let maxClipboardPNG = 12 * 1024 * 1024

    /// Puts PNG data on the general pasteboard. Replaceable in tests.
    public var writeClipboard: (Data) -> Bool = { png in
        guard NSImage(data: png) != nil else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setData(png, forType: .png)
    }

    /// `copy X Y W H`: the picture the brain sent with the command goes to the
    /// clipboard. No input events. Dry-run reports only; Guide refuses.
    public func copyPicture(_ png: Data?) -> ExecOutcome {
        func fail(_ why: String) -> ExecOutcome { ExecOutcome(ok: false, error: why, via: "none") }
        if mode == .guide { return fail(Self.guideRefusal) }
        guard let png, !png.isEmpty, png.count <= Self.maxClipboardPNG,
              png.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return fail("bad_command: copy came without a picture") }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: ["copied": "picture"])
        }
        let t = clock.now()
        guard writeClipboard(png) else { return fail("copy_failed") }
        return ExecOutcome(ok: true, via: "clipboard", postedAt: t, observed: ["copied": "picture"])
    }

    /// The running process for an app bundle path. Replaceable in tests.
    public var runningPID: (String) -> pid_t? = { path in
        let url = URL(fileURLWithPath: path).standardizedFileURL
        // Resolve symlinks only for candidates with the same bundle ID.
        let apps = NSWorkspace.shared.runningApplications
        if let exact = apps.first(where: { $0.bundleURL?.standardizedFileURL.path == url.path }) {
            return exact.processIdentifier
        }
        guard let id = Bundle(url: url)?.bundleIdentifier else { return nil }
        return apps.first { app in
            guard app.bundleIdentifier == id, let bundle = app.bundleURL else { return false }
            return ApplicationNames.sameBundle(bundle, url)
        }?.processIdentifier
    }

    // MARK: element commands (press #N, type #N "...", focus #N)

    /// Act on an element of an `ax.elements` table. Refuses an element that
    /// is not in the target app (`off_target_element`) and one whose role,
    /// name or frame changed since the table was sent (`stale_target`).
    /// Dry-run only re-reads it. Otherwise the AX action comes first; when the
    /// element has none, the command falls back to a click or typed keys at
    /// the element (the same path, and checks, as pixel commands).
    /// `axOnly` (the brain's fast safety path): never fall back to a click or
    /// typed keys at the element's centre when AX focus or press fails;
    /// refuse with `ax_focus_failed` instead, so the brain checks the line
    /// the normal way before it is sent again.
    public func executeElement(_ cmd: Command, node: AXNode, expected: ElementSnapshot, mapping: Mapping?,
                               axOnly: Bool = false) -> ExecOutcome {
        injected.begin()
        defer { injected.end() }
        let selection = selectedAll
        selectedAll = nil
        func fail(_ why: String, _ detail: String? = nil) -> ExecOutcome {
            ExecOutcome(ok: false, error: why, via: "none", observed: detail.map { ["detail": $0] } ?? [:])
        }
        if mode == .guide && !cmd.isGuideSafe { return fail(Self.guideRefusal) }
        guard targetApp != nil || frontElements else { return fail("no_target_app") }
        guard let pid = elementPID(expected) else {
            return targetApp != nil ? fail("no_target_app") : fail("stale_target", "front_changed")
        }
        guard expected.pid == pid, node.pid == pid else { return fail("off_target_element") }
        let now = ElementReader.snapshot(node)
        if let why = ElementCheck.changed(expected, now) { return fail("stale_target", why) }
        guard let now else { return fail("stale_target", "element gone") }
        let center = now.center.map { CGPoint(x: $0.x, y: $0.y) }
        if cmd.isShow {
            // Re-read and checked like any element line; then only shown.
            var out = ExecOutcome(ok: true, via: "overlay", postedAt: clock.now(), observed: node.summary, cursor: center)
            if now.frame.count == 4 { out.area = CGRect(x: now.frame[0], y: now.frame[1], width: now.frame[2], height: now.frame[3]) }
            return out
        }
        if case .focusElement = cmd {} else if !now.enabled { return fail("element_disabled") }
        if mode == .dryRun {
            return ExecOutcome(ok: true, via: "dry-run", postedAt: clock.now(), observed: node.summary, cursor: center)
        }
        if !held.isEmpty && lastPID != pid {
            releaseAll()
            return fail("target_changed")
        }
        lastPID = pid
        let app = AXNode.application(pid: pid)
        let t = clock.now()

        func focus() -> Bool {
            node.set(kAXFocusedAttribute, kCFBooleanTrue)
        }
        // The pixel path at the element's centre, for elements without the AX action.
        func atCenter(_ c: Command) -> ExecOutcome {
            if axOnly { return Self.axFocusFailed }
            guard let p = center, let m = mapping, let shot = m.toShot(Double(p.x), Double(p.y)) else {
                return fail("no_frame_mapping")
            }
            switch c {
            case .click: return execute(.click(x: shot.x, y: shot.y, button: .left, count: 1), mapping: m)
            default: return execute(c, mapping: m)
            }
        }

        switch cmd {
        case .pressElement:
            if node.isText {
                guard approachGuard?() != false, screenGuard?() != false else { return fail("stale_target") }
                if focus() { return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: node.summary, cursor: center) }
            } else if node.actions.contains(kAXPressAction) {
                guard approachGuard?() != false, screenGuard?() != false else { return fail("stale_target") }
                if node.perform(kAXPressAction) {
                    return ExecOutcome(ok: true, via: "ax-press", postedAt: t, observed: node.summary, cursor: center)
                }
            }
            return atCenter(.click(x: 0, y: 0, button: .left, count: 1))
        case .focusElement:
            guard approachGuard?() != false, screenGuard?() != false else { return fail("stale_target") }
            if focus() { return ExecOutcome(ok: true, via: "ax-focus", postedAt: t, observed: node.summary, cursor: center) }
            return atCenter(.click(x: 0, y: 0, button: .left, count: 1))
        case .typeElement(_, let text):
            if let selection {
                var out = replaceSelection(selection, text: text, pid: pid, requested: node, planned: [])
                if out.ok { out.cursor = center }
                return out
            }
            guard node.isText, !node.isSecure, let process = boundTarget() ?? ProcessIdentity.of(pid),
                  process.pid == pid, targetAlive(process),
                  let window = node.attr(kAXWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID()
            else { return fail("stale_target") }
            func matchesFocus() -> Bool {
                guard targetAlive(process), mode != .drive || frontmostPID() == pid,
                      let current = app.focused, CFEqual(current.element, node.element),
                      current.pid == pid, current.role == expected.role, !current.isSecure, current.enabled,
                      let owner = current.attr(kAXWindowAttribute), CFEqual(owner, window),
                      let active = app.attr(kAXFocusedWindowAttribute), CFEqual(active, window) else { return false }
                return screenGuard?() != false
            }
            var out = typeIntoElement(text, pid: pid, mapping: mapping, focus: focus, axOnly: axOnly,
                                      matchesFocus: matchesFocus,
                                      axInsert: { self.axType(text, field: AXTextField(node), planned: [], matchesFocus: matchesFocus) },
                                      clickCenter: { atCenter(.click(x: 0, y: 0, button: .left, count: 1)) })
            if out.ok { out.cursor = center }
            return out
        default:
            return fail("bad_command: not an element command")
        }
    }

    /// The fast path can retry only a failed focus, before any text write.
    static let axFocusFailed = ExecOutcome(ok: false, error: "ax_focus_failed", via: "none",
                                           observed: ["detail": "the field refused AX focus; nothing was clicked or typed"])

    func typeIntoElement(_ text: String, pid: pid_t, mapping: Mapping?, focus: () -> Bool, axOnly: Bool = false,
                         matchesFocus: @escaping () -> Bool, axInsert: () -> ExecOutcome?, clickCenter: () -> ExecOutcome) -> ExecOutcome {
        guard screenGuard?() != false else { return ExecOutcome(ok: false, error: "stale_target", via: "none") }
        if !focus() || (mode == .drive && frontmostPID() != pid) {
            if axOnly { return Self.axFocusFailed }
            let c = clickCenter()
            guard c.ok else { return c }
            if mode == .drive && !waitFrontmost(pid) {
                return ExecOutcome(ok: false, error: "off_target_element", via: "none",
                                   observed: ["detail": "target app is not frontmost; keys would reach another app"])
            }
        }
        let stale = ExecOutcome(ok: false, error: "stale_target", via: "none")
        guard matchesFocus() else { return stale }
        if let out = axInsert() { return out }
        // The pid alone cannot distinguish editors in the same window.
        return execute(.type(text: text), mapping: mapping, recipient: (pid, matchesFocus))
    }

    func waitFrontmost(_ pid: pid_t) -> Bool {
        let deadline = Date().addingTimeInterval(frontmostWait)
        while true {
            if frontmostPID() == pid { return true }
            if !(Date() < deadline) { return false }  // `<` only: see #1167
            usleep(20_000)
        }
    }

    // MARK: - Stop

    /// Release every held key and button. Returns the names released
    /// (for `computer.input.nack.released`).
    @discardableResult
    public func releaseAll() -> [String] {
        selectedAll = nil
        let names = held.names
        guard !names.isEmpty else { return [] }
        // Esc twice, a takeover, a closed connection or a crash: the button
        // goes back to where it went down before it is let go.
        let evs = EventPlanner.releaseAll(&held, at: pressedAt.map { (x: Double($0.x), y: Double($0.y)) })
        pressedAt = nil
        switch mode {
        case .dryRun, .guide: break
        case .drive:
            // Private Drive posted keys to the shared app: release them there.
            let keys: PostTarget = keyPID.map { .process($0) } ?? .system
            for e in evs { try? poster.post(e, to: Self.isKey(e) ? keys : .system) }
        case .background:
            if let pid = lastPID { for e in evs { try? poster.post(e, to: .process(pid)) } }
        }
        return names
    }
}
