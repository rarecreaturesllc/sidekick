#if DEBUG
import AppKit
import FreefallClient

/// Manual review only. No input method, planner, hotkeys or event taps.
@MainActor final class EditorCheck: NSObject, NSApplicationDelegate {
  static let id = "org.sidekick.testing.EditorCheck"
  static private(set) var enabled = false
  static func start() {
    enabled = true
    let app = NSApplication.shared
    let delegate = EditorCheck()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
  }

  private enum Target: Int, CaseIterable {
    case safari, textEdit
    var name: String { self == .safari ? "Safari" : "TextEdit" }
    var id: String { "com.apple." + name }
    var path: String { (self == .safari ? "/Applications/" : "/System/Applications/") + name + ".app" }
  }

  static func instance(_ id: String) -> NSRunningApplication? {
    guard let target = Target.allCases.first(where: { $0.id == id }) else { return nil }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: id)
    guard apps.count == 1, let app = apps.first, app.activationPolicy == .regular, !app.isTerminated,
      app.bundleURL?.resolvingSymlinksInPath().path == URL(fileURLWithPath: target.path).resolvingSymlinksInPath().path
    else { return nil }
    return app
  }

  private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 430, height: 156),
                             styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
  private let status = NSTextField(wrappingLabelWithString: "")
  private let native = LiveNative()
  private let guardrail = LiveGuard()
  private var busy = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    panel.title = "Sidekick Editor Check"
    panel.hidesOnDeactivate = false
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    for target in Target.allCases {
      for probe in [false, true] {
        let button = NSButton(title: (probe ? "Probe " : "Open ") + target.name, target: self,
          action: probe ? #selector(inspect(_:)) : #selector(open(_:)))
        button.tag = target.rawValue
        button.frame = NSRect(x: 12 + target.rawValue * 204, y: probe ? 78 : 114, width: 202, height: 32)
        panel.contentView?.addSubview(button)
      }
    }
    status.frame = NSRect(x: 20, y: 6, width: 390, height: 66)
    panel.contentView?.addSubview(status)
    report("Ready. Open only activates an existing process.")
    panel.center()
    panel.orderFrontRegardless()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  private func report(_ result: String) {
    let front = Target.allCases.first { $0.id == NSWorkspace.shared.frontmostApplication?.bundleIdentifier }?.name ?? "other"
    let value = "\(result)\nForeground \(front) · AX \(AXIsProcessTrusted())\nScreen \(CGPreflightScreenCaptureAccess()) · Input monitoring \(CGPreflightListenEventAccess())"
    status.stringValue = value
    status.setAccessibilityLabel(value)
  }

  @objc private func open(_ sender: NSButton) {
    guard !busy, let t = Target(rawValue: sender.tag) else { return }
    let command = "Open " + t.name
    guard case .actions(let actions) = LiveRouter.route(command), actions == [.openApp(t.name)],
      let app = Self.instance(t.id) else { report("Blocked · route or running identity mismatch"); return }
    busy = true
    Task {
      defer { busy = false }
      let result = await native.execute(actions[0]) { [self] bundle in
        return panel.isVisible && bundle == t.id && Self.instance(t.id) == app && guardrail.desktopAvailable &&
          AXIsProcessTrusted() && CGPreflightScreenCaptureAccess() && CGPreflightListenEventAccess()
      }
      report("\(command) · \(result.status.rawValue)")
    }
  }

  @objc private func inspect(_ sender: NSButton) {
    guard !busy, let t = Target(rawValue: sender.tag) else { return }
    guard let app = Self.instance(t.id), NSWorkspace.shared.frontmostApplication == app else {
      report("Blocked · \(t.name) must be foreground")
      return
    }
    guard AXIsProcessTrusted(), guardrail.desktopAvailable else { report("Probe blocked · no AX or secure input"); return }
    busy = true
    Task {
      defer { busy = false }
      let ok = try? await LiveNative.background {
        typealias Window = LiveNative.Target
        let root = Window.bounded(.application(pid: app.processIdentifier))
        guard let window = Window.focusedWindow(of: root),
              let field = Window.child(root, kAXFocusedUIElementAttribute) else { return false }
        // Supply a dummy fingerprint. No document, title, label, URL or editor text reads.
        let target = Window(app: app, id: t.id, root: root, window: window, focus: field, document: 0)
        try target.check(field: true, sameDocument: false)
        guard field.role == kAXTextAreaRole, !field.isSecure, field.enabled,
              LiveNative.selection(field) == NSRange(location: 0, length: 0),
              (field.attr(kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue == 0 else { return false }
        try target.check(field: true, sameDocument: false)
        return true
      }
      report(ok == true && NSWorkspace.shared.frontmostApplication == app
             ? "Verified empty text area · no write" : "Empty text area unconfirmed · no write")
    }
  }
}
#endif
