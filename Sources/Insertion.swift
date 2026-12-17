import AppKit
import Carbon.HIToolbox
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
    willSet {
      guard let active, active !== newValue, Thread.isMainThread else { return }
      MainActor.assumeIsolated { ReturnKey.shared.disconnected(active) }
    }
  }
  private var recipient: Any?
  func acceptsReturn(in identifier: String) -> Bool {
    Self.active === self && YapCanReceiveReturn(client() ?? recipient, identifier)
  }
  func insert(_ text: String, into identifier: String, whileCurrent: () -> Bool = { true })
    -> YapDelivery
  {
    guard Self.active === self else { return .unavailable }
    return YapInsert(client() ?? recipient, identifier, text) {
      Self.active === self && whileCurrent()
    }
  }
  override func activateServer(_ sender: Any!) {
    super.activateServer(sender)
    recipient = sender
    // Don't call back across the process boundary during activation. Some
    // clients are waiting for this very callback before accepting requests.
    Self.active = self
  }
  override func deactivateServer(_ sender: Any!) {
    recipient = nil
    if Self.active === self { Self.active = nil }
    super.deactivateServer(sender)
  }
  override func inputControllerWillClose() {
    recipient = nil
    if Self.active === self { Self.active = nil }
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

@MainActor final class Insertion {
  static let shared = Insertion()
  private var server: IMKServer?
  private var previous: TISInputSource?
  private var preparation: Task<Void, Never>?
  private var target: NSRunningApplication?
  private(set) var preferDirect = false
  private var ticket = 0
  private var activationObserver: NSObjectProtocol?
  private var lastRecipient: NSRunningApplication?
  private weak var lastController: YapController?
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
    if app != lastRecipient { invalidateConnection() }
    guard let target, app != target else { return }
    if reconnecting && app == .current { return }
    interrupted = true
    if preparation != nil { endPreparation() }
  }

  func invalidateConnection() {
    lastRecipient = nil
    lastController = nil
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
    reset()
    interrupted = false
    target = NSWorkspace.shared.frontmostApplication
    if target != lastRecipient { invalidateConnection() }
  }

  // Choose one delivery route for this draft. Probe ChatGPT before
  // switching input sources, then validate the field again at delivery.
  func chooseRoute() {
    guard let target, valid(target), ready,
      let id = target.bundleIdentifier, DirectInsertion.chatEditor(id) else { return }
    preferDirect = DirectInsertion.capture(target) != nil
  }

  private func canReuse(_ app: NSRunningApplication) -> Bool {
    lastRecipient == app && lastController != nil && lastController === YapController.active
  }

  // An editor can establish its text session while the user releases the
  // finish shortcut. Give it that opportunity before a focus change. Never
  // leave the input source selected through a slow decode or a model load.
  func prepareForDelivery() {
    guard let target, let id = target.bundleIdentifier, id != Self.identifier,
      valid(target), !canReuse(target), previous == nil, server != nil, !Self.selected,
      !preferDirect,
      let source = Self.source(),
      let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    else { return }
    let token = ticket
    YapController.active = nil
    guard TISSelectInputSource(source) == noErr else { return }
    previous = original
    preparation = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(250))
      guard !Task.isCancelled, let self, token == self.ticket else { return }
      self.endPreparation()
    }
  }

  private func endPreparation() {
    preparation?.cancel()
    preparation = nil
    if let original = previous {
      previous = nil
      if Self.selected { TISSelectInputSource(original) } else { interrupted = true }
    }
  }

  func reset() {
    ticket += 1
    endPreparation()
    target = nil
    preferDirect = false
    reconnecting = false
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

  func deliver(_ text: String, manualRetry: Bool = false, submit: DirectInsertion.Target? = nil) async throws -> Outcome {
    let token = ticket
    defer { if ticket == token { reset() } }
    try Task.checkCancellation()
    preparation?.cancel()
    preparation = nil
    guard !text.isEmpty, let target, let id = target.bundleIdentifier, id != Self.identifier
    else { return .unavailable }
    guard valid(target) else { return blocked(target) }
    if let submit {
      return await DirectInsertion.deliver(text, to: target, submit: submit)
    }
    guard server != nil, let source = Self.source(), !preferDirect else {
      return await DirectInsertion.deliver(text, to: target)
    }

    // IMK can keep a session alive when a keyboard layout is restored. Only
    // reuse a previously successful controller for the same uninterrupted app.
    let warm = canReuse(target)
    let alreadySelected = Self.selected
    if previous != nil && !alreadySelected { return .unavailable }
    if !warm && !alreadySelected { YapController.active = nil }
    invalidateConnection()
    if !alreadySelected {
      guard let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
        TISSelectInputSource(source) == noErr
      else { return await DirectInsertion.deliver(text, to: target) }
      previous = original
    }
    let safari = YapIsSafari(id)
    attempts: for attempt in ConnectionStep.plan(for: id, manualRetry: manualRetry) {
      try Task.checkCancellation()
      guard token == ticket, valid(target) else { break }
      switch attempt.step {
      case .direct: break
      case .register:
        // An app open during installation may never have seen this source.
        // Rebuild its registration with the user's keyboard restored, then
        // switch directly in the editor, not in our temporary focus panel.
        guard let original = previous, Self.selected,
          TISSelectInputSource(original) == noErr
        else { break attempts }
        previous = nil
        YapController.active = nil
        if lastRepair.map({ ContinuousClock.now - $0 >= .seconds(30) }) ?? true {
          lastRepair = .now
          refreshRegistration(force: true)
        }
        try await Task.sleep(for: .milliseconds(safari ? 90 : 40))
        guard token == ticket, valid(target) else { return blocked(target) }
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          CFEqual(current, original), let refreshed = Self.source(),
          TISSelectInputSource(refreshed) == noErr
        else { return .unavailable }
        previous = original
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
      let limit = ContinuousClock.now + .milliseconds(attempt.waitMS)
      repeat {
        try Task.checkCancellation()
        guard token == ticket, !interrupted else { return .focusChanged }
        if attempt.step != .direct && NSApp.isActive {
          try await Task.sleep(for: .milliseconds(6))
          continue
        }
        guard valid(target) else { return blocked(target) }
        if let controller = YapController.active {
          guard Self.selected else { return .unavailable }
          let result = controller.insert(text, into: id) {
            token == self.ticket && self.valid(target) && Self.selected && !Task.isCancelled
          }
          switch result {
          case .sent:
            if valid(target), YapController.active === controller {
              lastController = controller
              lastRecipient = target
            }
            return .inserted
          case .uncertain: return .uncertain
          case .composing: return .composing
          case .noCaret: return .noCaret
          case .blocked: return blocked(target)
          default:
            // Disconnected or a different client. Wait for a fresh callback.
            if YapController.active === controller { YapController.active = nil }
          }
        }
        try await Task.sleep(for: .milliseconds(6))
      } while ContinuousClock.now < limit
    }
    try Task.checkCancellation()
    guard ticket == token else { throw CancellationError() }
    guard valid(target), Self.selected else { return blocked(target) }
    // No client was able to attempt a write. Restore the keyboard before using AX.
    if AXIsProcessTrusted(), previous != nil {
      endPreparation()
      guard valid(target), !Self.selected else { return blocked(target) }
      return await DirectInsertion.deliver(text, to: target)
    }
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
    reconnecting = true
    defer {
      if NSApp.isActive && !app.isTerminated && !interrupted {
        NSApp.yieldActivation(to: app)
        app.activate(options: [])
      }
      panel.orderOut(nil)
      if token == ticket { reconnecting = false }
    }
    _ = try? await NSWorkspace.shared.openApplication(
      at: Bundle.main.bundleURL, configuration: configuration)
    try Task.checkCancellation()
    guard token == ticket, !interrupted, !IsSecureEventInputEnabled(), Self.selected,
      valid(app) || NSWorkspace.shared.frontmostApplication == NSRunningApplication.current
    else { return }
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(field)
    try await Task.sleep(for: .milliseconds(refresh ? 24 : 9))
    guard refresh, let previousSource, token == ticket, panel.isKeyWindow, !interrupted,
      !IsSecureEventInputEnabled(),
      Self.selected, TISSelectInputSource(previousSource) == noErr
    else { return }
    try await Task.sleep(for: .milliseconds(24))
    guard token == ticket, panel.isKeyWindow, !interrupted, !IsSecureEventInputEnabled(),
      let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
      CFEqual(current, previousSource)
    else { return }
    if TISSelectInputSource(source) == noErr { previous = previousSource }
    try await Task.sleep(for: .milliseconds(30))
  }

  private func valid(_ app: NSRunningApplication) -> Bool {
    !interrupted && !app.isTerminated && NSWorkspace.shared.frontmostApplication == app
      && !IsSecureEventInputEnabled()
  }
}
