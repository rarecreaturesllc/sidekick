import AppKit
import ApplicationServices

/// The app that receives keyboard input: the frontmost app's process.
/// Keys and text from the planner are bound to the app that was in front
/// when their frame was taken (`ClientSession.keyProblem`).
public struct FrontApp: Equatable, Sendable {
    public var pid: pid_t
    public var bundle: String?
    public var name: String?

    public init(pid: pid_t, bundle: String?, name: String? = nil) {
        self.pid = pid
        self.bundle = bundle
        self.name = name
    }

    /// The frontmost app now (nil when there is none).
    public static func current() -> FrontApp? {
        NSWorkspace.shared.frontmostApplication.map {
            FrontApp(pid: $0.processIdentifier, bundle: $0.bundleIdentifier, name: $0.localizedName)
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
    /// shows no sheet, or nil when the app has none or cannot say.
    public static func focusedWindow(pid: pid_t) -> (() -> Bool)? {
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
        func noSheet(_ window: AXUIElement) -> Bool {
            var raw: AnyObject?
            let read = AXUIElementCopyAttributeValue(window, kAXChildrenAttribute as CFString, &raw)
            let roles = (raw as? [AXUIElement])?.map { child -> String? in
                var role: AnyObject?
                AXUIElementSetMessagingTimeout(child, 0.1)
                guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role) == .success else { return nil }
                return role as? String
            }
            return clearOfSheets(read, roles: roles)
        }
        guard let window = focused(), noSheet(window) else { return nil }
        let held = WindowRef(window)
        return {
            guard let now = focused() else { return false }
            return CFEqual(now, held.window) && noSheet(now)
        }
    }
}

extension FrontApp {
    /// A window's children read back (`read`, and each child's role, nil
    /// when unreadable): true only when none is a sheet. A window that
    /// cannot be read, or a child whose role cannot be, counts as covered.
    static func clearOfSheets(_ read: AXError, roles: [String?]?) -> Bool {
        switch read {
        case .noValue: return true
        case .success:
            guard let roles else { return false }
            return roles.allSatisfy { $0 != nil && $0 != kAXSheetRole as String }
        default: return false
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
