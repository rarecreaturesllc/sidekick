import AppKit
import ApplicationServices
import FreefallCore

/// The app that receives keyboard input: the frontmost app's process.
/// Keys and text from the planner are bound to the app that was in front
/// when their frame was taken (`ClientSession.keyProblem`).
public struct FrontApp: Equatable, Sendable {
    public var pid: pid_t
    public var bundle: String?
    public var name: String?
    /// The process instance, so a reused pid never matches.
    public var process: ProcessIdentity?

    public init(pid: pid_t, bundle: String?, name: String? = nil, process: ProcessIdentity? = nil) {
        self.pid = pid
        self.bundle = bundle
        self.name = name
        self.process = process
    }

    /// The same running process, not a new one given its pid.
    func sameProcess(as other: FrontApp) -> Bool { pid == other.pid && process == other.process }

    /// The frontmost app now (nil when there is none).
    public static func current() -> FrontApp? {
        NSWorkspace.shared.frontmostApplication.map {
            FrontApp(pid: $0.processIdentifier, bundle: $0.bundleIdentifier, name: $0.localizedName,
                     process: ProcessIdentity.of($0.processIdentifier))
        }
    }

    /// The process Accessibility says has keyboard focus, or nil when it
    /// cannot say within `wait` seconds. No messaging timeout is set: one set
    /// on the system-wide element applies to every Accessibility call this
    /// process makes. The read runs on its own serial queue; while an earlier
    /// read has not come back the answer is nil at once. An answer is reused
    /// for 50 ms.
    public static func focusedPID(wait: Double = 0.1) -> pid_t? {
        FocusedApp.shared.read(wait: wait)
    }

    /// The app's focused window, read from the app's own element with a
    /// per-element timeout: a check that it is still the focused window and
    /// shows no sheet (nil when the app cannot say), or nil when the app has
    /// none or cannot say.
    public static func focusedWindow(pid: pid_t) -> (() -> Bool?)? { focusedWindow(pid: pid, sheet: false) }

    /// `sheet`: the window must show a sheet, then and at the check.
    static func focusedWindow(pid: pid_t, sheet: Bool) -> (() -> Bool?)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        func focused() -> AXUIElement? {
            var raw: AnyObject?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            let window = raw as! AXUIElement
            AXUIElementSetMessagingTimeout(window, 0.1)
            return window
        }
        // A sheet is a child of its window with the role AXSheet (there is no
        // "AXSheets" attribute); a dialog becomes the focused window itself.
        func noSheet(_ window: AXUIElement) -> Bool? {
            var raw: AnyObject?
            let read = AXUIElementCopyAttributeValue(window, kAXChildrenAttribute as CFString, &raw)
            var roles: [String?]?
            if let children = raw as? [AXUIElement] {
                roles = []
                for child in children {
                    var role: AnyObject?
                    AXUIElementSetMessagingTimeout(child, 0.1)
                    let known = AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success
                    roles?.append(known ? role as? String : nil)
                    // One wait at most for an app that stopped answering.
                    if !known { break }
                }
            }
            return clearOfSheets(read, roles: roles)
        }
        guard let window = focused(), noSheet(window) == !sheet else { return nil }
        let held = WindowRef(window)
        return {
            guard let now = focused() else { return nil }
            return CFEqual(now, held.window) ? noSheet(now).map { $0 == !sheet } : false
        }
    }
}

extension FrontApp {
    /// A window's children read back (`read`, and each child's role, nil
    /// when unreadable): true only when none is a sheet, nil for a window
    /// that cannot be read, or a child whose role cannot be.
    static func clearOfSheets(_ read: AXError, roles: [String?]?) -> Bool? {
        switch read {
        case .noValue: return true
        case .success:
            guard let roles else { return nil }
            if roles.contains(kAXSheetRole as String) { return false }
            return roles.contains(nil) ? nil : true
        default: return nil
        }
    }
}

/// Where keys and text go in the front app: its focused window and the
/// element with keyboard focus there, both read when a frame went out.
public struct KeyTarget {
    /// Quartz global points. `field` is nil when the element has no frame.
    public var window: CGRect
    public var field: CGRect?
    /// Why the keys would no longer land there (a code for diagnostics), or
    /// nil: the same window at the same place, with no sheet and no window
    /// newly over it, and the same element focused. Never on the main thread.
    public var problem: () -> String?

    public init(window: CGRect, field: CGRect?, problem: @escaping () -> String?) {
        self.window = window
        self.field = field
        self.problem = problem
    }

    /// Nil when the app cannot say, or its window is not on screen.
    public static func read(pid: pid_t) -> KeyTarget? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        func focused(_ name: String) -> AXUIElement? {
            guard case .value(let el) = SecureFieldMask.element(app, name) else { return nil }
            AXUIElementSetMessagingTimeout(el, 0.1)
            return el
        }
        func rect(_ el: AXUIElement) -> CGRect? {
            guard case .value(let r) = SecureFieldMask.frame(el), r.width > 0, r.height > 0 else { return nil }
            return r
        }
        guard let clear = FrontApp.focusedWindow(pid: pid),
              let window = focused(kAXFocusedWindowAttribute), let frame = rect(window),
              let element = focused(kAXFocusedUIElementAttribute),
              let shown = Shown.now(pid: pid, frame: frame) else { return nil }
        let held = WindowRef(element)
        return KeyTarget(window: frame, field: rect(element)) {
            guard clear() == true else { return "window_changed" }
            guard let now = Shown.now(pid: pid, frame: frame), now.id == shown.id else { return "window_moved" }
            guard now.over.isSubset(of: shown.over) else { return "window_covered" }
            guard let element = focused(kAXFocusedUIElementAttribute), CFEqual(element, held.window) else { return "focus_moved" }
            return nil
        }
    }

    /// The app's window at `frame` on screen, and the windows over it.
    struct Shown: Equatable {
        var id: Int
        var over: Set<Int>

        static func now(pid: pid_t, frame: CGRect) -> Shown? {
            let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            return find(info as? [[String: Any]] ?? [], pid: pid, frame: frame, excluding: getpid(), menuBars: SecureFieldMask.MenuBars.shared.current)
        }

        /// `windows`: CGWindowList order, front to back. Skipped, as in
        /// `SecureFieldMask.frontIsOnTop`: our own windows, invisible ones,
        /// menu bar items and system windows that never take the keyboard.
        static func find(_ windows: [[String: Any]], pid: pid_t, frame: CGRect, excluding own: pid_t, menuBars: [CGRect] = [],
                         path: (pid_t) -> String? = SecureFieldMask.processPath) -> Shown? {
            var over = Set<Int>()
            for w in windows {
                guard let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner != own,
                      let id = w[kCGWindowNumber as String] as? Int else { continue }
                if let alpha = w[kCGWindowAlpha as String] as? Double, alpha <= 0 { continue }
                guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
                let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
                guard r.width > 1, r.height > 1 else { continue }
                if owner == pid, abs(r.minX - frame.minX) <= 1, abs(r.minY - frame.minY) <= 1,
                   abs(r.width - frame.width) <= 1, abs(r.height - frame.height) <= 1 {
                    return Shown(id: id, over: over)
                }
                guard r.intersects(frame) else { continue }
                if SecureFieldMask.isSystemNonFocusOwner(name: w[kCGWindowOwnerName as String] as? String, pid: owner, path: path) { continue }
                if SecureFieldMask.isStatusItem(layer: w[kCGWindowLayer as String] as? Int, rect: r, menuBars: menuBars) { continue }
                over.insert(id)
            }
            return nil
        }
    }
}

/// An Accessibility window element kept for a later comparison.
private final class WindowRef: @unchecked Sendable {
    let window: AXUIElement
    init(_ window: AXUIElement) { self.window = window }
}

/// `FrontApp.focusedPID`: one system-wide read at a time, waited for briefly.
final class FocusedApp: @unchecked Sendable {
    static let shared = FocusedApp(read: FocusedApp.systemWide)
    static let reuse = 0.05

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "freefall.focused-app", qos: .userInitiated)
    private let readNow: () -> pid_t?
    private let now: () -> Double
    private var cached: (pid: pid_t?, at: Double)?
    private var pending = false

    init(read: @escaping () -> pid_t?, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        readNow = read
        self.now = now
    }

    func read(wait: Double) -> pid_t? {
        let t = now()
        lock.lock()
        if let c = cached, t >= c.at, t - c.at < Self.reuse {
            lock.unlock()
            return c.pid
        }
        guard !pending else {
            lock.unlock()
            return nil
        }
        pending = true
        lock.unlock()
        let answer = Answer()
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            let pid = readNow()
            lock.lock()
            pending = false
            cached = (pid, now())
            answer.pid = pid
            lock.unlock()
            done.signal()
        }
        guard done.wait(timeout: .now() + wait) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return answer.pid
    }

    private final class Answer: @unchecked Sendable { var pid: pid_t? }

    static func systemWide() -> pid_t? {
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString,
                                            &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(focused as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }
}

/// The apps a request names ("close the Finder window", "copy the title
/// from Safari and paste it in Notes"): destructive keys from the planner
/// post only while one of them is in front.
public struct RequestApp: Equatable, Sendable, CustomStringConvertible {
    /// Display names, for the log.
    public var name: String
    public var bundles: Set<String>
    /// Apps named but not running when the request came, by display name
    /// (`normalized`): a front app whose name matches is one of them.
    public var names: Set<String>

    public init(name: String, bundles: Set<String>, names: Set<String> = []) {
        self.name = name
        self.bundles = bundles
        self.names = names
    }

    public func accepts(_ front: FrontApp) -> Bool {
        if let bundle = front.bundle, bundles.contains(bundle) { return true }
        guard let name = front.name else { return false }
        return names.contains(Self.normalized(name))
    }

    public var description: String {
        "\(name) [" + (bundles.sorted() + names.sorted().map { "name:\($0)" }).joined(separator: ", ") + "]"
    }

    /// Lowercased words: letters, digits and apostrophes, single spaces.
    public static func normalized(_ text: String) -> String {
        text.lowercased().map { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" ? String($0) : " " }
            .joined().split(separator: " ").joined(separator: " ")
    }
}
