import AVFoundation
import Carbon.HIToolbox
import Combine
import InputBridge
import Sparkle
import Speech
import SwiftUI

@main @MainActor
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
  static func main() {
    #if DEBUG
    if Bundle.main.bundleIdentifier == EditorCheck.id || CommandLine.arguments.contains("--test-editor-window") {
      EditorCheck.start()
      return
    }
    // Keep the read-only probe ahead of app startup, input registration and hotkeys.
    if CommandLine.arguments.dropFirst().first == "--probe-editor" {
      exit(DirectInsertion.probeEditor(Array(CommandLine.arguments.dropFirst(2))))
    }
    #endif
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
  }

  var uninstalling = false
  let session = Session()
  let voice = VoiceRouter()
  var item: NSStatusItem!
  var hotkey: EventHotKeyRef?
  private var reportKey: EventHotKeyRef?
  private var reportKeyDown = false
  private static let reportID: UInt32 = 0x464C4147
  private var installedHandler = false
  private var temporary: [UInt32: EventHotKeyRef] = [:]
  private var pressed: Set<UInt32> = []
  private var releaseTimers: [UInt32: Task<Void, Never>] = [:]
  lazy var history = History()
  lazy var updates: SPUStandardUpdaterController? = {
    guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
      Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil else { return nil }
    return SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
  }()
  lazy var companion = CompanionController()
  lazy var live = LiveController()
  var liveObservation: AnyCancellable?
  var feedback: Task<Void, Never>?
  var completed = false
  var continuous = false {
    didSet {
      if oldValue != continuous { live.listening = continuous }
    }
  }
  var lastNotice = ""
  var resumeListening: Task<Void, Never>?
  let navigation = Navigation()
  var menuAnimator: MenuAnimator?
  private var meterSubscription: AnyCancellable?

  var panel: RecorderPanel!
  var window: NSWindow!
  private var setupWindow: NSWindow?
  private var voiceObservation: AnyCancellable?
  private var pendingVoice: Task<Void, Never>?

  func applicationDidFinishLaunching(_ notification: Notification) {
    // "Close <app>" quits natively only an app that is running.
    LiveRouter.isRunning = { !LiveNative.runningApps($0).isEmpty }
    Insertion.shared.liveActive = { [weak self] in self?.live.active == true }
    #if SIDEKICK_LIVE_HARNESS
    // "--ui" starts the ordinary app and attaches the harness to it at the end.
    let harnessed = CommandLine.arguments.contains("--live-harness")
    if harnessed && !CommandLine.arguments.contains("--ui") { LiveHarness.start(); return }
    #else
    let harnessed = false
    #endif
    if CommandLine.arguments.contains("--test-diagnostics") {
      Task {
        do {
          try await Diagnostics.check()
          exit(0)
        } catch {
          print(error)
          exit(1)
        }
      }
      return
    }
    if CommandLine.arguments.contains("--bench-live") {
      Task { await LiveController.benchmarkCommands() }
      return
    }
    if CommandLine.arguments.contains("--test-live") { LiveController.runOfflineChecks() }
    if CommandLine.arguments.contains("--test-planner") { LiveController.runPlannerCheck() }
    UserDefaults.standard.register(defaults: ["top": true])
    // After a Sparkle update, keep uninstall and DMG reinstall able to verify this copy.
    DispatchQueue.global(qos: .utility).async { InstallReceipt.refresh() }
    #if SIDEKICK_SHOTS
    if let index = CommandLine.arguments.firstIndex(of: "--shots"), index + 1 < CommandLine.arguments.count {
      let dir = URL(fileURLWithPath: CommandLine.arguments[index + 1])
      Task { await shots(dir); exit(0) }
      return
    }
    #endif
    if CommandLine.arguments.contains("--render") {
      render()
      exit(0)
    }
    if CommandLine.arguments.contains("--test-audio")
      || CommandLine.arguments.contains("--test-parakeet")
    {
      Task {
        do {
          if CommandLine.arguments.contains("--test-parakeet") {
            try await AudioChecks.parakeet(URL(fileURLWithPath: CommandLine.arguments.last!))
          } else {
            try await testAudio()
          }
          exit(0)
        } catch {
          print(error)
          exit(1)
        }
      }
      return
    }
    if CommandLine.arguments.contains("--check-input") {
      YapCheck { self.testInput() }
      Task {
        do {
          try await testDeliveryPolling()
          exit(0)
        } catch {
          print("Delivery polling failed:", error)
          exit(1)
        }
      }
      return
    }
    (Appearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .system)
      .apply()
    Diagnostics.shared.start()
    if !harnessed { Insertion.shared.start() }
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(inputSourcesChanged),
      name: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String), object: nil)
    session.refreshInput()
    _ = updates
    session.history = history
    voice.restore(models: live.models, session: session)
    // Downloads and model changes are also available outside the setup guide.
    let models = live.models
    voiceObservation = models.$isReady.combineLatest(models.$selection)
      .map { $0 ? $1 : nil }.removeDuplicates().dropFirst()
      .receive(on: RunLoop.main).sink { [weak self] selection in
        guard let self else { return }
        self.pendingVoice?.cancel()
        guard self.setupWindow == nil else { return }
        self.pendingVoice = Task { [weak self] in
          guard let self else { return }
          while (self.session.busy || self.live.active) && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
          }
          guard !Task.isCancelled, self.setupWindow == nil else { return }
          if let selection, models.selection == selection, models.isReady {
            self.voice.evaluate(models: models, session: self.session)
          } else if !models.isReady {
            self.voice.invalidate(session: self.session)
          }
        }
      }
    session.warmModel()
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(uninstallRequested(_:)), name: UninstallPlan.request, object: nil)
    navigation.setup = { [weak self] in self?.openSetup() }
    navigation.quit = { [weak self] in self?.quit() }
    session.showSetup = navigation.setup
    session.showInsertion = { [weak self] in self?.insertion() }
    session.hideDashboard = { [weak self] in self?.hideDashboard() }
    session.retryShortcut = { [weak self] in self?.register() }
    session.binding = .saved(in: .standard)
    session.chooseShortcut = { [weak self] in self?.register($0) }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.target = self
    item.button?.action = #selector(statusClick(_:))
    item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    item.button?.toolTip = "Show or hide Sidekick settings. Right-click for more options."
    if let button = item.button { menuAnimator = MenuAnimator(button: button) }
    meterSubscription = session.meter.$levels.sink { [weak self] levels in
      guard let self, self.session.phase == .listening else { return }
      self.menuAnimator?.listen(levels.last ?? 0)
    }
    panel = RecorderPanel(session: session, live: live)
    ReturnKey.shared.changed = { [weak self] in self?.updateTemporaryKeys() }
    session.changed = { [weak self] in self?.update() }
    connectCompanion()
    register()
    update()
    if CommandLine.arguments.contains("--show-uninstall") {
      companion.show()
      DispatchQueue.main.async { self.confirmUninstall() }
    } else if !UserDefaults.standard.bool(forKey: "completedSetupV2") {
      openSetup()
    } else {
      companion.show()
      if !session.prepared || !session.inputReady || !session.shortcut
        || UserDefaults.standard.bool(forKey: "openWindow") { show() }
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
    #if SIDEKICK_LIVE_HARNESS
    if harnessed { LiveHarness.start(self) }
    #endif
  }

  func register(_ requested: DictationShortcut? = nil) {
    let choice = requested ?? session.binding
    if hotkey != nil && choice == session.binding {
      session.shortcutIssue = nil
      return
    }
    guard !session.busy else { return }
    if !installedHandler {
      var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
        EventTypeSpec(eventClass: UInt32(kEventClassKeyboard), eventKind: UInt32($0))
      }
      let target = GetApplicationEventTarget()
      let result = InstallEventHandler(
        target,
        { _, event, ptr in
          guard let event, let ptr else { return OSStatus(eventNotHandledErr) }
          let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
          let app = Unmanaged<App>.fromOpaque(ptr).takeUnretainedValue()
          var key = EventHotKeyID()
          guard
            GetEventParameter(
              event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
              nil,
              MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr, key.signature == 0x7961_7021
          else { return OSStatus(eventNotHandledErr) }
          let time = GetEventTime(event)
          MainActor.assumeIsolated {
            app.handleHotKey(key.id, down: down, at: time)
          }
          return noErr
        }, 2, &events, Unmanaged.passUnretained(self).toOpaque(), nil)
      installedHandler = result == noErr
    }
    if installedHandler && reportKey == nil {
      let result = RegisterEventHotKey(
        UInt32(kVK_F12), UInt32(cmdKey | shiftKey),
        EventHotKeyID(signature: 0x7961_7021, id: Self.reportID), GetApplicationEventTarget(),
        UInt32(kEventHotKeyExclusive), &reportKey)
      if result != noErr {
        Diagnostics.shared.event("Report shortcut", "Command-Shift-F12 unavailable (\(result))", suspected: true)
      }
    }
    // Carbon normally broadcasts a global hot key to every registrant.
    // Claim this combination alone so a second launcher cannot steal focus
    // while Sidekick records. Keep the old key if a new choice is unavailable.
    var ref: EventHotKeyRef?
    guard installedHandler,
      RegisterEventHotKey(
        UInt32(kVK_Space), choice.carbonModifiers,
        EventHotKeyID(signature: 0x7961_7021, id: choice.eventID), GetApplicationEventTarget(),
        UInt32(kEventHotKeyExclusive), &ref) == noErr, let ref
    else {
      session.shortcut = hotkey != nil
      session.shortcutIssue = "\(choice.spokenName) is unavailable. Choose another shortcut."
      return
    }
    if let hotkey, UnregisterEventHotKey(hotkey) != noErr {
      UnregisterEventHotKey(ref)
      session.shortcutIssue = "Couldn’t change the shortcut. Try again."
      return
    }
    hotkey = ref
    session.gesture.reset(releaseKey: true)
    session.shortcutIssue = nil
    session.shortcut = true
    if session.binding != choice {
      session.binding = choice
      UserDefaults.standard.set(choice.rawValue, forKey: DictationShortcut.defaultsKey)
    }
  }

  // Register only specific shortcuts. Keep a held Return registered until its
  // key-up, so its auto-repeat cannot submit a message after dictation ends.
  private func handleHotKey(_ id: UInt32, down: Bool, at time: TimeInterval) {
    if id == Self.reportID {
      if down && !reportKeyDown { reportIssue() }
      reportKeyDown = down
      return
    }
    if id == session.binding.eventID, hotkey != nil {
      if session.liveMode && (!down || !selectMode(false)) { return }
      guard session.phase != .retry else { return }
      session.key(down: down, at: time)
      return
    }
    guard temporary[id] != nil else { return }
    if !down {
      releaseKey(id)
      return
    }
    guard pressed.insert(id).inserted else { return }
    releaseTimers[id] = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      if !Task.isCancelled { self?.releaseKey(id) }
    }
    switch id {
    case 2, 3: session.completeFromReturn()
    case 4: session.cancel()
    default: break
    }
  }

  private func releaseKey(_ id: UInt32) {
    pressed.remove(id)
    releaseTimers.removeValue(forKey: id)?.cancel()
    updateTemporaryKeys()
  }

  private func updateTemporaryKeys() {
    let recording = session.phase == .listening || session.phase == .preparing
    var unavailable = false
    for (id, code) in [(UInt32(2), kVK_Return), (3, kVK_ANSI_KeypadEnter), (4, kVK_Escape)] {
      // Native input receives Return through IMK. Direct typing must intercept
      // the physical key until its insertion has been verified.
      let required = !session.liveMode && (id == 4
        ? recording || session.phase == .finishing : recording && !ReturnKey.shared.usesNativeReturn)
      if required && temporary[id] == nil {
        var key: EventHotKeyRef?
        let result = RegisterEventHotKey(
          UInt32(code), 0, EventHotKeyID(signature: 0x7961_7021, id: id),
          GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &key)
        if result == noErr, let key {
          temporary[id] = key
        } else {
          unavailable = true
        }
      } else if !required, !pressed.contains(id), let key = temporary.removeValue(forKey: id) {
        UnregisterEventHotKey(key)
      }
    }
    if session.keysUnavailable != unavailable { session.keysUnavailable = unavailable }
  }

  func update() {
    let recording = session.phase == .listening
    refreshCompanion()
    if recording && !session.liveMode {
      ReturnKey.shared.start(session)
    } else {
      ReturnKey.shared.stop()
      if session.phase == .preparing && !session.liveMode { hideDashboard() }
      session.returnPending = !session.liveMode && session.phase == .preparing && ReturnKey.canPrepare
    }
    updateTemporaryKeys()
    refreshRecorder()
  }

  func refreshRecorder() {
    guard let panel else { return }
    if (session.phase == .ready && !panel.standaloneLive) || session.phase == .loading ||
        (session.phase == .error && setupWindow != nil) {
      panel.orderOut(nil)
      return
    }
    if panel.isVisible && (session.phase == .finishing || panel.needsLayoutChange(companion.frame.width)) { placeRecorder() }
    if !panel.isVisible {
      placeRecorder()
      panel.orderFrontRegardless()
    }
  }

  static func showsMenu(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
    type == .rightMouseUp || (type == .leftMouseUp && modifiers.contains(.control))
  }

  @objc private func statusClick(_ button: NSStatusBarButton) {
    guard let event = NSApp.currentEvent,
      Self.showsMenu(event.type, modifiers: event.modifierFlags)
    else {
      toggleDashboard()
      return
    }
    let menu = statusMenu(canCheck: updates?.updater.canCheckForUpdates ?? false)
    NSMenu.popUpContextMenu(menu, with: event, for: button)
  }

  private func openSetup() {
    if let setupWindow {
      NSApp.activate(ignoringOtherApps: true)
      setupWindow.makeKeyAndOrderFront(nil)
      return
    }
    guard !live.active, !session.busy || session.phase == .loading else {
      let alert = NSAlert()
      alert.messageText = "Finish your current session before opening setup."
      alert.runModal()
      return
    }
    window?.orderOut(nil)
    let wizard = SetupView(session: session, models: live.models, voice: voice) { [weak self] in
      UserDefaults.standard.set(true, forKey: "completedSetupV2")
      self?.setupWindow?.close()
      self?.show()
    }
    let guide = NSWindow(contentViewController: NSHostingController(rootView: wizard))
    guide.styleMask = [.titled, .closable, .fullSizeContentView]
    guide.title = "Set up Sidekick"
    guide.titlebarAppearsTransparent = true
    guide.titleVisibility = .hidden
    guide.isReleasedWhenClosed = false
    guide.delegate = self
    guide.setContentSize(Metrics.setup)
    guide.center()
    setupWindow = guide
    if session.phase == .error { panel.orderOut(nil) }
    NSApp.activate(ignoringOtherApps: true)
    guide.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    guard let guide = notification.object as? NSWindow, guide === setupWindow else { return }
    setupWindow = nil
    companion.show()
  }

  func toggleDashboard() {
    if setupWindow != nil { openSetup(); return }
    if let window, Self.dashboardCloses(visible: window.isVisible, onActiveSpace: window.isOnActiveSpace,
                                        miniaturized: window.isMiniaturized,
                                        inFront: windowInFront(window)) {
      window.close()
    } else {
      settings()
    }
  }

  /// A click on the menu bar icon hides the window only when it is the one
  /// in front. A window left open behind other apps' windows (Sidekick is
  /// an accessory app, so it is "visible" there) is brought forward instead:
  /// closing it made the first click look ignored.
  static func dashboardCloses(visible: Bool, onActiveSpace: Bool, miniaturized: Bool, inFront: Bool) -> Bool {
    visible && onActiveSpace && !miniaturized && inFront
  }

  /// Whether the dashboard is the window the user sees in front. Replaceable in checks.
  var windowInFront: (NSWindow) -> Bool = { window in
    (NSApp.isActive && window.isKeyWindow) || App.topWindow() == window.windowNumber
  }

  /// The frontmost ordinary window on screen, any app's.
  static func topWindow() -> Int? {
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] else { return nil }
    return info.first { ($0[kCGWindowLayer as String] as? Int) == 0 }?[kCGWindowNumber as String] as? Int
  }

  func statusMenu(canCheck: Bool) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    func add(_ name: String, _ action: Selector, _ key: String = "") {
      let row = menu.addItem(withTitle: name, action: action, keyEquivalent: key)
      row.target = self
    }
    add("Settings…", #selector(settings), ",")
    add("Check for Updates…", #selector(check))
    menu.items.last?.isEnabled = canCheck
    menu.addItem(.separator())
    add("Report an Issue…", #selector(reportIssue))
    if reportKey != nil {
      menu.items.last?.keyEquivalent = String(UnicodeScalar(NSF12FunctionKey)!)
      menu.items.last?.keyEquivalentModifierMask = [.command, .shift]
    }
    add("Beta Diagnostics…", #selector(openDiagnostics))
    menu.addItem(.separator())
    add("Quit Sidekick", #selector(quit), "q")
    return menu
  }

  func hideDashboard() {
    guard window?.isVisible == true else { return }
    window.orderOut(nil)
    if NSApp.isActive { NSApp.deactivate() }
  }

  @objc private func inputSourcesChanged() {
    session.refreshInput()
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    if !session.busy { session.refreshInput() }
  }

  func applicationWillTerminate(_ notification: Notification) {
    session.flushForInterruption()
    session.cancel()
    live.stop()
    Diagnostics.shared.shutdown()
    if let reportKey { UnregisterEventHotKey(reportKey) }
    if let hotkey { UnregisterEventHotKey(hotkey) }
    for key in temporary.values { UnregisterEventHotKey(key) }
  }

  @objc func reportIssue() { companion.flagIssue() }
  @objc func openDiagnostics() { open(.diagnostics) }

  @objc func wake() {
    reportKeyDown = false
    Insertion.shared.invalidateConnection()
    session.gesture.reset(releaseKey: true)
    for id in pressed { releaseKey(id) }
    if !session.shortcut { register() }
    session.refreshInput()
    history.expire()
  }
  @objc func check() { updates?.checkForUpdates(nil) }
  @objc func insertion() { open(.insertion) }
  @objc func settings() { open(.settings) }
  @objc func show() { open(.home) }
  func open(_ page: Page) {
    if setupWindow != nil { openSetup(); return }
    session.refreshInput()
    navigation.page = page
    history.expire()
    if window == nil {
      window = NSWindow(
        contentViewController: NSHostingController(
          rootView: Dashboard(
            session: session, history: history, navigation: navigation, updates: updates, live: live)))
      window.styleMask = [.titled, .closable, .fullSizeContentView]
      window.titlebarAppearsTransparent = true
      window.titleVisibility = .hidden
      window.title = "Sidekick"
      window.isReleasedWhenClosed = false
      window.center()
    }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    // macOS can decline the activation. Never leave the window behind another app's.
    window.orderFrontRegardless()
  }
  @objc func willSleep() {
    session.flushForInterruption()
    stopActivity()
  }

  @objc func quit() { NSApp.terminate(nil) }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if session.phase != .finishing { show() }
    return true
  }
}
