#if SIDEKICK_QA
import AppKit
import FreefallClient
import Security

extension LiveNative {
  private static let yappyID = "com.rarecreaturesllc.inputmethod.yap"

  // Authenticate the running guest, not merely the directory at its path.
  private static func yappy() -> NSRunningApplication? {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: yappyID)
    let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/yappy.app")
    guard apps.count == 1, let app = apps.first, !app.isTerminated,
          app.bundleURL?.resolvingSymlinksInPath().path == path.path else { return nil }
    let rule = "anchor apple generic and identifier \"\(yappyID)\" and certificate leaf[subject.OU] = \"KTV2G3Z883\""
    let attributes = [kSecGuestAttributePid as String: NSNumber(value: app.processIdentifier)] as CFDictionary
    var guest: SecCode?
    var requirement: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
          SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
          SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else { return nil }
    return app
  }

  private nonisolated static func dashboard(_ root: AXNode) -> AXNode? {
    guard let window = Target.focusedWindow(of: root), window.title == "yappy",
          Target.normal(window, pid: root.pid) else { return nil }
    return window
  }

  // Never inspect values, transcript text, editor nodes or menus in other apps.
  private nonisolated static func sampleButton(_ root: AXNode, label: String) -> AXNode? {
    let menu = label == "yappy"
    if menu && root.windows.contains(where: { $0.title == "yappy" }) { return nil }
    guard let container = menu ? Target.child(root, "AXExtrasMenuBar") : dashboard(root) else { return nil }
    var pending = container.children
    var found: AXNode?
    let deadline = ContinuousClock.now + .milliseconds(800)
    for _ in 0..<400 {
      guard let node = pending.popLast() else { return found }
      guard !Task.isCancelled, ContinuousClock.now < deadline, Target.bounded(node).pid == root.pid else { return nil }
      let role = node.role
      if role == (menu ? "AXMenuBarItem" : "AXButton") {
        guard node.title == label || node.label == label else { continue }
        guard found == nil, node.enabled, node.actions.contains(kAXPressAction),
              node.attr(kAXHiddenAttribute) as? Bool != true else { return nil }
        found = node
      } else if !menu && ["AXGroup", "AXScrollArea", "AXSplitGroup", "AXList"].contains(role) {
        pending.append(contentsOf: node.children)
      }
    }
    return nil
  }

  func yappySample(_ step: String, allowed: @escaping Permission) async -> LiveNativeResult {
    let run = Run(allowed: allowed, userActive: userActive)
    // Yappy resolves the destination asynchronously, without a field token.
    // Its overlay is shared with real transcripts. Never insert or discard.
    let labels = ["open": "yappy", "insertion": "Insertion", "try sample text": "Try sample text"]
    guard let label = labels[step], allowed(Self.yappyID), AXIsProcessTrusted(), let app = Self.yappy()
    else { return run.result(.denied, "Check the approved Yappy sample step and Accessibility.") }
    let root = Target.bounded(.application(pid: app.processIdentifier))
    do {
      let opening = step == "open"
      try run.require(app, front: !opening)
      let visible = try await Self.background { opening && root.windows.contains { $0.title == "yappy" } }
      if opening && visible {
        try run.require(app, front: false)
        try run.willDispatch()
        guard LiveWindowActivation.request(app) else { throw CancellationError() }
        run.didDispatch()
      } else {
        guard let button = try await Self.background({ Self.sampleButton(root, label: label) }),
              Self.yappy() == app,
              let fresh = try await Self.background({ Self.sampleButton(root, label: label) }),
              CFEqual(button.element, fresh.element) else { throw CancellationError() }
        try run.require(app, front: !opening)
        try run.willDispatch()
        guard fresh.perform(kAXPressAction) else { throw CancellationError() }
        run.didDispatch()
      }
      if step == "try sample text" {
        return run.result(.dispatched, "Pressed Try sample text. Check the sample panel.")
      }
      let verified = try await Self.until(1200) {
        try run.require(app, front: false)
        guard app.isActive, NSWorkspace.shared.frontmostApplication == app else { return false }
        return try await Self.background {
          Self.sampleButton(root, label: opening ? "Insertion" : "Try sample text") != nil
        }
      }
      return run.result(verified ? .verified : .uncertain, verified ? "Verified" : "Check Yappy before retrying.")
    } catch {
      return run.result(.denied, "Yappy or its control changed. Check the dashboard.")
    }
  }
}
#endif
