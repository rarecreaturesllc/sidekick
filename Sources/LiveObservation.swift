import AppKit
import Carbon.HIToolbox
import FreefallClient
import FreefallCore

/// Local-only observation, independent of the planner's network lifetime.
/// The owner starts this only while Live sharing is visibly approved.
@MainActor final class LiveObservation {
  private var source: ScreenCapturer?
  private var history = ObservationHistory()
  private var clock = SessionClock()
  private var targetName = ""
  private var bound: ProcessIdentity?
  /// Epochs that ended only because capture followed the pointer to another
  /// display. An answer already under way about one of them still stands.
  private var moved = Set<UUID>()
  private var monitor: Task<Void, Never>?
  var onStop: (() -> Void)?
  var active: Bool { source != nil }
  var epoch: UUID { history.epoch }
  var boundPID: pid_t? { bound?.pid }

  func ageMS(_ frame: CapturedFrame) -> Double? {
    frame.captured.map { clock.ms(since: $0) }
  }

  private var permitted: Bool {
    guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { return false }
    if let bound { return ProcessIdentity.of(bound.pid) == bound }
    return targetName.isEmpty
  }

  func start(target: String) {
    if active && targetName == target && permitted { interact(); return }
    stop()
    guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return }
    var config = CaptureOptions()
    config.excludedBundles = LiveAppCatalog.protectedApps
    config.maxFPS = 10
    config.maxEdge = 1920
    config.adaptive = true
    config.heartbeat = 0.3
    config.jpegQuality = 0.84
    config.mode = .screen
    if target.isEmpty, let display = Displays.containing(Displays.pointer) { config.displayID = display.id }
    if !target.isEmpty {
      guard let app = Apps.find(target), app != .current, !app.isTerminated,
            let bundle = app.bundleIdentifier, !LiveAppCatalog.protectedApps.contains(bundle),
            let identity = ProcessIdentity.of(app.processIdentifier) else { return }
      config.mode = .app
      config.targetApp = String(identity.pid)
      config.targetWait = 0
      bound = identity
    }
    targetName = target
    clock = SessionClock()
    let history = self.history, clock = self.clock
    let capture = ScreenCapturer(options: config, clock: clock) { frame in
      history.record(frame)
    }
    capture.onGap = { history.invalidate(at: clock.now()) }
    capture.onError = { [weak self, weak capture] _ in
      Task { @MainActor in
        guard let self, let capture, self.source === capture else { return }
        self.failed()
      }
    }
    source = capture
    capture.interact()
    monitor = Task { [weak self] in
      do {
        try await capture.start()
        while !Task.isCancelled {
          guard let self, self.source === capture else { return }
          guard self.permitted else { self.failed(); return }
          if IsSecureEventInputEnabled() { history.invalidate(at: clock.now()) }
          _ = history.sample(at: clock.now()) // evict expired frames on quiet screens too
          try await Task.sleep(for: .seconds(1))
        }
      } catch {
        if let self, self.source === capture { self.failed() }
      }
    }
  }

  private func failed() {
    stop()
    onStop?()
  }

  func interact() {
    if let source, targetName.isEmpty, let display = Displays.containing(Displays.pointer),
       display.id != source.options.displayID {
      let earlier = moved.union([epoch])
      stop()
      start(target: "")
      if active { moved = earlier } else { onStop?() }
      return
    }
    source?.interact()
  }

  func valid(_ expected: UUID) -> Bool {
    active && permitted && !IsSecureEventInputEnabled() && (expected == epoch || moved.contains(expected))
  }

  func sample(target: String) async -> (current: CapturedFrame, previous: CapturedFrame?, epoch: UUID)? {
    interact()
    guard let capture = source, target == targetName else { return nil }
    // Cold ScreenCaptureKit startup and the first secure-field scan can
    // exceed a heartbeat. Give startup more time, never relax frame age.
    let deadline = clock.now() + (clock.now() < 2 ? 2 : 0.5)
    var nextRequest = 0.0
    repeat {
      guard source === capture, !Task.isCancelled else { return nil }
      guard permitted else { failed(); return nil }
      guard !IsSecureEventInputEnabled() else { history.invalidate(at: clock.now()); return nil }
      let now = clock.now()
      if let latest = history.sample(at: now) {
        return latest
      }
      if now >= nextRequest {
        capture.interact(refresh: true)
        nextRequest = now + 0.15
      }
      do { try await Task.sleep(for: .milliseconds(12)) } catch { return nil }
    } while clock.now() < deadline
    return nil
  }

  func stop() {
    monitor?.cancel()
    monitor = nil
    source?.stop()
    source = nil
    history = ObservationHistory()
    moved = []
    bound = nil
    targetName = ""
  }

  deinit {
    monitor?.cancel()
    source?.stop()
  }
}
