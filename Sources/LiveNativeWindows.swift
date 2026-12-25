import AppKit
import FreefallClient

extension LiveNative {
  /// Ephemeral snapshot for one action. Never cache AX references between
  /// commands. A key event may intentionally change focus within this window.
  struct Target: @unchecked Sendable {
    let app: NSRunningApplication
    let id: String
    let root: AXNode
    let window: AXNode
    let focus: AXNode?
    let document: Int

    init(app: NSRunningApplication, id: String, root: AXNode, window: AXNode, focus: AXNode?, document: Int? = nil) {
      self.app = app
      self.id = id
      self.root = root
      self.window = window
      self.focus = focus
      self.document = document ?? Self.fingerprint(window)
    }

    /// Tabs can reuse the same AXWindow and the same text field. Retain only
    /// process-local fingerprints, never the title or document URL.
    static func fingerprint(_ window: AXNode) -> Int {
      var hash = Hasher()
      hash.combine(window.title)
      hash.combine(window.attr(kAXDocumentAttribute) as? AnyHashable)
      return hash.finalize()
    }

    static func child(_ node: AXNode, _ name: String) -> AXNode? {
      // A browser can time out once while its first window takes focus.
      // Repeat only this same read, never a write, activation, or shortcut.
      for _ in 0..<2 {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(node.element, name as CFString, &value)
        if result == .cannotComplete && !Task.isCancelled { continue }
        guard result == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return bounded(AXNode(value as! AXUIElement))
      }
      return nil
    }

    /// Read a role-first structural snapshot. Unsupported attributes stay
    /// in their original slots for each caller's own checks.
    static func roleAndValues(_ element: AXUIElement, _ attributes: CFArray) -> (String, [Any])? {
      var raw: CFArray?
      guard AXUIElementCopyMultipleAttributeValues(element, attributes, [], &raw) == .success,
        let values = raw as? [Any], values.count == CFArrayGetCount(attributes),
        let role = values.first as? String else { return nil }
      return (role, values)
    }

    static func bounded(_ node: AXNode) -> AXNode {
      AXUIElementSetMessagingTimeout(node.element, 0.08)
      return node
    }

    static func focusedWindow(_ pid: pid_t) -> AXNode? {
      focusedWindow(of: bounded(.application(pid: pid)))
    }

    /// Safari can briefly omit AXFocusedWindow after switching apps. A main
    /// window alone is never proof of focus. Require an independently focused
    /// element in the same active window, and reject sheets and secure input.
    static func focusedWindow(of root: AXNode) -> AXNode? {
      if let focused = child(root, kAXFocusedWindowAttribute) { return focused }
      let pid = root.pid
      guard pid > 0, !Task.isCancelled,
        let app = NSRunningApplication(processIdentifier: pid), app.isActive,
        let bundle = app.bundleIdentifier, LiveAppCatalog.browsers.contains(bundle),
        root.attr(kAXFrontmostAttribute) as? Bool == true,
        let main = child(root, kAXMainWindowAttribute), normal(main, pid: pid),
        let item = child(root, kAXFocusedUIElementAttribute),
        !item.isSecure, item.attr(kAXFocusedAttribute) as? Bool == true,
        let owner = child(item, kAXWindowAttribute), CFEqual(owner.element, main.element),
        child(root, kAXFocusedWindowAttribute).map({ CFEqual($0.element, main.element) }) != false
      else { return nil }
      return main
    }

    enum WindowState { case standard, blocked, unavailable }

    static func state(_ window: AXNode, pid: pid_t) -> WindowState {
      guard window.pid == pid else { return .blocked }
      let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXModalAttribute, kAXMinimizedAttribute, "AXSheets"] as CFArray
      for _ in 0..<2 {
        var raw: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(window.element, attributes, [], &raw)
        if status == .cannotComplete && !Task.isCancelled { continue }
        guard status == .success, let values = raw as? [Any], values.count == 5,
          let role = values[0] as? String, let subrole = values[1] as? String else { return .unavailable }
        guard role == kAXWindowRole, subrole == kAXStandardWindowSubrole,
          values[2] as? Bool != true, values[3] as? Bool != true,
          (values[4] as? [AXUIElement])?.isEmpty != false else { return .blocked }
        return .standard
      }
      return .unavailable
    }

    static func normal(_ window: AXNode, pid: pid_t) -> Bool {
      state(window, pid: pid) == .standard
    }

    /// Safari exposes WebKit controls through a different process. A foreign
    /// PID alone is never enough: require the exact page's renderer, a known
    /// browser, and a complete AX parent path into the active browser window.
    static func owns(appID: String, appPID: pid_t, controlPID: pid_t, webPID: pid_t?, sameWindow: Bool) -> Bool {
      guard sameWindow, appPID > 0, controlPID > 0 else { return false }
      return appPID == controlPID || (LiveAppCatalog.browsers.contains(appID) && webPID == controlPID)
    }

    func ownsFocus(_ node: AXNode, requireWindow: Bool) -> Bool {
      let pid = app.processIdentifier, controlPID = node.pid
      if controlPID == pid {
        if !requireWindow || CFEqual(node.element, window.element) { return true }
        if let owner = Self.child(node, kAXWindowAttribute) { return CFEqual(owner.element, window.element) }
      } else if !LiveAppCatalog.browsers.contains(id) || controlPID <= 0 { return false }
      var cursor: AXNode? = node
      var webPID: pid_t?
      for _ in 0..<48 {
        guard let element = cursor, !Task.isCancelled else { return false }
        if CFEqual(element.element, window.element) {
          return Self.owns(appID: id, appPID: pid, controlPID: controlPID, webPID: webPID, sameWindow: true)
        }
        let role = element.role
        if role == "AXWebArea" {
          guard webPID == nil else { return false }
          webPID = element.pid
        }
        if ["", "AXSheet", "AXDialog", "AXWindow", "AXSystemDialog"].contains(role) { return false }
        cursor = Self.child(element, kAXParentAttribute)
      }
      return false
    }

    func check(field: Bool = false, sameDocument: Bool = true) throws {
      try Task.checkCancellation()
      guard app.isActive, !app.isTerminated else { throw Failure.denied("The target app lost focus") }
      guard let now = Self.focusedWindow(of: root) else {
        throw Failure.waiting("The app didn’t report its focused window")
      }
      guard CFEqual(now.element, window.element) else { throw Failure.denied("A different window took focus") }
      switch Self.state(now, pid: app.processIdentifier) {
      case .standard: break
      case .unavailable: throw Failure.waiting("The focused window didn’t respond")
      case .blocked: throw Failure.denied("The window is minimized, nonstandard or showing a dialog")
      }
      guard !sameDocument || Self.fingerprint(now) == document else {
        throw Failure.denied("The active document changed")
      }
      let current = Self.child(root, kAXFocusedUIElementAttribute)
      guard current?.isSecure != true, current.map({ ownsFocus($0, requireWindow: field) }) != false
      else { throw Failure.denied("Protected or unrecognized focus") }
      if field {
        guard let focus, let current, CFEqual(focus.element, current.element)
        else { throw Failure.denied("Focus changed. Check the field") }
      }
    }

    /// The OS can briefly expose no focused window during activation. Only
    /// that missing read can be retried, never a different window or field.
    func ready(field: Bool = false, sameDocument: Bool = true) throws -> Bool {
      do {
        try check(field: field, sameDocument: sameDocument)
        return true
      } catch let failure as Failure where failure.pendingWindow {
        return false
      }
    }
  }

  /// Opaque, process-local proof of the target at dispatch.
  /// Never serialize its AX references or the document and selection fingerprints.
  struct Binding: @unchecked Sendable {
    let bundleID: String
    let pid: pid_t
    fileprivate let target: Target
    let selection: NSRange?
    let editorPage: AXNode?
    private let selectedText: Int?
    let initiallyEmpty: Bool
    private let selectedItem: Int?
    let selectedTab: Tab?

    fileprivate init(_ target: Target) throws {
      try target.check(field: target.focus != nil)
      self.target = target
      bundleID = target.id
      pid = target.app.processIdentifier
      editorPage = nil
      selection = target.focus.flatMap { LiveNative.selection($0) }
      selectedText = Self.textFingerprint(target.focus, range: selection)
      initiallyEmpty = Self.knownEmpty(target.focus, selection)
      selectedItem = target.id == LiveAppCatalog.finderID ? LiveNative.selectedFile(target)?.hashValue : nil
      selectedTab = LiveAppCatalog.browsers.contains(target.id) ? LiveNative.tabs(target.window)?.selected : nil
    }

    // Settings may be frontmost. Capture the original background editor
    // without activating it. The ordinary frontmost checks still run later.
    fileprivate init?(editor app: NSRunningApplication) {
      guard let id = app.bundleIdentifier, ["com.apple.Safari", "com.apple.TextEdit"].contains(id),
            !app.isTerminated, !Task.isCancelled else { return nil }
      let pid = app.processIdentifier
      let root = Target.bounded(.application(pid: pid))
      guard let window = Target.child(root, kAXFocusedWindowAttribute) ?? Target.child(root, kAXMainWindowAttribute),
            Target.normal(window, pid: pid), let field = Target.child(root, kAXFocusedUIElementAttribute),
            field.role == kAXTextAreaRole, let range = LiveNative.editorRange(field), range.length == 0,
            field.isSettable(kAXSelectedTextAttribute) else { return nil }
      let candidate = Target(app: app, id: id, root: root, window: window, focus: field)
      guard candidate.ownsFocus(field, requireWindow: true) else { return nil }
      if id == "com.apple.Safari" {
        guard let page = LiveNative.webOwner(field) else { return nil }
        editorPage = page
        selectedTab = LiveNative.tabs(window)?.selected
      } else {
        editorPage = nil
        selectedTab = nil
      }
      target = candidate
      bundleID = id
      self.pid = pid
      selection = range
      selectedText = nil
      initiallyEmpty = Self.knownEmpty(field, range)
      selectedItem = nil
    }

    private static func textFingerprint(_ field: AXNode?, range: NSRange?) -> Int? {
      guard let range, range.length > 0, let field, !field.isSecure else { return nil }
      return LiveNative.selectionFingerprint(field.attr(kAXSelectedTextAttribute) as? String, range)
    }

    private static func knownEmpty(_ field: AXNode?, _ range: NSRange?) -> Bool {
      guard range == NSRange(location: 0, length: 0), let field, !field.isSecure, field.isText else { return false }
      return field.attr(kAXNumberOfCharactersAttribute) as? Int == 0
    }

    /// Recheck the original proof at the first write without exposing selected text.
    func matchesSelection(_ field: AXNode, range: NSRange) -> Bool {
      guard let pinned = target.focus, CFEqual(pinned.element, field.element), selection == range else { return false }
      return LiveNative.matchesWriteProof(range, initiallyEmpty: initiallyEmpty,
        count: field.attr(kAXNumberOfCharactersAttribute) as? Int, selected: selectedText,
        current: Self.textFingerprint(field, range: range))
    }

    /// The same window of the same app. Focus and selection may differ.
    func sameWindow(as other: Binding) -> Bool {
      target.app == other.target.app && CFEqual(target.window.element, other.target.window.element)
    }

    fileprivate func matches(_ other: Target) -> Bool {
      guard other.id == bundleID, other.app == target.app, other.app.processIdentifier == pid,
        CFEqual(target.window.element, other.window.element),
        other.document == target.document,
        other.focus.flatMap({ LiveNative.selection($0) }) == selection,
        Self.textFingerprint(other.focus, range: selection) == selectedText else { return false }
      if bundleID == LiveAppCatalog.finderID, selectedItem != LiveNative.selectedFile(other)?.hashValue { return false }
      if let selectedTab, LiveNative.tabs(other.window)?.selected != selectedTab { return false }
      switch (target.focus, other.focus) {
      case (nil, nil): return true
      case let (first?, second?): return CFEqual(first.element, second.element)
      default: return false
      }
    }
  }

  func bindEditor(_ app: NSRunningApplication) async -> Binding? {
    try? await Self.background { Binding(editor: app) }
  }

  func bindFront() async -> Binding? {
    guard let t = try? await front(Run(allowed: { _ in true })) else { return nil }
    return try? await Self.background { try Binding(t) }
  }

  func isCurrent(_ binding: Binding) async -> Bool {
    let run = Run(allowed: { $0 == binding.bundleID }, binding: binding)
    return (try? await front(run)) != nil
  }

  func front(_ run: Run, waitForWindow: Bool = false) async throws -> Target {
    guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
      let id = app.bundleIdentifier else { throw Failure.denied("Check Accessibility and app focus") }
    try run.require(app)
    let pid = app.processIdentifier
    let binding = run.initialBinding
    var snapshot: Target?
    // A newly activated browser can announce its PID before creating a window.
    // Wait only for that transition. Never wait through a modal or a focus change.
    _ = try await Self.until(waitForWindow && binding == nil ? 900 : 0) {
      try run.require(app)
      snapshot = try await Self.background { () throws -> Target? in
        let root = Target.bounded(.application(pid: pid))
        guard let window = Target.focusedWindow(of: root) else { return nil }
        switch Target.state(window, pid: pid) {
        case .standard: break
        case .unavailable: return nil
        case .blocked: throw Failure.denied("Check the active window or dialog")
        }
        let focus = Target.child(root, kAXFocusedUIElementAttribute)
        let candidate = Target(app: app, id: id, root: root, window: window, focus: focus)
        guard focus?.isSecure != true, focus.map({ candidate.ownsFocus($0, requireWindow: false) }) != false
        else { throw Failure.denied("Protected or unrecognized focus") }
        if let binding, !binding.matches(candidate) { throw Failure.denied("The window or field changed") }
        return candidate
      }
      return snapshot != nil
    }
    guard let target = snapshot else { throw Failure.denied("Focus a standard window in the intended app") }
    try run.require(app)
    return target
  }

  func window(_ op: LiveAction.Window, _ run: Run) async throws {
    switch op {
    case .previousApp:
      guard let previous, !previous.isTerminated, !previous.isActive else {
        throw Failure.denied("No previous app in this session")
      }
      try run.require(previous, front: false)
      try run.willDispatch()
      guard previous.activate(options: []) else { throw Failure.uncertain("Couldn’t switch apps") }
      run.didDispatch()
      run.verified = try await Self.until(750) { previous.isActive && NSWorkspace.shared.frontmostApplication == previous }
      if !run.verified { throw Failure.uncertain("Previous app didn’t take focus") }
      return
    case .desktop: return try await showDesktop(run)
    case .showAllWindows: return try await missionControl([], run)
    default: break
    }

    let target = try await front(run)
    let w = target.window
    switch op {
    case .hide:
      try run.willDispatch()
      guard target.app.hide() else { throw Failure.uncertain("Couldn’t hide this app") }
      run.didDispatch()
      run.verified = try await Self.until(600) { target.app.isHidden }
    case .minimize, .fullScreen, .exitFullScreen:
      let attribute = op == .minimize ? kAXMinimizedAttribute : "AXFullScreen"
      let desired = op != .exitFullScreen
      let confirmed: @Sendable () throws -> Bool = {
        guard w.attr(attribute) as? Bool == desired else { return false }
        // Minimizing intentionally moves focus away from this window.
        if op == .minimize { return true }
        return try target.ready()
      }
      if try await Self.background(confirmed) {
        try run.require(target.app)
        run.verified = true
        return
      }
      guard try await Self.background({ w.isSettable(attribute) }) else {
        throw Failure.unsupported("This window doesn’t support that operation")
      }
      try await perform(on: target, run) { w.set(attribute, NSNumber(value: desired)) }
      run.verified = try await Self.until(950) {
        try await Self.background(confirmed)
      }
    case .newWindow, .previousWindow, .nextWindow:
      let creating = op == .newWindow
      if creating && !Self.browsers.contains(target.id) && ![Self.finderID, "com.apple.TextEdit"].contains(target.id) {
        throw Failure.unsupported("This app’s New Window command isn’t known")
      }
      let before = try await Self.background { target.root.windows.map { ElementID(element: $0.element) } }
      let flags: CGEventFlags = op == .previousWindow ? [.maskCommand, .maskShift] : .maskCommand
      try await shortcut(creating ? "n" : "`", flags, target, run)
      run.verified = try await changedWindow(target, before: before, creating: creating)
    case .closeWindow:
      guard let close = try await Self.background({ Target.child(w, kAXCloseButtonAttribute) }) else {
        throw Failure.unsupported("No close button in this window")
      }
      // Safari can time out answering the press while it closes several
      // tabs: only the window itself tells whether it closed.
      try await perform(on: target, run) { _ = close.perform(kAXPressAction); return true }
      let pid = target.app.processIdentifier
      let closed = try await Self.until(2000) {
        try await Self.background {
          Self.closed(exited: Self.exited(pid), listed: Self.listed(w, in: target.root), minimized: w.attr(kAXMinimizedAttribute) as? Bool)
        }
      }
      guard closed else {
        throw Failure.uncertain("The window is still open. It may be asking about unsaved changes")
      }
      run.verified = true
    case .left, .right, .center, .larger, .smaller, .maximize, .otherDisplay, .tile:
      try await place(op, target, run)
    case .desktop, .previousApp, .showAllWindows: break
    }
  }

  /// Whether the app still lists this window. Nil when it didn't answer:
  /// a failed read is never proof that a window is gone.
  nonisolated static func listed(_ window: AXNode, in root: AXNode) -> Bool? {
    var raw: CFTypeRef?
    switch AXUIElementCopyAttributeValue(root.element, kAXWindowsAttribute as CFString, &raw) {
    case .success: return (raw as? [AXUIElement])?.contains { CFEqual($0, window.element) }
    case .noValue: return false
    default: return nil
    }
  }

  /// The process is gone, and every window with it: some apps quit with their
  /// last one. An app that only fails to answer is still there.
  nonisolated static func exited(_ pid: pid_t) -> Bool { pid > 0 && kill(pid, 0) == -1 && errno == ESRCH }

  nonisolated static func closed(exited: Bool = false, listed: Bool?, minimized: Bool?) -> Bool {
    exited || (listed == false && minimized != true)
  }

  /// One on-screen window as the window server reports it (no titles).
  struct ScreenWindow {
    let pid: pid_t
    let layer: Int
    let alpha: Double
    let bounds: CGRect
  }

  nonisolated static func screenWindows() -> [ScreenWindow] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
    return (list as? [[String: Any]] ?? []).compactMap { info in
      guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, let layer = info[kCGWindowLayer as String] as? Int,
        let raw = info[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: raw)
      else { return nil }
      return ScreenWindow(pid: pid, layer: layer, alpha: info[kCGWindowAlpha as String] as? Double ?? 1, bounds: bounds)
    }
  }

  nonisolated static func displays() -> [CGRect] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
    guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).map(CGDisplayBounds)
  }

  /// How many ordinary windows (of `only`, or of any app but Sidekick) cover
  /// part of a display. Showing the desktop leaves a sliver of each at the edges.
  nonisolated static func covering(_ windows: [ScreenWindow], displays: [CGRect], only: pid_t? = nil,
                                 me: pid_t = getpid()) -> Int {
    windows.filter { window in
      window.layer == 0 && window.alpha > 0 && (only.map { $0 == window.pid } ?? (window.pid != me)) &&
        displays.contains {
          let part = $0.intersection(window.bounds)
          return !part.isNull && part.width > 48 && part.height > 48
        }
    }.count
  }

  /// The windows moved aside. A few can be made to stay on the desktop.
  nonisolated static func uncovered(before: Int, after: Int) -> Bool { after == 0 || after * 2 <= before }

  /// Show Desktop toggles, so it is sent only while a window covers the
  /// desktop, and never twice.
  private func showDesktop(_ run: Run) async throws {
    try run.require(nil)
    let before = Self.covering(Self.screenWindows(), displays: Self.displays())
    guard before > 0 else { run.verified = true; return }
    try await missionControl(["1"], run)
    guard try await Self.until(1500, test: {
      Self.uncovered(before: before, after: Self.covering(Self.screenWindows(), displays: Self.displays()))
    }) else {
      throw Failure.uncertain("I asked macOS to show the desktop, but windows still cover it")
    }
    run.verified = true
  }

  /// The system's own launcher (argument 1: Show Desktop). A posted F11 or
  /// Control-Up lacks the fn flag those shortcuts have, and either can be
  /// turned off or reassigned in System Settings.
  private func missionControl(_ arguments: [String], _ run: Run) async throws {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.exposelauncher"),
      url.resolvingSymlinksInPath().path.hasPrefix("/System/") else { throw Failure.unsupported("Mission Control isn’t available") }
    let config = NSWorkspace.OpenConfiguration()
    config.arguments = arguments
    config.activates = false
    config.addsToRecentItems = false
    config.createsNewApplicationInstance = true
    try run.require(nil)
    try run.willDispatch()
    // The launcher exits at once, which can read as a failed launch: its
    // effect on screen is the evidence, not this reply.
    _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
    run.didDispatch()
    try Task.checkCancellation()
  }

  // Window order can change on activation. Creation must add exactly
  // the newly focused window. A switch must keep the inventory unchanged.
  nonisolated static func windowChange<ID: Hashable>(_ from: ID, _ to: ID,
    before: [ID], after: [ID], creating: Bool) -> Bool {
    guard from != to, before.contains(from), after.contains(to),
      before.count <= 128, after.count == before.count + (creating ? 1 : 0) else { return false }
    let original = Set(before), current = Set(after)
    guard original.count == before.count, current.count == after.count else { return false }
    return creating ? !original.contains(to) && original.isSubset(of: current) : original == current
  }

  private func changedWindow(_ target: Target, before: [ElementID], creating: Bool) async throws -> Bool {
    try await Self.until(500) {
      try await Self.background {
        guard let w = Target.child(target.root, kAXFocusedWindowAttribute),
              !CFEqual(w.element, target.window.element),
              Target.normal(w, pid: target.app.processIdentifier) else { return false }
        let after = target.root.windows.map { ElementID(element: $0.element) }
        guard Self.windowChange(ElementID(element: target.window.element), ElementID(element: w.element),
                                before: before, after: after, creating: creating),
              let focused = Target.child(target.root, kAXFocusedWindowAttribute) else { return false }
        return target.app.isActive && CFEqual(w.element, focused.element)
      }
    }
  }

  func perform(on target: Target, _ run: Run, field: Bool = false,
    _ operation: @escaping @Sendable () throws -> Bool) async throws {
    try run.require(target.app)
    try run.willDispatch()
    let accepted = try await Self.background {
      try target.check(field: field)
      try Task.checkCancellation()
      InjectedInput.shared.begin()
      defer { InjectedInput.shared.end() }
      return try operation()
    }
    run.didDispatch()
    guard accepted else { throw Failure.uncertain("The app didn’t confirm this action") }
  }

  /// Convert AppKit's bottom-left coordinate system to the AX display space
  /// (top left of the primary display), including screens above or left of it.
  static func placement(_ op: LiveAction.Window, frame: CGRect, screens: [CGRect]) -> CGRect? {
    guard !screens.isEmpty, frame.width > 0, frame.height > 0 else { return nil }
    func area(_ screen: CGRect) -> CGFloat {
      let part = screen.intersection(frame)
      return part.isNull ? 0 : part.width * part.height
    }
    guard let index = screens.indices.max(by: { area(screens[$0]) < area(screens[$1]) }),
      area(screens[index]) > 0 else { return nil }
    let source = screens[index]
    var bounds = source
    var size = frame.size
    switch op {
    case .left, .tile: return source.divided(atDistance: floor(source.width / 2), from: .minXEdge).slice
    case .right: return source.divided(atDistance: floor(source.width / 2), from: .minXEdge).remainder
    case .maximize: return source
    case .otherDisplay:
      guard screens.count > 1 else { return nil }
      bounds = screens[(index + 1) % screens.count]
    case .larger:
      size = CGSize(width: max(240, size.width * 1.15), height: max(160, size.height * 1.15))
    case .smaller:
      // A minimum must never enlarge an already smaller window.
      size = CGSize(width: min(size.width, max(240, round(size.width * 0.85))),
                    height: min(size.height, max(160, round(size.height * 0.85))))
    case .center: break
    default: return nil
    }
    size.width = min(op == .smaller ? size.width : round(size.width), bounds.width)
    size.height = min(op == .smaller ? size.height : round(size.height), bounds.height)
    return CGRect(x: max(bounds.minX, floor(bounds.midX - size.width / 2)),
      y: max(bounds.minY, floor(bounds.midY - size.height / 2)),
      width: size.width, height: size.height)
  }

  private func place(_ op: LiveAction.Window, _ target: Target, _ run: Run) async throws {
    let screens = NSScreen.screens
    guard let primary = screens.first else { throw Failure.denied("No display available") }
    let visible = screens.map { screen -> CGRect in
      let b = screen.visibleFrame
      return CGRect(x: b.minX, y: primary.frame.maxY - b.maxY, width: b.width, height: b.height)
    }
    let w = target.window
    guard let frame = try await Self.background({ w.frame }),
      let destination = Self.placement(op, frame: frame, screens: visible)
    else { throw Failure.denied("Check this window and the available displays") }
    var pairs = [(w, destination)]
    if op == .tile {
      let others = try await Self.background {
        target.root.windows.filter {
          !CFEqual($0.element, w.element) && Target.normal($0, pid: target.app.processIdentifier)
        }
      }
      guard others.count == 1, let other = others.first,
        let right = Self.placement(.right, frame: frame, screens: visible)
      else { throw Failure.denied("Use two visible windows of this app for tiling") }
      pairs.append((other, right))
    }
    let plan = pairs
    guard try await Self.background({
      plan.allSatisfy { node, rect in
        node.attr("AXFullScreen") as? Bool != true && node.isSettable(kAXPositionAttribute)
          && (node.frame?.size == rect.size || node.isSettable(kAXSizeAttribute))
      }
    }) else { throw Failure.unsupported("This window can’t move or resize") }

    try await perform(on: target, run) {
      for (window, rect) in plan {
        try Task.checkCancellation()
        guard target.app.isActive, Target.normal(window, pid: target.app.processIdentifier) else { return false }
        var p = rect.origin, s = rect.size
        guard let position = AXValueCreate(.cgPoint, &p), let size = AXValueCreate(.cgSize, &s) else { return false }
        if window.frame?.origin != p && !window.set(kAXPositionAttribute, position) { return false }
        if window.frame?.size != s && !window.set(kAXSizeAttribute, size) { return false }
        // Resizing can make AppKit constrain the origin at a screen edge.
        if window.frame?.origin != p && !window.set(kAXPositionAttribute, position) { return false }
      }
      return true
    }
    run.verified = try await Self.until(350) {
      try await Self.background {
        plan.allSatisfy { node, rect in
          guard let observed = node.frame else { return false }
          return abs(observed.minX - rect.minX) <= 2 && abs(observed.minY - rect.minY) <= 2
            && abs(observed.width - rect.width) <= 2 && abs(observed.height - rect.height) <= 2
        }
      }
    }
    if !run.verified { throw Failure.uncertain("Window layout constrained by app or display") }
  }
}
