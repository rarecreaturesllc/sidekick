#if SIDEKICK_LIVE_HARNESS
import AppKit
import AVFoundation
import Combine
import FreefallCore

/// Test-only driver for real Live sessions on a real Mac. Compiled only with
/// -DSIDEKICK_LIVE_HARNESS (scripts/live-harness.sh), never in a release build.
/// It wires the production LiveController and Session exactly as App does, but
/// skips input-method registration, hotkeys, Sparkle and windows. Commands
/// arrive one per line on a FIFO; every state change and diagnostic event is
/// written with a millisecond timestamp to a log. The harness stands in for the
/// user's consent click; it does not touch any macOS permission check.
@MainActor final class LiveHarness {
  static var shared: LiveHarness?
  let live: LiveController
  let session: Session
  weak var app: App?  // the whole app, in "--ui" runs
  let log = Diagnostics.shared
  let started = Date()
  var out: FileHandle
  var continuous = false
  var observers: [AnyCancellable] = []
  var last: [String: String] = [:]
  var printed: [UUID: Int] = [:]

  static func start(_ app: App? = nil) {
    let args = CommandLine.arguments
    func value(_ flag: String) -> String? {
      args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }
    if args.contains("--route") {
      // Pure grammar probe: one utterance per stdin line, no desktop access.
      while let line = readLine() {
        let typed = LiveRouter.route(line)
        let spoken = LiveRouter.route(line, finalSpeech: true)
        func show(_ route: LiveRoute) -> String {
          switch route {
          case .planner: return LivePlanBuilder.readsScreen(line) ? "ANSWER(read)" : LivePlanBuilder.detect(line, route: route) == nil ? "PLANNER" : "OBJECTIVE"
          case .clarify(let note): return (LivePlanBuilder.isQuestion(line) ? "ANSWER(q) " : "CLARIFY ") + note
          case .actions(let a): return "NATIVE " + a.map { "\($0)" }.joined(separator: " · ")
          case .control(let c): return "CONTROL \(c)"
          case .lookup(let n, let f, let e): return "LOOKUP \(n) +\(f.count) explicit=\(e)"
          }
        }
        let a = show(typed), b = show(spoken)
        print("\(line)\t\(a)\(a == b ? "" : "\tSPOKEN: " + b)")
      }
      exit(0)
    }
    guard let fifo = value("--fifo"), let path = value("--log") else {
      print("usage: --live-harness --fifo PATH --log PATH"); exit(2)
    }
    shared = LiveHarness(fifo: fifo, log: path, app: app)
  }

  init(fifo: String, log path: String, app: App?) {
    FileManager.default.createFile(atPath: path, contents: nil)
    out = FileHandle(forWritingAtPath: path)!
    out.seekToEndOfFile()
    log.start()
    log.enabled = true
    log.includeText = true
    self.app = app
    live = app?.live ?? LiveController(diagnostics: log)
    session = app?.session ?? Session()
    if app == nil { wire() } else { report() }
    observe()
    emit("harness", "pid \(getpid()) bundle \(Bundle.main.bundleIdentifier ?? "?") home \(NSHomeDirectory())")
    state()
    let reader = Thread { [weak self] in
      while true {
        guard let handle = FileHandle(forReadingAtPath: fifo) else { sleep(1); continue }
        let data = handle.readDataToEndOfFile()
        handle.closeFile()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
          let text = String(line)
          if text.hasPrefix("approve ") || text == "decline" || text.hasPrefix("probe") {
            // A review alert runs a modal loop from inside a main-queue job,
            // so the main queue is stalled until it ends. Run-loop blocks
            // still run there.
            RunLoop.main.perform(inModes: [.common, .modalPanel]) { MainActor.assumeIsolated { self?.command(text) } }
            CFRunLoopWakeUp(CFRunLoopGetMain())
          } else {
            DispatchQueue.main.async { self?.command(text) }
          }
        }
      }
    }
    reader.start()
    // Report each review alert once, so a test can see what was asked.
    let watch = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let alert = self.live.approval
        if alert !== self.reviewShown {
          self.reviewShown = alert
          if let alert { self.emit("review", alert.messageText + " | " + alert.informativeText) }
        }
      }
    }
    RunLoop.main.add(watch, forMode: .common)
    RunLoop.main.add(watch, forMode: .modalPanel)
  }

  weak var reviewShown: NSAlert?

  /// Read-only: an app's menu bar titles, and the playback menu's items with their state.
  func probeMenu(_ bundle: String) {
    func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
      var v: AnyObject?
      return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    func title(_ e: AXUIElement) -> String { (attr(e, kAXTitleAttribute) as? String) ?? "?" }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else {
      emit("probe-menu", "\(bundle) running=false"); return
    }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 1.5)
    guard let bar = attr(ax, kAXMenuBarAttribute) else { emit("probe-menu", "\(bundle) no menu bar answered"); return }
    let menus = kids(bar as! AXUIElement)
    let items = menus.filter { ["Playback", "Controls"].contains(title($0)) }.flatMap(kids).flatMap(kids)
      .map { "\(title($0))=\((attr($0, kAXEnabledAttribute) as? Bool) == true ? "on" : "off")" }
    emit("probe-menu", "\(bundle) menus=[\(menus.map(title).joined(separator: ", "))] playback=[\(items.joined(separator: ", "))]")
  }

  /// Read-only Accessibility facts about one running app, for independent checks:
  /// window count, focused window title and document URL, tab count.
  func probe(_ bundle: String) {
    func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
      var v: AnyObject?
      return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else {
      emit("probe", "\(bundle) running=false front=\(front)"); return
    }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 1.5)
    let windows = (attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    let focused = attr(ax, kAXFocusedWindowAttribute).map { $0 as! AXUIElement } ?? windows.first
    var title = "-", doc = "-", tabs = -1
    if let w = focused {
      title = (attr(w, kAXTitleAttribute) as? String) ?? "-"
      doc = (attr(w, kAXDocumentAttribute) as? String) ?? "-"
      func tabCount(_ e: AXUIElement, _ depth: Int) -> Int? {
        if (attr(e, kAXRoleAttribute) as? String) == "AXTabGroup" {
          let kids = (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
          return kids.filter { (attr($0, kAXRoleAttribute) as? String) == "AXRadioButton" }.count
        }
        guard depth > 0 else { return nil }
        for k in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { if let n = tabCount(k, depth - 1) { return n } }
        return nil
      }
      tabs = tabCount(w, 4) ?? -1
    }
    emit("probe", "\(bundle) running=true hidden=\(app.isHidden) front=\(front) windows=\(windows.count) tabs=\(tabs) title=\(title) doc=\(doc)")
  }

  func emit(_ kind: String, _ detail: String) {
    let ms = Int(Date().timeIntervalSince(started) * 1000)
    let epoch = Int(Date().timeIntervalSince1970 * 1000)
    let line = "\(epoch)\t\(ms)\t\(kind)\t\(detail.replacingOccurrences(of: "\n", with: " ⏎ "))\n"
    out.write(Data(line.utf8))
  }

  func state() {
    emit("state", [
      "screen=\(CGPreflightScreenCaptureAccess())", "ax=\(AXIsProcessTrusted())",
      "listen=\(CGPreflightListenEventAccess())", "post=\(CGPreflightPostEventAccess())",
      "mic=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)",
      "model=\(live.models.selection.title) ready=\(live.models.isReady)",
      "speech=\(session.prepared)", "consent=\(live.consent)",
      "issue=\(live.listeningIssue ?? "none")", "phase=\(session.phase)",
    ].joined(separator: " "))
  }

  private func wire() {
    live.prepareOperator()
    session.listeningAllowed = { [weak self] in
      guard let self else { return false }
      return self.continuous && self.live.canListen && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
    session.onLiveNotice = { [weak self] in self?.emit("notice", $0) }
    live.onFailedTurn = { [weak self] id in
      guard let self, self.live.mode == .drive else { return }
      self.session.destinationFailed(id)
    }
    session.liveFailureOwner = { [weak self] in self?.live.speechOwner }
    live.pendingWaitSpeech = { [weak self] in self?.session.pendingWaitSpeech }
    live.onCancelPendingSpeech = { [weak self] in self?.session.revokePendingLiveActions() }
    session.onLiveVoiceOnset = { [weak self] in self?.live.observation.interact() }
    session.onLivePreview = { [weak self] in self?.live.interruptAnswer(for: $0) }
    session.liveReplySnapshot = { [weak self] in self?.live.activeSpokenReplies() ?? [] }
    session.onLiveTurn = { [weak self] text in
      guard let self, self.session.liveMode, self.continuous else { return }
      self.emit("heard", text)
      self.live.send(text, diagnosticID: self.session.liveTurnID, capturedReplies: self.session.liveTurnReplies)
    }
    live.onResumeListening = { [weak self] in self?.startListening() }
    live.onEndSession = { [weak self] in self?.stopListening() }
    live.idleForTypedCheck = { [weak self] in
      guard let self else { return false }
      return !self.continuous && !self.session.busy && !self.session.queued && self.session.phase != .retry
    }
    live.onRequestLive = { [weak self] in
      guard let self else { return false }
      self.session.liveMode = true
      return true
    }
    live.onFinished = { [weak self] success in
      guard let self else { return }
      if !success { self.session.revokePendingLiveActions() }
      else if !self.live.currentRequestSpoken { self.session.completedManualTurn() }
      self.emit("finished", "success=\(success) status=\(self.live.status) answer=\(self.live.answer)")
    }
    session.onCancelLiveAction = { [weak self] in
      guard let self, self.session.liveMode, self.continuous else { return }
      self.live.handleControl(.cancel)
    }
    session.onPauseLive = { [weak self] in
      self?.stopListening()
      self?.live.pause()
    }
    session.onEndLive = { [weak self] in
      self?.stopListening()
      self?.live.stop()
    }
  }

  /// The app's own wiring runs; only report how each request ended.
  private func report() {
    let finished = live.onFinished
    live.onFinished = { [weak self] success in
      finished?(success)
      guard let self else { return }
      self.emit("finished", "success=\(success) status=\(self.live.status) answer=\(self.live.answer)")
    }
  }

  private func observe() {
    observers.append(live.objectWillChange.sink { [weak self] _ in
      DispatchQueue.main.async { self?.diff() }
    })
    observers.append(session.objectWillChange.sink { [weak self] _ in
      DispatchQueue.main.async { self?.diff() }
    })
    observers.append(log.$records.sink { [weak self] records in
      DispatchQueue.main.async { self?.events(records) }
    })
  }

  private func diff() {
    let now: [String: String] = [
      "status": live.status, "answer": live.answer, "action": live.actionHint,
      "working": "\(live.working)", "connected": "\(live.connected)", "sharing": "\(live.sharing)",
      "phase": "\(session.phase)", "draft": live.draft,
    ]
    for (key, value) in now.sorted(by: { $0.key < $1.key }) where last[key] != value {
      emit(key, value)
    }
    last = now
  }

  private func events(_ records: [DiagnosticRecord]) {
    for record in records.reversed() {
      let seen = printed[record.id] ?? 0
      guard record.events.count > seen || (seen >= 0 && record.outcome != "In progress" && printed[record.id] != -1) else { continue }
      for event in record.events.dropFirst(max(0, seen)) {
        let ms = Int(event.date.timeIntervalSince(record.started) * 1000)
        emit("trace", "\(record.id.uuidString.prefix(8)) +\(ms)ms \(event.stage)\(event.detail.isEmpty ? "" : ": " + event.detail)\(event.suspected ? " [suspected]" : "")")
      }
      if record.outcome != "In progress" {
        emit("outcome", "\(record.id.uuidString.prefix(8)) \(record.mode): \(record.outcome)")
        printed[record.id] = -1
      } else {
        printed[record.id] = record.events.count
      }
    }
  }

  func startListening() {
    guard session.liveMode, !session.busy, !live.checkingFromSettings else { return }
    guard live.canListen else { emit("blocked", live.listeningIssue ?? "cannot listen"); return }
    guard live.ensureEmergencyStop() else { emit("blocked", live.status); return }
    continuous = true
    live.listening = true
    if session.phase != .listening { session.toggle() }
  }

  func stopListening() {
    continuous = false
    live.listening = false
    if session.liveMode && [.preparing, .listening, .finishing].contains(session.phase) { session.cancel() }
  }

  func command(_ line: String) {
    let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
    guard let verb = parts.first else { return }
    let rest = parts.count > 1 ? parts[1] : ""
    emit("command", line)
    switch verb {
    case "consent":
      // The harness operator stands in for the Start Live click.
      live.mode = .drive
      live.consent = true
      state()
    case "type": live.sendFromSettings(rest)
    case "transcript":
      // A recognized transcript delivered as Session.onLiveTurn would, without audio.
      if let app { app.selectMode(true) } else { session.liveMode = true }
      live.send(rest, diagnosticID: log.begin("Live"), spoken: true, capturedReplies: [])
    case "listen":
      session.liveMode = true
      if rest == "off" { stopListening() } else { startListening() }
    case "control":
      let map: [String: LiveControl] = ["stop": .stop, "cancel": .cancel, "pause": .pause, "resume": .resume]
      if let control = map[rest] { live.handleControl(control) }
    case "state": state()
    case "show": if let app, let page = Page(rawValue: rest) { app.open(page) }
    case "hide": app?.window?.orderOut(nil)
    case "approve", "decline":
      // The operator's click on the review alert of a step the test itself asked for.
      // Approves only the exact step the run script names, never whatever is showing.
      guard let alert = live.approval, alert.buttons.count == 2 else { emit("review", "none pending"); return }
      guard verb == "decline" || alert.informativeText == rest else {
        emit("review", "not approved, text differs: " + alert.informativeText); return
      }
      emit("review", verb + ": " + alert.informativeText)
      // A real click makes the app active first; review() requires that.
      var tries = 0
      func click() {
        guard live.approval === alert else { return }
        if NSApp.isActive || tries >= 30 || verb == "decline" {
          if !NSApp.isActive { emit("review", "app not active after \(tries) tries") }
          alert.buttons[verb == "approve" ? 1 : 0].performClick(nil)
          return
        }
        tries += 1
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)
        let again = Timer(timeInterval: 0.1, repeats: false) { _ in MainActor.assumeIsolated { click() } }
        RunLoop.main.add(again, forMode: .modalPanel)
        RunLoop.main.add(again, forMode: .common)
      }
      click()
    case "probe": probe(rest)
    case "probe-menu": probeMenu(rest)
    case "mode":
      // "dryRun" simulates: the planner plans and nothing is posted to any app.
      guard let mode = InputMode(rawValue: rest) else { emit("error", "unknown mode"); return }
      live.mode = mode
      live.consent = true
      emit("mode", rest)
    case "request":
      // Ordinary system prompts, so the test app appears in Privacy & Security.
      _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
      _ = CGRequestScreenCaptureAccess()
      _ = CGRequestListenEventAccess()
      _ = CGRequestPostEventAccess()
      AVCaptureDevice.requestAccess(for: .audio) { granted in
        DispatchQueue.main.async { self.emit("mic", "granted=\(granted)") }
      }
    case "quit":
      stopListening()
      live.stop()
      log.shutdown()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
    default: emit("error", "unknown command")
    }
  }
}
#endif
