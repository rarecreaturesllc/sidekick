import AppKit
import Carbon.HIToolbox
import FreefallClient
import InputBridge
import InputMethodKit

// A cached source can outlive an app replacement at the same path. Let Text
// Input Services rebuild its registration once per installation, including a
// reinstall of the same build. Registration alone never enables the source.
struct SourceRegistration {
  let url: URL
  let build: String
  let created: Date?
  private static let key = "registeredInputSource"

  var installed: Bool {
    let folder = url.deletingLastPathComponent()
    return folder.lastPathComponent == "Input Methods"
      && folder.deletingLastPathComponent().lastPathComponent == "Library"
  }

  @discardableResult
  func refresh(
    force: Bool, defaults: UserDefaults = .standard, register: (URL) -> Bool
  ) -> Bool {
    guard installed else { return false }
    let stamp = "\(url.path)|\(build)|\(created?.timeIntervalSince1970 ?? 0)"
    if !force && defaults.string(forKey: Self.key) == stamp { return true }
    guard register(url) else { return false }
    defaults.set(stamp, forKey: Self.key)
    return true
  }
}

@objc(SidekickController) final class YapController: IMKInputController {
  static weak var active: YapController? {
    didSet {
      // Publish first so a reentrant activation during disconnect wins.
      guard let oldValue, oldValue !== active, Thread.isMainThread else { return }
      MainActor.assumeIsolated { ReturnKey.shared.disconnected(oldValue) }
    }
  }
  private var recipient: Any?
  private static weak var activating: YapController?
  // Identity distinguishes activations even at identical clock resolution.
  // Holding this marker never keeps a controller or remote editor alive.
  final class Publication {
    let time: ContinuousClock.Instant
    init(at time: ContinuousClock.Instant = .now) { self.time = time }
  }
  private(set) var publication: Publication?
  func owns(_ observed: Publication) -> Bool {
    Self.active === self && publication === observed
  }
  func acceptsReturn(in identifier: String) -> Bool {
    guard let observed = publication, owns(observed) else { return false }
    return YapCanReceiveReturn(client() ?? recipient, identifier) && owns(observed)
  }
  func insert(_ text: String, into identifier: String, whileCurrent: () -> Bool = { true })
    -> YapDelivery
  {
    guard let observed = publication, owns(observed) else { return .unavailable }
    return YapInsert(client() ?? recipient, identifier, text) {
      // Foreground/source checks can themselves pump a reactivation.
      whileCurrent() && self.owns(observed)
    }
  }

  // A failed proxy query can return after the same object acquired a new
  // client. Only the original ticket and activation own the cache mutation.
  func finishProbe(
    _ result: YapDelivery, observed: Publication, current: () -> Bool, remember: () -> Void
  ) {
    guard result == .sent || result == .unavailable, current(), owns(observed) else { return }
    if result == .sent { remember() } else { Self.active = nil }
  }

  override func activateServer(_ sender: Any!) {
    receiveActivation(sender) { super.activateServer(sender) }
  }
  func receiveActivation(_ sender: Any?, activate: () -> Void) {
    // Even the same controller can now represent a different editor. Retire
    // its Return authorization before any callback can observe the new one.
    Self.activating = self
    publication = nil
    Self.active = nil
    activate()
    // A nested activation of any controller owns the newer connection.
    guard Self.activating === self else { return }
    Self.activating = nil
    recipient = sender
    publication = Publication()
    Self.active = self
  }
  private func disconnect() {
    if Self.activating === self { Self.activating = nil }
    publication = nil
    recipient = nil
    if Self.active === self { Self.active = nil }
  }
  override func deactivateServer(_ sender: Any!) {
    disconnect()
    super.deactivateServer(sender)
  }
  override func inputControllerWillClose() {
    disconnect()
    super.inputControllerWillClose()
  }
  override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
    guard Thread.isMainThread, let event, event.type == .keyDown else { return false }
    return MainActor.assumeIsolated {
      guard ReturnKey.shared.accepts(self),
        ReturnKey.isPlainReturn(event.keyCode, event.modifierFlags)
      else { return false }
      if event.isARepeat { return true }
      return ReturnKey.shared.handle(self, sender: sender)
    }
  }
  override func recognizedEvents(_ sender: Any!) -> Int {
    guard Thread.isMainThread else { return 0 }
    return MainActor.assumeIsolated {
      ReturnKey.shared.accepts(self) ? Int(NSEvent.EventTypeMask.keyDown.rawValue) : 0
    }
  }
}

/// Holds one request for an app's accessibility tree, from the start of a
/// dictation until it is delivered or dismissed. A failed insertion keeps it,
/// so Retry can find the field, and an app the user switches to is asked too.
struct EditorTreeRequest {
  private(set) var held = false
  mutating func begin() { held = true }
  /// True once per request: the caller then restores the apps it asked.
  mutating func end() -> Bool {
    defer { held = false }
    return held
  }
}

@MainActor final class Insertion {
  static let shared = Insertion()
  private var server: IMKServer?
  private var previous: TISInputSource?
  private var pendingSelection = false
  private var preparation: Task<Void, Never>?
  private var target: NSRunningApplication?
  private var insertTarget: DirectInsertion.Target?
  private(set) var preferDirect = false
  /// Electron and Chromium apps build their accessibility tree only when
  /// asked (AXManualAccessibility). Without it Claude's composer showed no
  /// focused field and dictation failed with "Click in an editable field".
  /// Asked when listening starts, so the tree exists when the route is
  /// chosen; restored when the dictation ends unless Live is using it.
  private(set) var treeRequest = EditorTreeRequest()
  var liveActive: () -> Bool = { false }

  func requestEditorTree() {
    treeRequest.begin()
    askForTree()
  }

  /// Replaceable in checks.
  lazy var askForTree: () -> Void = { [weak self] in self?.askFrontAppForTree() }

  private func askFrontAppForTree() {
    guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication, app != .current,
      !IsSecureEventInputEnabled() else { return }
    LiveInteraction.prepareAccessibility()
    guard SecureFieldMask.manualStateFile != nil else { return }
    // Freefall's own Electron/Chromium detection: other apps are left alone.
    SecureFieldMask.enableManualAccessibility(pid: app.processIdentifier)
  }

  func releaseEditorTree() {
    guard treeRequest.end(), !liveActive() else { return }
    LiveInteraction.restoreAccessibility()
  }
  private var ticket = 0
  private var activationObserver: NSObjectProtocol?
  private var lastRecipient: NSRunningApplication?
  private weak var lastPublication: YapController.Publication?
  private var reconnecting = false
  private var interrupted = false
  private var lastRepair: ContinuousClock.Instant?
  private let registration = SourceRegistration(
    url: Bundle.main.bundleURL,
    build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
    created: try? Bundle.main.bundleURL.resourceValues(forKeys: [.creationDateKey]).creationDate)
  static var identifier: String {
    Bundle.main.bundleIdentifier ?? "com.rarecreaturesllc.inputmethod.sidekick"
  }

  func start() {
    if server == nil { server = YapStartServer() }
    guard activationObserver == nil else { return }
    refreshRegistration(force: Self.source(all: true) == nil)
    // Request native input once per installation. Leave an explicit removal alone.
    let key = "typingBootstrapBuild"
    let install = "\(registration.build)|\(registration.created?.timeIntervalSince1970 ?? 0)"
    if registration.installed, UserDefaults.standard.string(forKey: key) != install {
      UserDefaults.standard.set(install, forKey: key)
      enableNative()
    }
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] notification in
      guard
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
          as? NSRunningApplication
      else { return }
      MainActor.assumeIsolated { self?.activated(app) }
    }
  }

  private func activated(_ app: NSRunningApplication) {
    ReturnKey.shared.switched(to: app)
    if treeRequest.held { askForTree() }
    if app != lastRecipient { invalidateConnection() }
    guard let target, app != target else { return }
    if reconnecting && app == .current { return }
    interrupted = true
    if preparation != nil { endPreparation() }
  }

  func invalidateConnection() {
    lastRecipient = nil
    lastPublication = nil
  }

  static func source(all: Bool = false) -> TISInputSource? {
    let properties =
      [
        kTISPropertyBundleID as String: identifier,
        kTISPropertyInputSourceID as String: identifier,
      ] as CFDictionary
    let list = TISCreateInputSourceList(properties, all)?.takeRetainedValue() as? [TISInputSource]
    return list?.first
  }

  static var selected: Bool {
    guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
      let value = TISGetInputSourceProperty(current, kTISPropertyBundleID)
    else { return false }
    return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String == identifier
  }

  var ready: Bool { server != nil && Self.source() != nil }

  private func refreshRegistration(force: Bool) {
    registration.refresh(force: force) { url in
      TISRegisterInputSource(url as CFURL) == noErr && Self.source(all: true) != nil
    }
  }

  func enableNative() {
    guard registration.installed, !ready else { return }
    if Self.source(all: true) == nil { refreshRegistration(force: true) }
    var status: OSStatus?
    if Self.source() == nil, let source = Self.source(all: true) {
      status = TISEnableInputSource(source)
    }
    if server == nil { server = YapStartServer() }
    // macOS can report noErr while the input method is still disabled.
    let log = Diagnostics.shared
    let id = log.begin("Text input")
    let code = status.map { String($0) } ?? "unavailable"
    log.event("Native input", "Enable \(code) · server \(server != nil) · enabled \(Self.source() != nil)", id: id, suspected: !ready)
    log.finish(id, ready ? "Native typing ready" : AXIsProcessTrusted() ? "Direct typing ready" : "Awaiting permission")
  }

  func captureTarget() {
    let token = ticket + 1
    reset()
    let app = NSWorkspace.shared.frontmostApplication
    guard token == ticket, previous == nil else { return }
    interrupted = false
    target = app
    if target != lastRecipient { invalidateConnection() }
  }

  // Pin the editor before decoding, including when native input is unavailable.
  // Only a verified typed editor takes precedence over an available native route.
  func chooseRoute() {
    guard let target, valid(target), let id = target.bundleIdentifier else { return }
    let token = ticket
    let field = DirectInsertion.captureForInsertion(target)
    guard token == ticket, valid(target) else { return }
    insertTarget = field
    preferDirect = field != nil && DirectInsertion.typedEditor(id) && CGPreflightPostEventAccess()
  }

  private func canReuse(_ app: NSRunningApplication) -> Bool {
    lastRecipient == app && lastPublication != nil && lastPublication === YapController.active?.publication
  }

  // An editor can establish its text session while the user releases the
  // finish shortcut. Give it that opportunity before a focus change. Never
  // leave the input source selected through a slow decode or a model load.
  func prepareForDelivery() {
    let token = ticket
    guard let target, let id = target.bundleIdentifier, id != Self.identifier,
      valid(target), !canReuse(target), previous == nil, server != nil, !Self.selected,
      !preferDirect,
      let source = Self.source(),
      let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), token == ticket
    else { return }
    YapController.active = nil
    guard select(source, replacing: original, token: token, preparing: true,
                 allowed: { valid(target) }) else { return }
    preparation = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(250))
      guard !Task.isCancelled, let self, token == self.ticket else { return }
      self.endPreparation()
    }
  }

  // TIS calls can synchronously change the source or start another request.
  // Publish the layout before selection so even a reentrant reset can restore it.
  private func select(
    _ source: TISInputSource, replacing original: TISInputSource, token: Int,
    preparing: Bool = false, allowed: () -> Bool
  ) -> Bool {
    guard allowed(), !Task.isCancelled, let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
      token == ticket, previous == nil else { return false }
    guard CFEqual(current, original), !CFEqual(current, source) else { interrupted = true; return false }
    // The keyboard query may have changed the target without resetting the ticket.
    guard allowed(), !Task.isCancelled, token == ticket, previous == nil else { return false }
    previous = original
    let status = TISSelectInputSource(source)
    guard token == ticket, previous != nil else { return false }
    let after = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    guard token == ticket, previous != nil else { return false }
    if let after, CFEqual(after, source) {
      // A failed select can still have changed the keyboard.
      if status != noErr { endPreparation(); return false }
      return true
    }
    if let after, CFEqual(after, original), status == noErr {
      pendingSelection = preparing
      return true
    }
    previous = nil
    if after.map({ !CFEqual($0, original) }) ?? true { interrupted = true }
    return false
  }

  @discardableResult
  private func endPreparation() -> Bool {
    let token = ticket
    preparation?.cancel()
    preparation = nil
    pendingSelection = false
    guard let original = previous else { return true }
    previous = nil
    // A callback during the bundle check can select a different layout.
    let source = Self.selected ? Self.source() : nil
    let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    guard token == ticket, previous == nil else { return false }
    guard let source, let current, CFEqual(current, source) else {
      interrupted = true
      return false
    }
    let status = TISSelectInputSource(original)
    let after = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    guard token == ticket, previous == nil else { return false }
    if status == noErr, let after, CFEqual(after, original) { return true }
    interrupted = true
    if Self.selected, token == ticket { previous = original }
    return false
  }

  func reset() {
    ticket += 1
    target = nil
    insertTarget = nil
    preferDirect = false
    reconnecting = false
    endPreparation()
  }

  enum Outcome: Equatable {
    case inserted, unavailable, uncertain, focusChanged, secure, composing, noCaret
    case noConnection(app: String, predatesInstall: Bool)

    var message: String {
      switch self {
      case .inserted: ""
      case .uncertain: "Check the field. Retry inserts the full text."
      case .secure: "Choose a non-secure text field."
      case .focusChanged: "Focus changed. Click the field and retry."
      case .composing: "Finish editing the marked text, then retry."
      case .noCaret: "Click in an editable field and retry."
      case .noConnection("Safari", _): "Copy, then paste in Safari with ⌘V."
      case .noConnection(let app, true): "Refocus \(app) and retry, or drag the text."
      case .noConnection(let app, false): "No connection to \(app). Refocus the field and retry."
      case .unavailable: "Click a text field, then retry."
      }
    }

    static func disconnected(name: String?, launch: Date?, installation: Date?) -> Self {
      let beforeSetup = if let launch, let installation { launch < installation } else { false }
      let app = name.flatMap { !$0.isEmpty && $0.count <= 20 ? $0 : nil } ?? "the app"
      return .noConnection(app: app, predatesInstall: beforeSetup)
    }
  }

  private func blocked(_ app: NSRunningApplication) -> Outcome {
    if IsSecureEventInputEnabled() { return .secure }
    return valid(app) ? .unavailable : .focusChanged
  }

  enum ConnectionStep: Equatable {
    case direct, handoff, register, cycleInPanel

    static func plan(for id: String, manualRetry: Bool = false) -> [(step: Self, waitMS: Int)] {
      // Activating the recovery panel flashes Safari's window and can
      // dismiss address suggestions. Keep keyboard focus in Safari.
      if YapIsSafari(id) {
        // A user-requested retry can still reconnect a cold WebKit editor.
        if manualRetry { return [(.direct, 80), (.register, 80), (.handoff, 330)] }
        // Safari can acknowledge a source change only after the old
        // layout has settled. Retry the connection only before sending.
        return [(.direct, 65)] + Array(repeating: (.register, 80), count: 7)
          + [(.register, 220)]
      }
      return [(.direct, 12), (.handoff, 130), (.register, 90), (.cycleInPanel, 300)]
    }
  }

  // Poll only while no write has been attempted. A missing controller,
  // disconnected client or pending identity can resolve on the next callback.
  static func pollDelivery(
    waitMS: Int,
    now: () -> ContinuousClock.Instant = { .now },
    pause: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    publication: () -> YapController.Publication? = { nil },
    waitingForPanel: () -> Bool = { false },
    probe: (YapController.Publication?) -> Outcome?
  ) async throws -> Outcome? {
    var probeTime = now()
    let limit = probeTime + .milliseconds(waitMS)
    let interval = Duration.milliseconds(6)
    var split = false
    while true {
      try Task.checkCancellation()
      var observed = publication()
      if let outcome = probe(observed) { return outcome }
      var delay = interval
      if !split && waitingForPanel() {
        let start = now()
        let remaining = start.duration(to: limit)
        if remaining <= interval && remaining > .milliseconds(1) {
          // Split only the last sleep. A controller hidden behind our own
          // panel can get one in-budget opportunity after focus returns.
          split = true
          try await pause(remaining - .milliseconds(1))
          try Task.checkCancellation()
          let check = now()
          if check < limit, let early = publication() {
            if let outcome = probe(early) { return outcome }
            // If focus still hasn't returned, preserve the original fresh
            // activation window. Never probe a queried marker twice here.
            if !waitingForPanel() {
              observed = early
              probeTime = check
            }
          }
          delay = check < limit ? now().duration(to: start + interval) : .zero
        }
      }
      if delay > .zero { try await pause(delay) }
      let wake = now()
      if wake < limit {
        probeTime = wake
        continue
      }
      // A callback can arrive inside the budget while the last sleep
      // crosses the deadline. Probe only that new activation, once.
      guard wake <= limit + interval, let fresh = publication(), fresh !== observed,
        fresh.time >= probeTime, fresh.time < limit else { return nil }
      try Task.checkCancellation()
      return probe(fresh)
    }
  }

  static func deliveryOutcome(_ result: YapDelivery, blocked: @autoclosure () -> Outcome,
                              unknown: Outcome = .uncertain) -> Outcome? {
    switch result {
    case .sent: return .inserted
    case .uncertain: return .uncertain
    case .composing: return .composing
    case .noCaret: return .noCaret
    case .blocked: return blocked()
    case .connecting, .unavailable: return nil
    @unknown default: return unknown
    }
  }

  // Permission queries and keyboard restoration can reenter delivery. Never
  // let an obsolete attempt restore the next request's keyboard or use its pin.
  static func restoreForFallback(
    current: () -> Bool, eligible: () -> Bool, restore: () -> Bool
  ) throws -> Bool {
    func check() throws {
      guard current(), !Task.isCancelled else { throw CancellationError() }
    }
    try check()
    let allowed = eligible()
    try check()
    guard allowed else { return false }
    let restored = restore()
    try check()
    return restored
  }

  func deliver(_ text: String, manualRetry: Bool = false, submit: DirectInsertion.Target? = nil) async throws -> Outcome {
    let token = ticket
    defer { if ticket == token { reset() } }
    try Task.checkCancellation()
    preparation?.cancel()
    preparation = nil
    guard !text.isEmpty, let target, let id = target.bundleIdentifier, id != Self.identifier
    else { return .unavailable }
    guard valid(target) else { return blocked(target) }
    // Every pre-write fallback uses the original request. Never recapture focus after a wait.
    func direct() async -> Outcome {
      guard ticket == token, valid(target), ticket == token, !Task.isCancelled else { return .focusChanged }
      guard let request = DirectInsertion.Request.resolve(insert: insertTarget, submit: submit) else {
        return AXIsProcessTrusted() ? .noCaret : .unavailable
      }
      return await DirectInsertion.deliver(text, to: target, request: request) {
        self.ticket == token && self.valid(target) && !Task.isCancelled
      }
    }
    guard submit == nil, !preferDirect, server != nil, let source = Self.source() else {
      return await direct()
    }

    // IMK can keep a session alive when a keyboard layout is restored. Only
    // reuse a previously successful controller for the same uninterrupted app.
    let warm = canReuse(target)
    let alreadySelected = Self.selected
    guard token == ticket else { return .focusChanged }
    // A successful preparation may still show the original layout. Let only
    // that request finish during the existing direct settle. Never reselect.
    let settling = pendingSelection && !alreadySelected
    pendingSelection = false
    if settling {
      guard let original = previous, let before = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
        token == ticket, CFEqual(before, original), YapController.active == nil else { return .unavailable }
    } else {
      guard previous == nil || alreadySelected else { return .unavailable }
      if !warm && !alreadySelected { YapController.active = nil }
    }
    guard token == ticket else { return .focusChanged }
    invalidateConnection()
    if !alreadySelected && !settling {
      guard let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
        select(source, replacing: original, token: token, allowed: { valid(target) })
      else {
        guard token == ticket, previous == nil else { return .unavailable }
        return await direct()
      }
    }
    let safari = YapIsSafari(id)
    attempts: for attempt in ConnectionStep.plan(for: id, manualRetry: manualRetry) {
      try Task.checkCancellation()
      guard token == ticket, valid(target), token == ticket else { break }
      switch attempt.step {
      case .direct: break
      case .register:
        // An app open during installation may never have seen this source.
        // Rebuild its registration with the user's keyboard restored, then
        // switch directly in the editor, not in our temporary focus panel.
        guard let original = previous, endPreparation() else { break attempts }
        YapController.active = nil
        guard token == ticket, !Task.isCancelled else { return .focusChanged }
        if lastRepair.map({ ContinuousClock.now - $0 >= .seconds(30) }) ?? true {
          lastRepair = .now
          refreshRegistration(force: true)
        }
        try await Task.sleep(for: .milliseconds(safari ? 90 : 40))
        guard token == ticket, valid(target) else { return blocked(target) }
        guard let refreshed = Self.source(),
          select(refreshed, replacing: original, token: token, allowed: { valid(target) })
        else { return .unavailable }
      case .handoff, .cycleInPanel:
        guard Self.selected, previous != nil || attempt.step == .handoff else { break attempts }
        guard let refreshed = Self.source() else { return .unavailable }
        try await reconnect(
          refreshed, previousSource: previous, app: target, token: token,
          refresh: attempt.step == .cycleInPanel)
      }
      // Give the client's activation/deactivation messages a turn on the
      // main run loop before inspecting a possibly retained connection.
      try await Task.sleep(for: .milliseconds(warm && attempt.step == .direct ? 4 : 8))
      if settling && attempt.step == .direct {
        try Task.checkCancellation()
        guard token == ticket, valid(target), token == ticket else { return blocked(target) }
        let after = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        guard token == ticket, valid(target), token == ticket else { return blocked(target) }
        guard let after, previous != nil, CFEqual(after, source) else { return .unavailable }
      }
      var lastProbe: YapController.Publication?
      var waiting = false
      let outcome = try await Self.pollDelivery(
        waitMS: attempt.waitMS, publication: { YapController.active?.publication },
        waitingForPanel: { waiting }
      ) { observed in
        guard token == ticket, !interrupted else { return .focusChanged }
        if attempt.step != .direct && NSApp.isActive {
          waiting = (attempt.step == .handoff || attempt.step == .cycleInPanel)
            && observed != nil && observed !== lastProbe
          return nil
        }
        waiting = false
        if let observed { lastProbe = observed }
        guard valid(target) else { return blocked(target) }
        guard let observed, let controller = YapController.active,
          controller.publication === observed else { return nil }
        guard Self.selected else { return .unavailable }
        guard controller.owns(observed) else { return nil }
        let result = controller.insert(text, into: id) {
          self.valid(target) && Self.selected && token == self.ticket && !Task.isCancelled
        }
        controller.finishProbe(result, observed: observed, current: {
          (result != .sent || valid(target)) && token == ticket && !Task.isCancelled
        }) {
          lastPublication = observed
          lastRecipient = target
        }
        return Self.deliveryOutcome(result, blocked: blocked(target))
      }
      if let outcome { return outcome }
    }
    try Task.checkCancellation()
    guard ticket == token else { throw CancellationError() }
    guard valid(target), Self.selected else { return blocked(target) }
    // No client was able to attempt a write. Restore the keyboard before using AX.
    if try Self.restoreForFallback(
      current: { ticket == token }, eligible: { AXIsProcessTrusted() && previous != nil },
      restore: { endPreparation() }
    ) {
      guard valid(target), !Self.selected else { return blocked(target) }
      return await direct()
    }
    guard valid(target) else { return blocked(target) }
    return .disconnected(
      name: target.localizedName, launch: target.launchDate, installation: registration.created)
  }

  // An editor may wait for keyboard focus to return before connecting.
  // First hand focus back without another source change. Only cycle the
  // layout if the editor still hasn't connected after the first attempt.
  private func reconnect(
    _ source: TISInputSource, previousSource: TISInputSource?, app: NSRunningApplication,
    token: Int, refresh: Bool
  ) async throws {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
      styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.alphaValue = 0.01
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    let field = NSTextField(string: "")
    panel.contentView = field
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    configuration.addsToRecentItems = false
    func current() -> Bool {
      !app.isTerminated && !IsSecureEventInputEnabled() && !interrupted
        && !Task.isCancelled && token == ticket && target == app
    }
    func ownsPanel() -> Bool {
      NSApp.isActive && panel.isKeyWindow && NSWorkspace.shared.frontmostApplication == .current && current()
    }
    guard valid(app), current() else { return }
    reconnecting = true
    defer {
      if ownsPanel() {
        NSApp.yieldActivation(to: app)
        if ownsPanel() { app.activate(options: []) }
      }
      panel.orderOut(nil)
      if token == ticket { reconnecting = false }
    }
    _ = try? await NSWorkspace.shared.openApplication(
      at: Bundle.main.bundleURL, configuration: configuration)
    try Task.checkCancellation()
    guard Self.selected, valid(app) || NSWorkspace.shared.frontmostApplication == .current, current()
    else { return }
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(field)
    try await Task.sleep(for: .milliseconds(refresh ? 24 : 9))
    guard refresh, let previousSource, ownsPanel(), endPreparation() else { return }
    try await Task.sleep(for: .milliseconds(24))
    guard select(source, replacing: previousSource, token: token, allowed: ownsPanel) else { return }
    try await Task.sleep(for: .milliseconds(30))
  }

  private func valid(_ app: NSRunningApplication) -> Bool {
    !interrupted && !app.isTerminated && NSWorkspace.shared.frontmostApplication == app
      && !IsSecureEventInputEnabled()
  }
}
