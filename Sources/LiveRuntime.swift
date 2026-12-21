import AppKit
import Carbon.HIToolbox
import FreefallClient
import FreefallCore
import IOKit.pwr_mgt

/// No prompts, window titles, typed text, filenames, coordinates or screenshots.
struct LivePerformance: Codable, Sendable {
  enum Path: String { case control, native, contextual, planner, clarification, objective, localAnswer }
  struct Distribution: Codable, Sendable {
    var count = 0
    var values: [Double] = []
    mutating func add(_ milliseconds: Double) {
      guard milliseconds.isFinite, milliseconds >= 0 else { return }
      let ms = (milliseconds * 1000).rounded() / 1000
      if values.count < 1024 { values.append(ms) }
      else { values[count % 1024] = ms }
      count += 1
    }
    var percentiles: [Double] {
      let sample = values.sorted()
      guard !sample.isEmpty else { return [] }
      return [0.50, 0.95, 0.99].map { sample[Int(ceil(Double(sample.count) * $0)) - 1] }
    }
  }
  private(set) var requests: [String: Int] = [:]
  private(set) var actions: [String: Int] = [:]
  private(set) var unsupported: [String: Int] = [:]
  private(set) var durations: [String: Distribution] = [:]
  /// Planner frame checks: stale_target reasons and commands that ran only
  /// because of changed cells (codes only).
  private(set) var frameChecks: [String: Int] = [:]
  /// The largest display-time lead of a screen frame (ms), and the most
  /// frames one session dropped for leading by more than the clamp.
  private(set) var displayLeadMS = 0.0
  private(set) var displayLeadDrops = 0
  var fallbacks = 0
  var verified = 0
  var unverified = 0
  var failed = 0
  var inferenceCalls = 0

  static func now() -> Double { ProcessInfo.processInfo.systemUptime }
  static func ms(_ from: Double) -> Double { max(0, (now() - from) * 1000) }

  /// Counts a planner command's frame check from its local diagnostic.
  mutating func frameCheck(error: String?, diagnostic: String?) {
    guard let diagnostic else { return }
    let parts = diagnostic.components(separatedBy: " · ")
    if parts.contains("region_cells_passed") { frameChecks["region_cells_passed", default: 0] += 1 }
    if error == "stale_target", let reason = parts.first?.prefix(while: { $0 != ":" }), !reason.isEmpty {
      frameChecks["stale:" + reason.prefix(40), default: 0] += 1
    }
  }

  /// Keeps the largest display lead a session reported (seconds, drops).
  mutating func displayLead(_ lead: (max: Double, drops: Int)) {
    displayLeadMS = max(displayLeadMS, lead.max * 1000)
    displayLeadDrops = max(displayLeadDrops, lead.drops)
  }

  mutating func measure(_ stage: String, _ ms: Double) {
    durations[stage, default: Distribution()].add(ms)
  }
  mutating func routed(_ path: Path, ms: Double) {
    requests[path.rawValue, default: 0] += 1
    measure("classification", ms)
  }
  mutating func completed(_ action: LiveAction, result: LiveNativeResult) {
    let id = action.descriptor.id
    actions[id, default: 0] += 1
    switch result.status {
    case .verified: verified += 1
    case .dispatched: unverified += 1
    case .unsupported: unsupported[id, default: 0] += 1; failed += 1
    case .denied, .uncertain: failed += 1
    }
    measure("context", result.contextMS)
    measure("dispatch", result.dispatchMS)
    measure("verification", result.verifyMS)
  }
  var summary: String {
    var rows = ["Live since launch · \(requests.values.reduce(0,+)) requests",
      requests.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · "),
      "Actions · \(verified) verified · \(unverified) sent without proof · \(failed) unsuccessful",
      "Planner fallbacks \(fallbacks) · observed model calls \(inferenceCalls)"]
    if !frameChecks.isEmpty {
      rows.append("Frame checks · " + frameChecks.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        .joined(separator: " · "))
    }
    if displayLeadMS > 0 {
      rows.append(String(format: "Capture · largest display lead %.1f ms", displayLeadMS)
        + (displayLeadDrops > 0 ? " · up to \(displayLeadDrops) frames dropped ahead in one session" : ""))
    }
    if !unsupported.isEmpty {
      rows.append("Unsupported · " + unsupported.sorted { $0.value > $1.value }.prefix(6)
        .map { "\($0.key) \($0.value)" }.joined(separator: " · "))
    }
    for (stage, distribution) in durations.sorted(by: { $0.key < $1.key }) {
      rows.append("\(stage) ms (p50/95/99) · " + distribution.percentiles.map {
        String(format: "%.3f", $0)
      }.joined(separator: " / ") + " · n=\(distribution.count)")
    }
    return rows.filter { !$0.isEmpty }.joined(separator: "\n")
  }
}

/// A lease is held only for explicitly authorized work. An idle-system assertion
/// cannot unlock the Mac, prevent lid sleep, or override a manual sleep request.
@MainActor final class LiveWakeLease {
  private var assertion: IOPMAssertionID = 0
  private var expiry: Task<Void, Never>?
  var active: Bool { assertion != 0 }
  @discardableResult func acquire(until end: Date) -> Bool {
    release()
    let remaining = end.timeIntervalSinceNow
    guard remaining > 0, remaining.isFinite else { return false }
    var a: IOPMAssertionID = 0
    let status = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
      IOPMAssertionLevel(kIOPMAssertionLevelOn), "Sidekick Live authorized objective" as CFString, &a)
    guard status == kIOReturnSuccess else { return false }
    assertion = a
    IOPMAssertionSetProperty(a, kIOPMAssertionTimeoutKey as CFString, NSNumber(value: ceil(remaining)))
    expiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
      self?.release()
    }
    return true
  }
  func release() {
    expiry?.cancel()
    expiry = nil
    if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
  }
  deinit {
    expiry?.cancel()
    if assertion != 0 { IOPMAssertionRelease(assertion) }
  }
}

/// The planner normally owns the emergency tap. Native and queued operations
/// must have the same protection even while no Freefall connection exists.
@MainActor final class LiveGuard {
  private var tap: UserInputTap?
  private var tapGeneration = UUID()
  private var localKeys: Any?
  private var localEscape = KillSwitch()
  private var interruption: UUID?
  private var emergency = false
  var emergencyPending: Bool { emergency }
  var interruptionPending: Bool { interruption != nil }

  func cancelPendingInterruption() {
    interruption = nil
    emergency = false
  }

  // Only double Escape interrupts. Other user input never cancels a task:
  // actions wait for the user to pause instead (`waitForUserPause`).
  private func scheduleInterruption() {
    emergency = true
    guard interruption == nil else { return }
    let ticket = UUID()
    interruption = ticket
    DispatchQueue.main.async { [weak self] in
      guard let self, self.interruption == ticket else { return }
      self.cancelPendingInterruption()
      if self.canStop() { self.onEmergency?() }
    }
  }
  /// Seconds without user input before a native action is dispatched, and
  /// the longest an action waits for that pause.
  static let pauseIdle = 0.5
  static let pauseLimit = 120.0
  /// A wait this long says it is waiting for the user.
  static let pauseNotice = 1.0
  /// How long the notice before a sensitive action with no spoken undo stays
  /// up (close window, save, rename, new folder). 0 removes the notice.
  static let noticeSeconds = 1.5
  static let waitingForPause = "Waiting for you to pause"
  static let unfinishedWhileActive = "Task unfinished. Waiting for you to pause took too long."
  /// A native action stopped before its first event because the user was
  /// using the mouse or keyboard: nothing happened, so it may run again in
  /// the next pause.
  static let stoppedForUser = "Not done yet: you were using the mouse or keyboard."
  /// The same after part of the action had happened: never repeated.
  static let partlyForUser = "You used the mouse or keyboard while Live acted, so it stopped part way. Check the app before trying again."
  let clock = SessionClock()
  private var lastInput = -Double.infinity
  /// When the user last pressed Escape, set from the input tap's own thread
  /// so a read right before dispatch sees an Esc from the last moment.
  final class EscapeTime: @unchecked Sendable {
    private let lock = NSLock()
    private var time = -Double.infinity
    func mark(_ t: Double) { lock.withLock { time = max(time, t) } }
    var value: Double { lock.withLock { time } }
  }
  private let lastEscape = EscapeTime()
  /// The user pressed Escape at or after `t` (session clock).
  func escapedSince(_ t: Double) -> Bool { lastEscape.value >= t }
  /// Seconds since the user last used the mouse or keyboard (while the tap runs).
  var userIdle: Double { clock.now() - lastInput }
  /// The user used the mouse or keyboard within `pauseIdle`.
  var userActive: Bool { userIdle < Self.pauseIdle }
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  private var pressure: DispatchSourceMemoryPressure?
  private(set) var locked = false
  var onEmergency: (() -> Void)?
  var canStop: () -> Bool = { false }
  var onInterruption: ((String) -> Void)?
  var onMemoryPressure: (() -> Void)?
  var takesInput: () -> Bool = { false }

  var desktopAvailable: Bool {
    !interruptionPending && !locked && !IsSecureEventInputEnabled()
  }

  func watch() {
    guard observers.isEmpty else { return }
    // AppKit can receive window-directed key events which never reach a
    // session event tap. Keep separate counters so a single physical Escape
    // observed by both layers cannot count twice. Never swallow the key.
    localKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      if event.keyCode == 53, !event.isARepeat, !InjectedInput.isOurs(event.cgEvent) {
        MainActor.assumeIsolated { self?.localEscapePressed(at: ProcessInfo.processInfo.systemUptime) }
      }
      return event
    }
    let center = NSWorkspace.shared.notificationCenter
    for event in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
      observers.append((center, center.addObserver(forName: event, object: nil, queue: .main) {
        [weak self] _ in MainActor.assumeIsolated {
          self?.onInterruption?("Mac sleeping or user session changed")
        }
      }))
    }
    let distributedCenter = DistributedNotificationCenter.default()
    for (name, isLocked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
      let token = distributedCenter.addObserver(forName: Notification.Name(name), object: nil, queue: .main) {
        [weak self] _ in MainActor.assumeIsolated {
          self?.locked = isLocked
          if isLocked { self?.onInterruption?("Screen locked") }
        }
      }
      observers.append((distributedCenter, token))
    }
    let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    monitor.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.onMemoryPressure?() }
    }
    pressure = monitor
    monitor.resume()
  }

  func start() -> Bool {
    if tap != nil { return true }
    let device = configuredTap()
    guard device.start() else { return false }
    tap = device
    return true
  }

  /// Construct the same arbiter for the hardware tap and offline input tests.
  /// Construction alone neither observes nor posts system events.
  func configuredTap() -> UserInputTap {
    let device = UserInputTap(clock: clock)
    device.tolerance = .assistive
    device.agentBusy = { [weak self] in self?.takesInput() == true }
    device.onEscape = { [escapes = lastEscape, clock] in escapes.mark(clock.now()) }
    device.onActivity = { [weak self, tapGeneration] input in
      guard let self, self.tapGeneration == tapGeneration else { return }
      self.lastInput = max(self.lastInput, input.time)
    }
    device.onDecision = { [weak self, tapGeneration] decision, input in
      guard self?.tapGeneration == tapGeneration, !input.isOurs, decision == .killAll else { return }
      // Do not mutate the event tap's storage during its own callback.
      self?.scheduleInterruption()
    }
    return device
  }
  func localEscapePressed(at time: TimeInterval) {
    lastEscape.mark(clock.now())
    guard canStop() else { localEscape.reset(); return }
    if localEscape.onEscape(at: time) {
      scheduleInterruption()
    }
  }

  func stop() {
    tapGeneration = UUID()
    localEscape.reset()
    tap?.stop()
    tap = nil
  }
  deinit {
    if let localKeys { NSEvent.removeMonitor(localKeys) }
    pressure?.cancel()
    for (center, token) in observers { center.removeObserver(token) }
    tap?.stop()
  }
}
