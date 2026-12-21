import AppKit
import Carbon.HIToolbox
import InputBridge

// Only physical Return during dictation can authorize submission.
// Native clients receive that key through IMK. Direct clients retain the
// exclusive hotkey and submit only after verifying the original field.
// Changing focus, editing the transcript or losing the source disarms it.
@MainActor final class ReturnKey {
  static let shared = ReturnKey()
  nonisolated static let setting = "submitOnReturn"
  private weak var session: Session?
  private weak var controller: YapController?
  private var target: NSRunningApplication?
  private var previous: TISInputSource?
  private var revision = 0
  private var connection: Task<Void, Never>?
  private var handling = false
  private var authorization: YapController.Publication?
  private var direct: DirectInsertion.Target?
  var usesNativeReturn: Bool { authorization != nil }

  func directTarget(for owner: Session) -> DirectInsertion.Target? {
    guard owner === session, owner.phase == .listening, !owner.liveMode,
      owner.returnArmed, !owner.hasEdits, !owner.keysUnavailable,
      UserDefaults.standard.bool(forKey: Self.setting), !IsSecureEventInputEnabled(),
      let target, target == NSWorkspace.shared.frontmostApplication, !NSApp.isActive
    else { return nil }
    return direct
  }
  var changed: () -> Void = {}

  // WebKit can dispatch a DOM Enter with keyCode 229 even when IMK consumes
  // the key. Keep the exclusive insert-only shortcut for web browsers.
  // Launch Services only looks up local HTTPS handlers. No URL is opened.
  private static let browsers = Set(
    NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.invalid")!)
      .compactMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() })

  static func supports(_ id: String) -> Bool {
    !id.isEmpty && id != Insertion.identifier && !YapIsSafari(id)
      && !id.hasPrefix("com.apple.Safari.WebApp") && !browsers.contains(id.lowercased())
  }

  static func isPlainReturn(_ key: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
    (key == kVK_Return || key == kVK_ANSI_KeypadEnter)
      && flags.intersection([.shift, .control, .option, .command]).isEmpty
  }

  // Decide which controls to draw on the first frame. Only a verified
  // connection below can actually release the insert-only Return shortcut.
  static var canPrepare: Bool {
    guard (Insertion.shared.ready || AXIsProcessTrusted()), UserDefaults.standard.bool(forKey: setting), !IsSecureEventInputEnabled(),
      !NSApp.isActive, let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    else { return false }
    return supports(id)
  }

  func start(_ session: Session) {
    let before = revision
    guard self.session == nil, UserDefaults.standard.bool(forKey: Self.setting),
      session.phase == .listening, !session.liveMode, !session.keysUnavailable,
      !IsSecureEventInputEnabled(), !NSApp.isActive,
      let app = NSWorkspace.shared.frontmostApplication,
      let id = app.bundleIdentifier, Self.supports(id), before == revision, session.phase == .listening
    else {
      if before == revision { session.returnPending = false }
      return
    }
    revision &+= 1
    let token = revision
    self.session = session
    target = app
    // Callbacks may stop and restart listening with the same Session and app.
    func eligible() -> Bool {
      !app.isTerminated && NSWorkspace.shared.frontmostApplication == app &&
        !NSApp.isActive && !IsSecureEventInputEnabled() && UserDefaults.standard.bool(forKey: Self.setting) &&
        !session.liveMode && !session.keysUnavailable && session.phase == .listening && !Task.isCancelled &&
        revision == token
    }
    func abort() { stop(ifCurrent: token) }
    func arm(_ field: DirectInsertion.Target) {
      guard eligible() else { abort(); return }
      direct = field
      session.returnPending = false
      session.returnArmed = true
      changed()
    }
    let native = Insertion.shared.ready
    let typed = DirectInsertion.typedEditor(id)
    guard eligible() else { abort(); return }
    // An Electron composer builds its accessibility tree only after listening starts.
    let waits = typed && !DirectInsertion.chatEditor(id)
    if !waits, !native || typed, let field = DirectInsertion.capture(app) { arm(field); return }
    if waits {
      connection = Task {
        let limit = ContinuousClock.now + .milliseconds(800)
        for delay in [0, 40, 60, 100, 200, 400] {
          try? await Task.sleep(for: .milliseconds(delay))
          guard eligible() else { abort(); return }
          // Wait off the main thread. Capture only once the app answers.
          let ready = await DirectInsertion.editorAnswers(pid: app.processIdentifier)
          guard eligible() else { abort(); return }
          if ready, let field = DirectInsertion.capture(app) { arm(field); return }
          if ContinuousClock.now >= limit { break }
        }
        connectNative()
      }
      return
    }
    connectNative()

    func connectNative() {
      guard native, revision == token else { abort(); return }
      let selected = Insertion.selected
      guard eligible() else { abort(); return }
      if !selected {
        guard let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let source = Insertion.source(),
          let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          CFEqual(current, original), !CFEqual(current, source), eligible()
        else { abort(); return }
        // stop() can run inside selection or even after a failed switch.
        previous = original
        guard TISSelectInputSource(source) == noErr, eligible() else { abort(); return }
      }
      connection = Task { [weak self] in
        // Never call the remote client during its activation callback.
        for delay in [0, 20, 30, 60, 120, 240, 360] {
          if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
          guard !Task.isCancelled, let self, self.revision == token else { return }
          guard self.valid(app) else {
            self.stop(ifCurrent: token)
            return
          }
          if let candidate = YapController.active, let observed = candidate.publication,
            candidate.acceptsReturn(in: id), self.valid(app), !Task.isCancelled, candidate.owns(observed)
          {
            self.controller = candidate
            self.authorization = observed
            session.returnPending = false
            session.returnArmed = true
            self.changed()
            return
          }
        }
        self?.stop(ifCurrent: token)
      }
    }
  }

  func stop(ifCurrent expected: Int? = nil) {
    guard expected == nil || expected == revision, session != nil, !handling else { return }
    revision &+= 1
    let token = revision
    connection?.cancel()
    connection = nil
    let wasArmed = authorization != nil || direct != nil
    direct = nil
    authorization = nil
    controller = nil
    session?.returnPending = false
    session?.returnArmed = false
    session = nil
    target = nil
    if wasArmed { changed() }
    guard revision == token, let original = previous else { return }
    let source = Insertion.selected ? Insertion.source() : nil
    let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    guard revision == token else { return }
    previous = nil
    if let source, let current, CFEqual(current, source) { TISSelectInputSource(original) }
  }

  // Cross the revision wrap with a reused recorder, without selecting a keyboard.
  static func checkDeferredStop(_ recorder: Session) {
    let key = ReturnKey()
    key.revision = Int.max - 8
    var expired = [Int]()
    for _ in 0..<20 {
      key.session = recorder
      for token in expired { key.stop(ifCurrent: token) }
      precondition(key.session === recorder)
      expired.append(key.revision)
      key.stop(ifCurrent: key.revision)
      precondition(key.session == nil)
    }
  }

  func switched(to app: NSRunningApplication) {
    if let target, target != app { stop() }
  }

  func disconnected(_ old: YapController) {
    guard controller === old else { return }
    let token = revision
    // Reclaim the shortcut synchronously. Restore the keyboard only after
    // Text Input Services has finished deactivating the connection.
    authorization = nil
    session?.returnArmed = false
    changed()
    DispatchQueue.main.async { [weak self, old] in
      if self?.controller === old, self?.authorization == nil { self?.stop(ifCurrent: token) }
    }
  }

  func accepts(_ candidate: YapController) -> Bool {
    guard let authorization else { return false }
    return controller === candidate && candidate.owns(authorization)
  }

  private func valid(_ app: NSRunningApplication) -> Bool {
    target == app && !app.isTerminated && NSWorkspace.shared.frontmostApplication == app
      && !NSApp.isActive && !IsSecureEventInputEnabled() && Insertion.selected
      && UserDefaults.standard.bool(forKey: Self.setting)
  }

  // true consumes Return. false lets the editor perform its native Return
  // action, synchronously after the verified insertion, exactly once.
  func handle(_ candidate: YapController, sender: Any?) -> Bool {
    guard accepts(candidate), !handling, let session, session.phase == .listening,
      let app = target, let id = app.bundleIdentifier
    else { return true }
    let token = revision
    handling = true
    defer {
      handling = false
      DispatchQueue.main.async { self.stop(ifCurrent: token) }
    }
    let maySubmit = session.finishWithReturn { text in
      guard self.valid(app), self.accepts(candidate) else { return .focusChanged }
      let result = YapInsertForReturn(sender, id, text) {
        self.valid(app) && self.accepts(candidate) && session.phase == .finishing
      }
      // A physical Return cannot wait for another activation.
      return Insertion.deliveryOutcome(result, blocked: .focusChanged, unknown: .unavailable) ?? .unavailable
    }
    return !maySubmit
  }
}
