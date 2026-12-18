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

    /// The process Accessibility says has keyboard focus, asked with a short
    /// messaging timeout. nil when Accessibility cannot answer in time: the
    /// caller then goes by the frontmost app alone.
    public static func focusedPID() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(focused as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }
}

/// The app a request names ("close the Finder window"): destructive keys
/// from the planner post only while it is in front.
public struct RequestApp: Equatable, Sendable {
    public var name: String
    public var bundles: Set<String>

    public init(name: String, bundles: Set<String>) {
        self.name = name
        self.bundles = bundles
    }
}
