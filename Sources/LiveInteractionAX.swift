import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FreefallClient

/// A single foreground request for a caller-verified running instance.
/// The caller must separately verify that the expected window took focus.
@MainActor enum LiveWindowActivation {
  static func request(_ app: NSRunningApplication) -> Bool {
    guard !Task.isCancelled, !app.isTerminated, app != .current,
          app.activationPolicy != .prohibited, !IsSecureEventInputEnabled() else { return false }
    if app.isActive && NSWorkspace.shared.frontmostApplication == app { return true }
    if NSApp.isActive && NSWorkspace.shared.frontmostApplication == .current {
      NSApp.yieldActivation(to: app)
      return app.activate(from: .current, options: [])
    }
    // After closing a dashboard the caller is often no longer frontmost.
    // Ask the target PID directly. Never issue a second activation, launch
    // an application or create a replacement window on an uncertain result.
    if AXIsProcessTrusted() {
      let root = AXNode.application(pid: app.processIdentifier)
      AXUIElementSetMessagingTimeout(root.element, 0.18)
      if root.isSettable(kAXFrontmostAttribute) {
        guard !app.isTerminated, !Task.isCancelled else { return false }
        return root.set(kAXFrontmostAttribute, kCFBooleanTrue)
      }
    }
    return app.activate(options: [])
  }
}

extension LiveInteraction {
  convenience init() { self.init(port: LiveAXConversationPort()) }

  /// Restore only temporary in-app flags recorded for the same process
  /// instances. This never prompts for or changes macOS privacy permissions.
  static func prepareAccessibility() {
    guard AXIsProcessTrusted(), SecureFieldMask.manualStateFile == nil else { return }
    let root = LiveFiles.root
    let file = root.appending(path: "manual-accessibility.json")
    do {
      try LiveFiles.prepare(root)
      if FileManager.default.fileExists(atPath: file.path) {
        _ = try LiveFiles.read(file, limit: 32_768)
      }
    } catch { return } // No durable recovery location. Leave app flags alone.
    SecureFieldMask.manualStateFile = file
    SecureFieldMask.restoreAfterCrash()
  }

  static func restoreAccessibility() {
    LiveConversationTree.released()
    guard AXIsProcessTrusted(), SecureFieldMask.manualStateFile != nil else { return }
    SecureFieldMask.restoreManualAccessibility()
  }
}

/// All system interaction stays behind this boundary. Reads run off the main
/// actor, while synchronous, single-shot writes recheck focus at dispatch.
@MainActor private final class LiveAXConversationPort: LiveConversationPort {
  typealias Scene = LiveConversationScene
  private typealias Failure = LiveInteractionFailure
  private var bound: NSRunningApplication?
  private var intendedWindow: LiveControlRef?
  private var requestedTree: pid_t?
  private var access = LiveConversationTree()

  private func resolve(_ bundleID: String) throws -> NSRunningApplication {
    guard AXIsProcessTrusted() else { throw Failure.permission }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
      .filter { !$0.isTerminated && $0 != .current && $0.bundleIdentifier == bundleID }
    guard apps.count <= 1 else { throw Failure.ambiguous }
    guard let app = apps.first else { throw Failure.unavailable }
    return app
  }

  func requestTree(_ bundleID: String) throws {
    try requestTree(resolve(bundleID))
  }

  private func requestTree(_ app: NSRunningApplication) throws {
    guard !Task.isCancelled, !IsSecureEventInputEnabled() else { throw Failure.unauthorized }
    LiveInteraction.prepareAccessibility()
    guard SecureFieldMask.manualStateFile != nil else { return }
    // Reuse Freefall's Chromium detection and process-instance ledger.
    // Never force a tree on an unrelated or unsupported application.
    SecureFieldMask.enableManualAccessibility(pid: app.processIdentifier)
    requestedTree = app.processIdentifier
    access.remember(LiveControlRef(raw: app))
  }

  func activate(_ bundleID: String) async throws {
    bound = nil
    intendedWindow = nil
    let app = try resolve(bundleID)
    guard !Task.isCancelled, !IsSecureEventInputEnabled() else { throw Failure.unauthorized }
    let root = AXNode.application(pid: app.processIdentifier)
    AXUIElementSetMessagingTimeout(root.element, 0.18)
    guard let main = root.attr(kAXMainWindowAttribute), CFGetTypeID(main) == AXUIElementGetTypeID()
      else { throw Failure.mainWindow }
    let window = AXNode(main as! AXUIElement)
    AXUIElementSetMessagingTimeout(window.element, 0.18)
    guard window.pid == app.processIdentifier, window.role == "AXWindow",
          (window.attr(kAXMinimizedAttribute) as? Bool) != true else { throw Failure.mainWindow }
    guard (window.attr("AXModal") as? Bool) != true, (window.attr("AXSheets") as? [Any] ?? []).isEmpty
      else { throw Failure.dialog }
    var handoff = LiveWindowHandoff(expected: LiveControlRef(raw: main))
    _ = LiveWindowActivation.request(app)
    let until = ContinuousClock.now + .milliseconds(1750)
    for delay in [0, 14, 24, 40, 60, 80, 110, 150, 180, 220, 260, 280, 310] {
      if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
      guard !app.isTerminated, !Task.isCancelled, !IsSecureEventInputEnabled() else { throw Failure.unauthorized }
      let active = app.isActive
      let front = NSWorkspace.shared.frontmostApplication == app
      let focused = active && front ? root.attr(kAXFocusedWindowAttribute).map { LiveControlRef(raw: $0) } : nil
      if try handoff.ready(active: active, frontmost: front, window: focused) {
        guard let current = root.attr(kAXMainWindowAttribute), CFEqual(current, main) else { throw Failure.windowChanged }
        bound = app
        intendedWindow = handoff.expected
        return
      }
      if ContinuousClock.now >= until { break }
    }
    throw handoff.failure
  }

  func read(_ bundleID: String, foreground: Bool) async throws -> Scene {
    let app = try resolve(bundleID)
    if foreground {
      guard app.isActive, NSWorkspace.shared.frontmostApplication == app,
            !IsSecureEventInputEnabled() else { throw Failure.foreground }
      // An approved recovery observes the outstanding ticket directly,
      // without reopening the project or repeating a submission.
      if access.needsRequest(LiveControlRef(raw: app)) { try requestTree(app) }
    }
    let pid = app.processIdentifier
    let warming = requestedTree == pid
    requestedTree = nil
    let job = Task.detached(priority: .userInitiated) {
      var snapshot = try LiveWindowReader.capture(pid: pid, foreground: foreground)
      if warming {
        // The first AX read can precede the web area's initial publication.
        // Wait only while its navigation landmark is absent, without acting.
        for delay in [50, 120, 260] {
          guard !snapshot.hasNavigation, snapshot.blocker == nil else { break }
          try await Task.sleep(for: .milliseconds(delay))
          let updated = try LiveWindowReader.capture(pid: pid, foreground: foreground)
          guard updated.window == snapshot.window else { throw Failure.windowChanged }
          snapshot = updated
        }
      }
      return snapshot
    }
    let scene = try await withTaskCancellationHandler(operation: {
      try await job.value
    }, onCancel: { job.cancel() })
    guard !app.isTerminated, !Task.isCancelled else { throw Failure.unavailable }
    if foreground {
      guard app.isActive, NSWorkspace.shared.frontmostApplication == app else { throw Failure.foreground }
      if let intendedWindow {
        self.intendedWindow = nil
        guard app == bound, scene.window == intendedWindow else { throw Failure.windowChanged }
      }
    }
    return scene
  }

  private func current(_ scene: Scene) throws -> NSRunningApplication {
    guard AXIsProcessTrusted(), !Task.isCancelled, !IsSecureEventInputEnabled(),
          NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
          NSEvent.pressedMouseButtons == 0 else { throw Failure.unauthorized }
    guard let app = bound, !app.isTerminated, app.processIdentifier == scene.pid, app.isActive,
          NSWorkspace.shared.frontmostApplication == app, let window = scene.window.ax else { throw Failure.foreground }
    let root = AXNode.application(pid: scene.pid)
    AXUIElementSetMessagingTimeout(root.element, 0.12)
    guard let active = root.attr(kAXFocusedWindowAttribute), CFEqual(active, window) else { throw Failure.windowChanged }
    let w = AXNode(window)
    guard (w.attr("AXModal") as? Bool) != true, (w.attr("AXSheets") as? [Any] ?? []).isEmpty else {
      throw Failure.dialog
    }
    return app
  }

  private func checked(_ index: Int, in scene: Scene) throws -> AXNode {
    guard let raw = scene.nodes[index].ref.ax else { throw Failure.controlIdentity }
    let node = AXNode(raw)
    AXUIElementSetMessagingTimeout(raw, 0.25)
    guard node.pid == scene.pid, node.role == scene.nodes[index].role, !node.isSecure
      else { throw Failure.controlIdentity }
    guard scene.nodes[index].enabled,
          DirectInsertion.isEnabled(raw, role: scene.nodes[index].role)
    else { throw node.isText ? Failure.editorDisabled : Failure.controlDisabled }
    guard let parent = scene.nodes[index].parent else { throw Failure.controlParent }
    let reportedParent = node.attr(kAXParentAttribute)
    let reportedWindow = node.attr(kAXWindowAttribute) ?? node.attr(kAXTopLevelUIElementAttribute)
    if let reportedWindow, !CFEqual(reportedWindow, scene.window.raw) { throw Failure.controlWindow }
    if reportedWindow == nil || reportedParent.map({ !CFEqual($0, scene.nodes[parent].ref.raw) }) != false {
      // Some native controls omit AXWindow or report an ancestor as
      // AXParent. Require a fresh, unique link on every downward edge of
      // the original path. Never substitute a matching label or sibling.
      var child = index
      var foundParent = reportedParent == nil
      while let i = scene.nodes[child].parent {
        guard let element = scene.nodes[i].ref.ax else { throw Failure.controlParent }
        let ancestor = AXNode(element)
        guard ancestor.pid == scene.pid, ancestor.role == scene.nodes[i].role,
              ancestor.children.filter({ CFEqual($0.element, scene.nodes[child].ref.raw) }).count == 1
          else { throw Failure.controlParent }
        if let reportedParent, CFEqual(reportedParent, element) { foundParent = true }
        child = i
      }
      guard foundParent else { throw Failure.controlParent }
      guard scene.nodes[child].ref == scene.window else { throw Failure.controlWindow }
    }
    return node
  }

  private func button(_ index: Int, in scene: Scene, allowReturn: Bool = false) throws
    -> (control: AXNode, press: Bool) {
    let node = try checked(index, in: scene)
    // AXNode.actions also returns [] on an IPC error. A failed query cannot
    // establish that a button lacks AXPress and must never authorize a key.
    var names: CFArray?
    let status = AXUIElementCopyActionNames(node.element, &names)
    let actions: [String]
    if status == .success, let list = names as? [String] {
      actions = list
    } else if allowReturn && (status == .actionUnsupported || status == .notImplemented || status == .noValue) {
      // This provider explicitly offers no button actions. A transient
      // IPC failure or disabled Accessibility access must still block.
      actions = []
    } else { throw Failure.controlNoPress }
    let press = actions.contains(kAXPressAction)
    guard press || allowReturn else { throw Failure.controlNoPress }
    guard LiveWindowReader.label(node.title, node.label, node.string(kAXHelpAttribute)) == scene.nodes[index].name
      else { throw Failure.controlLabel }
    guard let frame = node.frame else { throw Failure.controlFrame }
    guard frame.width > 1, frame.height > 1 else { throw Failure.controlSize }
    guard let win = scene.window.ax, let bounds = AXNode(win).frame else { throw Failure.windowBounds }
    guard bounds.intersects(frame) else { throw Failure.controlOffscreen }
    return (node, press)
  }

  private func editor(_ index: Int, in scene: Scene, exact: String) throws -> AXNode {
    let field = try checked(index, in: scene)
    let root = AXNode.application(pid: scene.pid)
    AXUIElementSetMessagingTimeout(root.element, 0.12)
    guard field.isText, let focused = root.focused, CFEqual(focused.element, field.element)
      else { throw Failure.editorFocus }
    guard let value = LiveWindowReader.value(field), value.utf16.elementsEqual(exact.utf16) ||
        (exact.isEmpty && scene.verifiedMarker(index) == value)
      else { throw Failure.editorChanged }
    return field
  }

  /// Move only over an actual visible control in this window. A keyboard
  /// submission has no physical click and deliberately supplies no point.
  func approach(_ index: Int, in scene: Scene, for action: LiveInteraction.Action,
                authorized: () -> Bool) async throws -> CGPoint? {
    guard authorized(), !Task.isCancelled else { throw Failure.unauthorized }
    let app = try current(scene)
    let node: AXNode
    if action == .field {
      node = try checked(index, in: scene)
      guard node.isText else { throw Failure.controlIdentity }
    } else {
      let chat = action == .sending && scene.nodes[index].richChat &&
        DirectInsertion.chatEditor(app.bundleIdentifier ?? "")
      let target = try button(index, in: scene, allowReturn: chat)
      guard target.press else { return nil }
      node = target.control
    }
    guard let frame = node.frame, let win = scene.window.ax, let bounds = AXNode(win).frame else {
      throw Failure.controlFrame
    }
    let visible = bounds.intersection(frame)
    guard !visible.isNull, visible.width > 1, visible.height > 1 else { throw Failure.controlOffscreen }
    let point = CGPoint(x: visible.midX, y: visible.midY)
    try hitTest(point, at: index, in: scene)
    try await LivePointer.approach(point) {
      authorized() && app.isActive && !app.isTerminated && NSWorkspace.shared.frontmostApplication == app
    }
    return point
  }

  private func hitTest(_ point: CGPoint, at index: Int, in scene: Scene) throws {
    _ = try current(scene)
    let control = try checked(index, in: scene)
    guard control.frame?.contains(point) == true, point.x.isFinite, point.y.isFinite else {
      throw Failure.controlOffscreen
    }
    var raw: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &raw) == .success,
          var hit = raw else { throw Failure.controlOffscreen }
    for _ in 0..<16 {
      if CFEqual(hit, control.element) { return }
      let node = AXNode(hit)
      guard node.pid == scene.pid, !node.isSecure, node.role != "AXWindow",
            !["AXButton", "AXLink", "AXTextArea", "AXTextField", "AXMenu", "AXDialog"].contains(node.role),
            let parent = node.attr(kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID()
      else { break }
      hit = parent as! AXUIElement
    }
    throw Failure.controlOffscreen
  }

  func confirmPoint(_ point: CGPoint, at index: Int, in scene: Scene) throws {
    try hitTest(point, at: index, in: scene)
    guard LivePointer.isAt(point) else { throw CancellationError() }
  }

  func press(_ index: Int, in scene: Scene) throws {
    let control = try button(index, in: scene).control
    _ = try current(scene)
    guard control.perform(kAXPressAction) else { throw Failure.navigationPress }
  }

  func focus(_ index: Int, in scene: Scene) throws {
    let field = try checked(index, in: scene)
    _ = try current(scene)
    guard field.isText, let value = LiveWindowReader.value(field),
          value == "" || scene.verifiedMarker(index) == value else { throw Failure.editorChanged }
    guard field.set(kAXFocusedAttribute, kCFBooleanTrue) else { throw Failure.editorFocus }
  }

  func type(_ text: String, at index: Int, in scene: Scene, authorized: @escaping () -> Bool) async throws {
    let app = try current(scene)
    let field = try editor(index, in: scene, exact: "")
    guard authorized(), !Task.isCancelled else { throw Failure.unauthorized }
    let result = await DirectInsertion.deliver(text, to: app, boundField: field.element,
                                             emptyLineMarker: scene.verifiedMarker(index), permit: authorized)
    switch result {
    case .inserted: return
    case .focusChanged: throw Failure.editorChanged
    case .secure: throw Failure.approval
    case .noCaret: throw Failure.editorFocus
    default: throw Failure.insertion
    }
  }

  func clearProbe(field: Int, in scene: Scene, exact: String) throws {
    guard exact.hasPrefix("Sidekick input check "), !exact.isEmpty else { throw Failure.invalid }
    _ = try current(scene)
    let node = try editor(field, in: scene, exact: exact)
    if node.isSettable(kAXSelectedTextRangeAttribute) && node.isSettable(kAXSelectedTextAttribute) {
      var span = CFRange(location: 0, length: exact.utf16.count)
      guard let range = AXValueCreate(.cfRange, &span),
            node.set(kAXSelectedTextRangeAttribute, range),
            node.string(kAXSelectedTextAttribute)?.utf16.elementsEqual(exact.utf16) == true else {
        throw Failure.insertion
      }
      _ = try current(scene)
      let verified = try editor(field, in: scene, exact: exact)
      guard verified.set(kAXSelectedTextAttribute, "" as CFString) else { throw Failure.insertion }
    } else if node.isSettable(kAXValueAttribute) {
      _ = try current(scene)
      let verified = try editor(field, in: scene, exact: exact)
      guard verified.set(kAXValueAttribute, "" as CFString) else { throw Failure.insertion }
    } else { throw Failure.insertion }
  }

  func submit(_ buttonIndex: Int, field: Int, in scene: Scene, exact: String, authorized: () -> Bool) throws {
    guard authorized(), !Task.isCancelled else { throw Failure.unauthorized }
    guard !exact.isEmpty, scene.isSendControl(buttonIndex), !scene.isBusy, scene.blocker == nil,
          scene.focused == scene.nodes[field].ref,
          scene.nodes[field].value?.utf16.elementsEqual(exact.utf16) == true else { throw Failure.lostFocus }
    try scene.requireNoAttachments()
    let app = try current(scene)
    let chat = scene.nodes[buttonIndex].richChat && scene.nodes[field].richChat &&
      scene.nodes[field].role == "AXTextArea" && DirectInsertion.chatEditor(app.bundleIdentifier ?? "")
    let (control, press) = try button(buttonIndex, in: scene, allowReturn: chat)
    let input = try editor(field, in: scene, exact: exact)
    _ = try current(scene)
    // Select one route before any event. A failed or uncertain press never
    // falls through to Return. Both paths share the driver's durable intent.
    if press {
      guard DirectInsertion.confirmsLiveDraft(exact, field: input.element) else { throw Failure.editorChanged }
      guard authorized(), !Task.isCancelled, app.isActive, !IsSecureEventInputEnabled(),
            NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
            NSEvent.pressedMouseButtons == 0,
            control.perform(kAXPressAction) else { throw Failure.delivery }
      return
    }
    guard chat, let window = scene.window.ax else { throw Failure.controlNoPress }
    try DirectInsertion.submitChatReturn(exact, to: app, window: window, field: input.element,
                                         authorized: authorized)
  }
}

/// Read only the selected window. Nested web pages, password controls and
/// their descendants are excluded. Fail closed on partial or stale trees.
enum LiveWindowReader {
  typealias Scene = LiveConversationScene
  typealias Failure = LiveInteractionFailure
  static func label(_ title: String?, _ description: String?, _ help: String?) -> String {
    for name in [title, description, help] {
      if let name, !name.isEmpty { return String(name.prefix(512)) }
    }
    return ""
  }

  /// Inspect only a suspected placeholder. Require a collapsed selection at
  /// zero and an empty character lookup, or two explicit zero-length ranges.
  /// A failed lookup alone is never evidence that the editor is empty.
  private static func rangeEvidence(_ field: AXNode, length: Int) -> Scene.RangeEvidence {
    guard length > 0, length <= 512 else { return .unavailable }
    func zero(_ value: CFTypeRef?) -> Bool {
      guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return false }
      let range = value as! AXValue
      var result = CFRange()
      return AXValueGetType(range) == .cfRange && AXValueGetValue(range, .cfRange, &result) &&
        result.location == 0 && result.length == 0
    }
    if let span = field.textSpan(at: 0, length: length) {
      guard span.isEmpty else { return .containsText }
    } else {
      var first: CFTypeRef?
      guard zero(field.attr(kAXVisibleCharacterRangeAttribute)),
            AXUIElementCopyParameterizedAttributeValue(field.element, kAXRangeForLineParameterizedAttribute as CFString,
              NSNumber(value: 0), &first) == .success, zero(first) else { return .unavailable }
    }
    guard zero(field.attr(kAXSelectedTextRangeAttribute)) else { return .unavailable }
    return .emptyAtStart
  }

  static func value(_ field: AXNode) -> String? {
    let raw = field.attr(kAXValueAttribute)
    let text = (raw as? String) ?? (raw as? NSAttributedString)?.string
    guard raw == nil || text != nil else { return nil }
    let count = field.attr(kAXNumberOfCharactersAttribute) as? Int
    guard let text, !text.isEmpty else {
      return Scene.editorValue(text, count: count, placeholder: nil)
    }
    let placeholder = field.string(kAXPlaceholderValueAttribute)
    let knownLabel = Scene.composerLabel(text)
    guard text == placeholder || knownLabel || Scene.presentationOnly(text) else { return text }
    let proof = rangeEvidence(field, length: text.utf16.count)
    guard proof != .containsText else { return text }
    // Some web views include the synthetic last line in their character
    // count. A real line break is returned by AXStringForRange and is kept.
    if Scene.presentationOnly(text), proof == .emptyAtStart, count == text.utf16.count,
       Scene.composerLabel(placeholder ?? field.label) { return "" }
    // A rich editor can expose the prompt as a label instead of a separate
    // AXPlaceholderValue. A known phrase by itself must never erase a draft.
    if (placeholder ?? "").isEmpty, knownLabel, count == 0 || count == nil {
      if count == 0, ["Do anything", "Do anything…", "Do anything..."].contains(text) { return "" }
      if proof == .emptyAtStart, field.label == text || field.title == text { return "" }
    }
    return Scene.editorValue(text, count: count, placeholder: placeholder, evidence: proof)
  }

  static func capture(pid: pid_t, foreground: Bool) throws -> Scene {
    let deadline = ContinuousClock.now + .seconds(4)
    let root = AXNode.application(pid: pid)
    AXUIElementSetMessagingTimeout(root.element, 0.12)
    let windowAttribute = foreground ? kAXFocusedWindowAttribute : kAXMainWindowAttribute
    guard let raw = root.attr(windowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else {
      throw Failure.unavailable
    }
    let window = AXNode(raw as! AXUIElement)
    AXUIElementSetMessagingTimeout(window.element, 0.12)
    guard window.role == "AXWindow", window.pid == pid, (window.attr("AXModal") as? Bool) != true,
          (window.attr("AXSheets") as? [Any] ?? []).isEmpty else { throw Failure.dialog }
    let focused = root.focused.map { LiveControlRef(raw: $0.element) }
    let richChat = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
      .map { ["com.openai.codex", "com.openai.chat"].contains($0.lowercased()) } == true
    // One IPC round trip per node for structural data, no field contents.
    let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                      kAXEnabledAttribute, kAXSelectedAttribute, kAXExpandedAttribute, kAXChildrenAttribute,
                      kAXRoleDescriptionAttribute, kAXARIACurrentAttribute, kAXElementBusyAttribute,
                      kAXHiddenAttribute] as CFArray
    var nodes = [Scene.Node]()
    var queue: [(AXNode, Int?, Int, Bool)] = [(window, nil, 0, false)]
    var characters = 0
    var webRootSeen = false
    while let (node, parent, depth, insideWeb) = queue.popLast() {
      guard !Task.isCancelled else { throw Failure.unauthorized }
      guard nodes.count < 4000, depth < 64, ContinuousClock.now < deadline else { throw Failure.tooLarge }
      AXUIElementSetMessagingTimeout(node.element, 0.12)
      var rawValues: CFArray?
      guard AXUIElementCopyMultipleAttributeValues(node.element, attributes, [], &rawValues) == .success,
            let a = rawValues as? [Any], a.count == CFArrayGetCount(attributes),
            let role = a[0] as? String else { throw Failure.unavailable }
      let subrole = a[1] as? String ?? ""
      if (a[11] as? Bool) == true || (insideWeb && role == "AXWebArea") { continue }
      if role == "AXWebArea" {
        guard !webRootSeen else { throw Failure.ambiguous }
        webRootSeen = true
      }
      guard !AXSearch.isSecure(role: role, subrole: subrole) else { throw Failure.approval }
      var item = Scene.Node(ref: LiveControlRef(raw: node.element), parent: parent, role: role)
      item.richChat = richChat
      item.subrole = subrole
      item.name = label(a[2] as? String, a[3] as? String, nil)
      item.enabled = (a[4] as? Bool) ?? true
      item.selected = (a[5] as? Bool) == true || (a[9] as? Bool) == true ||
        ["page", "location", "true"].contains((a[9] as? String)?.lowercased() ?? "")
      item.busy = (a[10] as? Bool) == true
      item.expanded = a[6] as? Bool
      item.roleDescription = a[8] as? String ?? ""
      if role == "AXStaticText" {
        if let text = node.value { item.value = String(text.suffix(8192)) }
      } else if role == "AXTextArea" || role == "AXTextField" {
        item.placeholder = String((node.string("AXPlaceholderValue") ?? "").prefix(160))
        // A draft needs only a nonempty signal unless this is the focused
        // composer whose exact value must be verified before dispatch.
        if let content = value(node) {
          if richChat, role == "AXTextArea" { item.checkTicket = LiveDeliveryCheck.ticket(in: content) }
          item.unverifiedPlaceholder = !content.isEmpty &&
            (content.utf16.elementsEqual(item.placeholder.utf16) || Scene.composerLabel(content))
          item.presentationMarker = Scene.presentationOnly(content)
          if richChat, item.presentationMarker {
            if let count = node.attr(kAXNumberOfCharactersAttribute) as? Int {
              item.markerCount = count == 0 ? .zero : count == content.utf16.count ? .matched : .inconsistent
            }
            if let raw = node.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
              let range = raw as! AXValue
              var selection = CFRange()
              if AXValueGetType(range) == .cfRange, AXValueGetValue(range, .cfRange, &selection) {
                item.markerCaret = selection.length != 0 ? .other : selection.location == 0 ? .start :
                  selection.location == content.utf16.count ? .end : .other
              }
            }
            if role == "AXTextArea", item.markerCount == .matched { item.emptyLineMarker = content }
          }
          item.value = item.emptyLineMarker ?? (item.ref == focused ? String(content.prefix(6001)) : (content.isEmpty ? "" : "…"))
        }
      } else if item.action && item.name.isEmpty {
        item.name = label(nil, nil, node.string(kAXHelpAttribute))
      }
      characters += item.name.utf16.count + (item.value?.utf16.count ?? 0)
      guard characters < 1_000_000 else { throw Failure.tooLarge }
      let index = nodes.count
      nodes.append(item)
      if ["AXStaticText", "AXTextField", "AXTextArea", "AXImage", "AXSearchField"].contains(role) { continue }
      if let children = a[7] as? [AXUIElement] {
        guard children.count <= 4000 - nodes.count - queue.count else { throw Failure.tooLarge }
        queue.append(contentsOf: children.reversed().map { (AXNode($0), Optional(index), depth + 1, insideWeb || role == "AXWebArea") })
      }
    }
    guard let stillCurrent = root.attr(windowAttribute), CFEqual(raw, stillCurrent) else { throw Failure.windowChanged }
    return Scene(pid: pid, window: LiveControlRef(raw: raw), nodes: nodes, focused: focused)
  }
}
