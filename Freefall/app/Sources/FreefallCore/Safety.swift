import Foundation

/// Monotonic session clock in seconds; starts at 0 on `session.create`.
public final class SessionClock: @unchecked Sendable {
    private let start: UInt64
    public init() { start = DispatchTime.now().uptimeNanoseconds }
    public init(startNanos: UInt64) { start = startNanos }
    public func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds &- start) / 1e9 }
    public func ms(since t: Double) -> Double { (now() - t) * 1000 }
    /// A host-time instant (mach_absolute_time ticks, as ScreenCaptureKit's
    /// displayTime) on this clock; nil before the clock started.
    public func at(hostTicks: UInt64) -> Double? {
        var tb = mach_timebase_info_data_t()
        guard mach_timebase_info(&tb) == 0, tb.denom != 0 else { return nil }
        guard let nanos = UInt64(exactly: (Double(hostTicks) * Double(tb.numer) / Double(tb.denom)).rounded()) else { return nil }
        return at(uptimeNanos: nanos)
    }
    /// An uptime instant in nanoseconds (DispatchTime's) on this clock; nil before the clock started.
    public func at(uptimeNanos: UInt64) -> Double? {
        uptimeNanos >= start ? Double(uptimeNanos - start) / 1e9 : nil
    }
}

/// Esc twice within `window` seconds stops everything. Pure logic.
public struct KillSwitch: Sendable {
    public var window: Double
    public private(set) var lastEscape: Double?
    public private(set) var reason: String?
    public var stopped: Bool { reason != nil }

    public init(window: Double = 1.0) { self.window = window }

    /// Feed an Esc key-down at time `t` (seconds). True if this one triggers the stop.
    public mutating func onEscape(at t: Double) -> Bool {
        if let last = lastEscape, t - last >= 0, t - last <= window {
            trigger("Esc pressed twice")
            lastEscape = nil
            return true
        }
        lastEscape = t
        return false
    }

    public mutating func trigger(_ why: String) { if reason == nil { reason = why } }
    public mutating func reset() {
        reason = nil
        lastEscape = nil
    }
}

/// What the listen-only tap saw, reduced to what the arbiter needs.
public struct ObservedInput: Equatable, Sendable {
    public enum Kind: String, Sendable { case keyDown, keyUp, flagsChanged, mouseDown, mouseUp, mouseMove, mouseDrag, scroll }
    public var kind: Kind
    public var keyCode: UInt16?
    /// kCGEventSourceUserData of the event; Freefall tags its own events.
    public var userData: Int64
    public var time: Double
    /// Pointer location (Quartz global points) for mouse events, when known.
    public var x: Double?
    public var y: Double?
    /// Modifier state after a `flagsChanged` event (device-independent
    /// modifier bits of its CGEventFlags), when known.
    public var flags: UInt64?

    public init(kind: Kind, keyCode: UInt16? = nil, userData: Int64 = 0, time: Double, x: Double? = nil, y: Double? = nil,
                flags: UInt64? = nil) {
        self.kind = kind
        self.keyCode = keyCode
        self.userData = userData
        self.time = time
        self.x = x
        self.y = y
        self.flags = flags
    }

    public var isOurs: Bool { userData == Freefall.eventTag }
}

/// Decides what user input means for a running agent (user priority rules).
///
/// - Agent-tagged events are ignored.
/// - Esc twice within 1 s: `.killAll` (NACK scope "escape").
/// - Any other user key or mouse button/scroll while commands are in flight:
///   `.interrupt` (NACK scope "user-input").
/// - A `flagsChanged` event whose modifier state equals the last known one
///   changes nothing and is ignored. Keyboard remappers such as
///   Karabiner-Elements post such untagged events when the frontmost app
///   changes (#371). A real modifier press or release changes the state and
///   interrupts like any other key.
/// - Plain mouse motion interrupts only past `moveThreshold` events inside
///   `moveWindow` seconds, so a bumped trackpad does not stop a task, and,
///   when `minTravel` is above 0, only once that motion covers `minTravel`
///   points in a straight line (the pointer tolerance, `PointerTolerance`).
public struct InputArbiter: Sendable {
    public enum Decision: Equatable, Sendable { case ignore, interrupt, killAll }

    public var killSwitch = KillSwitch()
    public var moveThreshold = 3
    public var moveWindow = 0.25
    /// Straight-line travel (points) from the oldest motion event inside the
    /// window to the newest one before motion counts; 0 = any distance.
    /// Without locations on the events the count alone decides.
    public var minTravel = 0.0
    private var moves: [(time: Double, x: Double?, y: Double?)] = []
    public private(set) var lastUserInput: Double?
    /// When the user last did something that counts as using the computer:
    /// any key or button press, modifier change, scroll or drag, and pointer
    /// motion that passes the motion rule above (so assistive drift does
    /// not count). Key and button releases do not count. Tracked whether or
    /// not the agent is busy; a yielding session waits for a pause from it.
    public private(set) var lastActivity: Double?
    private var activityMoves: [(time: Double, x: Double?, y: Double?)] = []
    /// Modifier state from the last untagged `flagsChanged` event that
    /// carried one; nothing held at start.
    public private(set) var lastFlags: UInt64 = 0

    public init() {}

    public init(tolerance: PointerTolerance) {
        apply(tolerance)
    }

    /// Use the motion rule of `t`. `.standard` is the rule above with its
    /// defaults (3 events in 0.25 s, any distance).
    public mutating func apply(_ t: PointerTolerance) {
        moveThreshold = t.moveThreshold
        moveWindow = t.moveWindow
        minTravel = t.minTravel
        moves.removeAll()
        activityMoves.removeAll()
    }

    /// Whether motion `e` passes the motion rule over `list` (updated).
    private func moved(_ e: ObservedInput, _ list: inout [(time: Double, x: Double?, y: Double?)]) -> Bool {
        list = list.filter { e.time - $0.time <= moveWindow } + [(e.time, e.x, e.y)]
        guard list.count >= moveThreshold else { return false }
        guard minTravel > 0, let a = list.first, let ax = a.x, let ay = a.y, let bx = e.x, let by = e.y else {
            return true
        }
        return hypot(bx - ax, by - ay) >= minTravel
    }

    public mutating func observe(_ e: ObservedInput, agentBusy: Bool) -> Decision {
        if e.isOurs { return .ignore }
        if e.kind == .flagsChanged, let f = e.flags {
            let unchanged = f == lastFlags
            lastFlags = f
            if unchanged { return .ignore }
        }
        switch e.kind {
        case .keyUp, .mouseUp: break
        case .mouseMove: if moved(e, &activityMoves) { lastActivity = e.time }
        default: lastActivity = e.time
        }
        if e.kind == .keyDown, e.keyCode == Keys.escapeKeyCode {
            lastUserInput = e.time
            if killSwitch.onEscape(at: e.time) { return .killAll }
            return agentBusy ? .interrupt : .ignore
        }
        lastUserInput = e.time
        guard agentBusy else { return .ignore }
        switch e.kind {
        case .keyDown, .mouseDown, .scroll, .mouseDrag, .flagsChanged:
            return .interrupt
        case .mouseMove:
            return moved(e, &moves) ? .interrupt : .ignore
        case .keyUp, .mouseUp:
            return .ignore
        }
    }

    public func idleFor(now: Double) -> Double { lastUserInput.map { now - $0 } ?? .infinity }
}

/// How much pointer motion counts as "you took control" (Settings > Safety).
/// Gamepad and assistive pointers (head pointers, joysticks, eye trackers)
/// drift and jitter by themselves, which Standard can read as a takeover.
///
/// - `standard` (default): 3 motion events within 0.25 s, any distance:
///   exactly the rule before this setting existed.
/// - `sensitive`: 2 motion events within 0.25 s.
/// - `assistive`: 3 motion events within 0.5 s that also travel at least
///   48 points in a straight line, so drift and jitter in place never stop a
///   task while a deliberate move (about 100 points a second or faster) does.
///
/// Only motion changes: a click, key, scroll or drag by the user interrupts
/// in every tolerance, and Esc twice always stops everything. Drive and
/// Dry-run use the chosen tolerance; Background keeps Standard
/// (`effective(for:)`).
public enum PointerTolerance: String, CaseIterable, Codable, Sendable {
    case sensitive, standard, assistive

    public var moveThreshold: Int { self == .sensitive ? 2 : 3 }
    public var moveWindow: Double { self == .assistive ? 0.5 : 0.25 }
    public var minTravel: Double { self == .assistive ? 48 : 0 }

    public var title: String {
        switch self {
        case .sensitive: return "Sensitive"
        case .standard: return "Standard"
        case .assistive: return "Assistive"
        }
    }

    public var note: String {
        switch self {
        case .sensitive: return "The smallest pointer move stops a task."
        case .standard: return "A short pointer move stops a task."
        case .assistive: return "For gamepad, head and other assistive pointers: drift is ignored, a deliberate move still stops a task."
        }
    }

    /// The tolerance takeover detection uses in `mode`: the chosen one in
    /// Drive and Dry-run, Standard in Background.
    public func effective(for mode: InputMode) -> PointerTolerance {
        mode == .background ? .standard : self
    }
}

/// Changes close to a pointer target invalidate it immediately. Older
/// commands also consider a wider margin around the target.
/// Which sample cells of a frame changed (FrameGate's grid), local only.
/// The bounding rectangle on the wire can join two distant small changes and
/// cover a target between them; the cells cannot.
public struct ChangeMask: Equatable, Sendable {
    public let cols: Int, rows: Int
    /// The frame size in pixels the cells divide.
    public let width: Int, height: Int
    public private(set) var bits: [UInt64]

    public init(cols: Int, rows: Int, width: Int, height: Int) {
        self.cols = max(1, cols); self.rows = max(1, rows)
        self.width = max(1, width); self.height = max(1, height)
        bits = Array(repeating: 0, count: (self.cols * self.rows + 63) / 64)
    }

    public mutating func set(col: Int, row: Int) {
        guard (0..<cols).contains(col), (0..<rows).contains(row) else { return }
        let i = row * cols + col
        bits[i / 64] |= 1 << UInt64(i % 64)
    }

    public func isSet(col: Int, row: Int) -> Bool {
        guard (0..<cols).contains(col), (0..<rows).contains(row) else { return false }
        let i = row * cols + col
        return bits[i / 64] & (1 << UInt64(i % 64)) != 0
    }

    /// The part of the frame that changed, 0 to 1.
    public var share: Double {
        Double(bits.reduce(0) { $0 + $1.nonzeroBitCount }) / Double(cols * rows)
    }

    /// Mark every cell overlapping the box (frame pixels, inclusive).
    public mutating func set(x0: Double, y0: Double, x1: Double, y1: Double) {
        guard let (c, r) = cells(x0: x0, y0: y0, x1: x1, y1: y1) else { return }
        for row in r { for col in c { set(col: col, row: row) } }
    }

    /// Add the cells of `other`; false when it divides another frame size.
    public mutating func add(_ other: ChangeMask) -> Bool {
        guard (cols, rows, width, height) == (other.cols, other.rows, other.width, other.height) else { return false }
        for i in bits.indices { bits[i] |= other.bits[i] }
        return true
    }

    /// The changed cells overlapping the box, and all cells overlapping it.
    public func count(x0: Double, y0: Double, x1: Double, y1: Double) -> (changed: Int, all: Int) {
        guard let (c, r) = cells(x0: x0, y0: y0, x1: x1, y1: y1) else { return (0, 0) }
        var changed = 0
        for row in r { for col in c where isSet(col: col, row: row) { changed += 1 } }
        return (changed, c.count * r.count)
    }

    private func cells(x0: Double, y0: Double, x1: Double, y1: Double) -> (ClosedRange<Int>, ClosedRange<Int>)? {
        guard [x0, y0, x1, y1].allSatisfy(\.isFinite) else { return nil }
        // Clamped before the conversion: a box can lie far off the frame.
        func cell(_ v: Double, _ size: Int, _ n: Int) -> Int {
            Int((min(max(v, -1), Double(size)) / (Double(size) / Double(n))).rounded(.down))
        }
        let c0 = max(0, cell(x0, width, cols)), c1 = min(cols - 1, cell(x1, width, cols))
        let r0 = max(0, cell(y0, height, rows)), r1 = min(rows - 1, cell(y1, height, rows))
        return c0 <= c1 && r0 <= r1 ? (c0...c1, r0...r1) : nil
    }

    /// Any changed cell overlapping the box (frame pixels, inclusive).
    public func any(x0: Double, y0: Double, x1: Double, y1: Double) -> Bool {
        let cw = Double(width) / Double(cols), rh = Double(height) / Double(rows)
        let c0 = max(0, Int((x0 / cw).rounded(.down))), c1 = min(cols - 1, Int((x1 / cw).rounded(.down)))
        let r0 = max(0, Int((y0 / rh).rounded(.down))), r1 = min(rows - 1, Int((y1 / rh).rounded(.down)))
        guard c0 <= c1, r0 <= r1 else { return false }
        for r in r0...r1 { for c in c0...c1 where isSet(col: c, row: r) { return true } }
        return false
    }
}

public struct FrameHistory: Sendable {
    public struct Entry: Equatable, Sendable {
        public var seq: UInt32
        public var ts: Double
        public var changedRect: [Int]?
        /// Local only: the changed cells inside `changedRect`. nil: use the rectangle.
        public var mask: ChangeMask? = nil
    }

    public var staleMs: Double
    public var capacity: Int
    public private(set) var entries: [Entry] = []

    public init(staleMs: Double = 1500, capacity: Int = 64) {
        self.staleMs = staleMs
        self.capacity = capacity
    }

    public mutating func record(seq: UInt32, ts: Double, changedRect: [Int]?, mask: ChangeMask? = nil) {
        // A mask is only evidence for the frame size it was measured on.
        let fits = changedRect.map { $0.count == 4 } ?? false
        entries.append(Entry(seq: seq, ts: ts, changedRect: changedRect, mask: fits ? mask : nil))
        let limit = max(0, capacity)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
    }

    public var latest: Entry? { entries.last }

    /// The smallest distance from the point at which a changed cell counts.
    /// Wider than the fresh 8 px rectangle margin: a cell test replaces a
    /// rectangle that covered the point, so it must not shrink the evidence
    /// to the point itself (a button's label can change a cell or two away).
    public static let cellMargin = 32.0

    /// True when the command written against `seq` should be dropped. `point`
    /// is the command's target in frame pixels; when given, only changes that
    /// touch a small box around it count.
    ///
    /// Known hole: a column of identical controls that shifted by exactly one
    /// row pitch looks unchanged near the point, so the click lands on the
    /// neighbour. The real fix is an Accessibility identity check at click
    /// time (later work); the bounding rectangle alone missed it too.
    public func isStale(seq: UInt32?, now: Double, point: (x: Int, y: Int)? = nil, radius: Int = 48) -> Bool {
        check(seq: seq, now: now, point: point, radius: radius).stale
    }

    /// `isStale`, and whether a later frame's rectangle covered the point
    /// (stale under the rectangle-only rule) but none of its changed cells
    /// came near it: the command passed only because of the cells.
    public func check(seq: UInt32?, now: Double, point: (x: Int, y: Int)? = nil,
                      radius: Int = 48) -> (stale: Bool, cellsPassed: Bool) {
        guard let seq else { return (false, false) }
        guard let index = entries.lastIndex(where: { $0.seq == seq }) else {
            return (point != nil && !entries.isEmpty, false) // evicted pointer evidence
        }
        let later = entries[(index + 1)...]
        guard !later.isEmpty else { return (false, false) }
        let old = (now - entries[index].ts) * 1000 > staleMs
        guard let p = point else { return (old, false) }
        let margin = Double(old ? radius : min(radius, 8))
        let cells = max(margin, Self.cellMargin)
        var passed = false
        for e in later {
            guard let r = e.changedRect else { return (true, false) }
            if r.isEmpty { continue }  // unchanged heartbeat
            guard r.count == 4, r[2] >= 0, r[3] >= 0 else { return (true, false) }
            let dx = Double(p.x) - Double(r[0]), dy = Double(p.y) - Double(r[1])
            // Never refuses more than the rectangle did: cells only decide inside it.
            guard dx >= -margin && dx <= Double(r[2]) + margin &&
                dy >= -margin && dy <= Double(r[3]) + margin else { continue }
            guard let mask = e.mask else { return (true, false) }
            if mask.any(x0: Double(p.x) - cells, y0: Double(p.y) - cells,
                        x1: Double(p.x) + cells, y1: Double(p.y) + cells) { return (true, false) }
            passed = true
        }
        return (false, passed)
    }
}
