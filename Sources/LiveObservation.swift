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
  /// display. An answer already under way about one of them still stands
  /// while the display followed to keeps `movedTo`: a secure field or a
  /// capture gap there ends that epoch, and these with it.
  private var moved = Set<UUID>()
  private var movedTo: UUID?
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
    final class Began: @unchecked Sendable { var value = false } // capture queue only
    let began = Began()
    let capture = ScreenCapturer(options: config, clock: clock) { frame in
      began.value = true
      history.record(frame)
    }
    capture.onGap = {
      // The stream's own start notice, before its first frame, loses
      // nothing. A secure field or a protected app then still does.
      if !began.value, !IsSecureEventInputEnabled(),
         case .mask = SecureFieldMask.shared.verdict(.screen(front: Apps.frontmost?.processIdentifier)) { return }
      history.invalidate(at: clock.now())
    }
    capture.onError = { [weak self, weak capture] _ in
      Task { @MainActor in
        guard let self, let capture, self.source === capture else { return }
        self.failed()
      }
    }
    source = capture
    Task { await LiveVisualRead.warm() }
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
      let last = epoch
      let earlier = (last == movedTo ? moved : []).union([last])
      stop()
      start(target: "")
      if active { moved = earlier; movedTo = epoch } else { onStop?() }
      return
    }
    source?.interact()
  }

  func valid(_ expected: UUID) -> Bool {
    let now = epoch
    return active && permitted && !IsSecureEventInputEnabled() &&
      (expected == now || (now == movedTo && moved.contains(expected)))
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
    movedTo = nil
    bound = nil
    targetName = ""
  }

  deinit {
    monitor?.cancel()
    source?.stop()
  }
}
