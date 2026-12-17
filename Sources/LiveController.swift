import AppKit
@preconcurrency import FreefallClient
import FreefallCore
import SwiftUI

/// One owner-authenticated planner session per Live conversation. Sidekick
/// finalizes speech locally. Freefall receives only text, never microphone PCM.
@MainActor final class LiveController: ObservableObject {
  @Published private(set) var status = "Ready"
  @Published private(set) var working = false
  @Published private(set) var sharing = false
  @Published private(set) var connected = false
  @Published private(set) var answer = ""
  @Published var draft = ""
  let models = LocalModelManager()
  let sound = LiveSound()
  private var audioFolder: URL?
  private var audioStart: Task<Void, Never>?
  @Published var includeAudio = false { didSet { consent = false } }
  @Published var cloudEnabled = false {
    didSet {
      if !cloudEnabled && requiresKey {
        if active { stop() }
        provider = "On this Mac"
      }
      consent = false
    }
  }
  private let diagnostics: Diagnostics
  init(diagnostics: Diagnostics? = nil) {
    self.diagnostics = diagnostics ?? .shared
    models.changed = { [weak self] in
      self?.includeAudio = false
      self?.objectWillChange.send()
    }
  }
  @Published var provider = "On this Mac" {
    didSet {
      guard provider != oldValue else { return }
      includeAudio = false
      apiKey = ""
      model = ""
      consent = false
    }
  }
  @Published var apiKey = ""
  @Published var model = "" { didSet { consent = false } }
  @Published var mode: InputMode = .drive { didSet { consent = false } }
  @Published var target = "" { didSet { consent = false } }
  @Published var consent = false {
    didSet {
      guard consent != oldValue else { return }
      if !consent { stop() }
      else { notifyIfReady() }
    }
  }
  var onListeningReady: (() -> Void)?
  var canListen: Bool { listeningIssue == nil }
  var listeningIssue: String? {
    if demo { return nil }
    if !allowsProvider { return "Choose a provider in Live settings." }
    if builtIn && !models.isReady { return "Download your model in Live settings." }
    if requiresKey && apiKey.isEmpty { return "Enter your provider key in Live settings." }
    if !CGPreflightScreenCaptureAccess() { return "Allow Screen Recording in Live settings." }
    if !AXIsProcessTrusted() { return "Allow \(ControlPermission.name()) in Live settings." }
    if mode == .drive && !CGPreflightListenEventAccess() {
      return "Allow Input Monitoring for Drive in Live settings."
    }
    if !consent { return "Approve sharing and controls in Live settings to begin." }
    return nil
  }

  private func notifyIfReady() {
    Task { @MainActor [weak self] in
      guard let self, self.canListen else { return }
      self.onListeningReady?()
    }
  }

  // Only a deliberate entry into Live can bring up this disclosure.
  func requestConsent() {
    guard !demo, !consent, !active, allowsProvider, (!builtIn || models.isReady),
      !requiresKey || !apiKey.isEmpty, CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(),
      mode != .drive || CGPreflightListenEventAccess(), NSApp.modalWindow == nil else { return }
    let alert = NSAlert()
    alert.messageText = mode == .drive ? "Allow Live to control your Mac?" : "Start Live?"
    alert.informativeText = disclosure + " Live listens continuously while selected. Switch to Dictation or press Stop to end. This approval lasts for this launch and these settings."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Start Live")
    let previous = NSWorkspace.shared.frontmostApplication
    NSApp.activate(ignoringOtherApps: true)
    let result = alert.runModal()
    if let previous, previous != .current, NSApp.isActive { previous.activate(options: []) }
    if result == .alertSecondButtonReturn && !InjectedInput.shared.posting
      && !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent) { consent = true }
  }

  @Published var speak = false
  var onClick: ((CGPoint) -> Void)?
  var onEndSession: (() -> Void)?
  var onRequestLive: (() -> Bool)?
  var onFinished: ((Bool) -> Void)?

  private var brain: BrainProcess?
  private var client: ClientSession?
  private var generation = UUID()
  private var timeout: Task<Void, Never>?
  private var approval: NSAlert?
  private var pending: String?
  private var queue: [(text: String, id: UUID)] = []
  private var lastSpoken: (text: String, until: TimeInterval)?
  private var actionFailed = false

  private func discardQueue(_ reason: String) {
    for request in queue {
      diagnostics.event("Queued request cancelled", reason, id: request.id)
      diagnostics.finish(request.id, "Cancelled")
    }
    queue.removeAll()
  }

  private func nextRequest() {
    guard !queue.isEmpty, !working else { return }
    let request = queue.removeFirst()
    send(request.text, diagnosticID: request.id)
  }

  private var processing = false
  var builtIn: Bool { provider == "On this Mac" }
  var service: BrainLaunch.Provider { BrainLaunch.provider(named: builtIn ? "Local" : provider) }
  var allowsProvider: Bool {
    builtIn || demo || (cloudEnabled && requiresKey && service.name == provider)
  }
  var usesAudio: Bool { builtIn && models.selection.files.hasAudio && includeAudio }
  var providerSpec: String {
    builtIn ? "mlx:" + models.directory.path : BrainLaunch.spec(provider: provider, model: demo ? "" : model)
  }
  var demo: Bool { service.scripted }
  var targetName: String { target.trimmingCharacters(in: .whitespacesAndNewlines) }
  var active: Bool { working || connected }
  var requiresKey: Bool { service.keyAccount != nil }
  var controlEnabled: Bool { !demo && mode != .dryRun }
  var disclosure: String {
    let area = targetName.isEmpty ? "my whole display" : "only \(targetName)"
    let host = builtIn ? "Gemma on this Mac" : provider
    let control = mode == .drive ? "move my pointer and type" : "act in apps"
    return "Share \(area), accessibility context and requests with \(host) until stopped."
      + (usesAudio ? (targetName.isEmpty ? " Include audio from all other apps." : " Include this app’s audio.") : "")
      + (controlEnabled ? " Allow Sidekick to \(control)." : " Simulate actions only.")
  }

  private var turnID: UUID?
  private var turnStarted = ProcessInfo.processInfo.systemUptime
  private var lastRequest: (hash: Int, at: TimeInterval)?
  private var actionWindow: [Int] = []
  private var loopDetected = false
  private var slowTurn: Task<Void, Never>?

  private func trace(_ stage: String, _ detail: String = "", suspected: Bool = false) {
    guard let turnID else { return }
    diagnostics.event(stage, detail, id: turnID, suspected: suspected)
  }

  private func finishTrace(_ outcome: String, suspected: Bool = false) {
    slowTurn?.cancel()
    slowTurn = nil
    guard let turnID else { return }
    let ms = Int((ProcessInfo.processInfo.systemUptime - turnStarted) * 1000)
    trace("Live ended", "\(outcome) · \(ms) ms", suspected: suspected)
    diagnostics.finish(turnID, outcome)
    self.turnID = nil
  }

  // Match three cycles of one to four actions. Keep only process-local hashes,
  // never persist command arguments, text typed by the planner or screen data.
  private func recordAction(_ command: WireCommand, _ result: ExecOutcome) {
    guard turnID != nil else { return }
    let parsed = CommandParser.parse(command.line)?.command
    let verb = parsed?.verb ?? "action"
    var detail = "\(verb) via \(result.via)"
    if result.via != "dry-run", let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
      detail += " · frontmost \(front)"
    }
    if let n = parsed?.element { detail += " · element #\(n)" }
    if let point = result.cursor {
      detail += String(format: " · (%.0f, %.0f)", Double(point.x), Double(point.y))
    }
    if !result.ok {
      let code = result.error?.prefix { $0.isLowercase || $0 == "_" }.prefix(48) ?? ""
      detail += code.isEmpty ? " · failed" : " · \(code)"
    }
    if !result.ok { actionFailed = true }
    trace(result.ok ? (result.via == "dry-run" ? "Action simulated" : "Action executed") : "Action failed", detail, suspected: !result.ok)
    guard !loopDetected, let parsed, !parsed.isGuideSafe, verb != "scroll" else { return }
    actionWindow.append(command.line.hashValue)
    if actionWindow.count > 12 { actionWindow.removeFirst() }
    for length in 1...4 where actionWindow.count >= length * 3 {
      let cycle = actionWindow.suffix(length)
      if cycle.elementsEqual(actionWindow.dropLast(length).suffix(length)),
         cycle.elementsEqual(actionWindow.dropLast(2 * length).suffix(length)) {
        loopDetected = true
        trace("Possible action loop", "\(length) action(s) repeated three times", suspected: true)
        break
      }
    }
  }

  func send(_ text: String, diagnosticID: UUID? = nil) {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return }
    let log = diagnostics
    let requestID = diagnosticID ?? log.begin("Live")
    if diagnosticID != nil, speak, let echo = lastSpoken, echo.until > ProcessInfo.processInfo.systemUptime {
      func words(_ s: String) -> String {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
      }
      let recognized = words(value)
      if !recognized.isEmpty && (" " + words(echo.text) + " ").contains(" " + recognized + " ") {
        log.finish(requestID, "Ignored spoken reply")
        return
      }
    }
    if working {
      guard queue.count < 8 else {
        draft = value
        log.event("Queue full", "Request left in draft", id: requestID, suspected: true)
        log.finish(requestID, "Busy")
        return
      }
      queue.append((value, requestID))
      log.event("Queued behind current action", id: requestID)
      return
    }
    actionFailed = false
    turnID = requestID
    turnStarted = ProcessInfo.processInfo.systemUptime
    actionWindow.removeAll()
    loopDetected = false
    let modelName = builtIn ? models.selection.title : service.defaultModel
    let configuration = (demo ? InputMode.dryRun : mode).rawValue
    let scope = demo ? "blank" : targetName.isEmpty ? "display" : "app"
    trace("Live request", "\(provider) · \(model.isEmpty ? modelName : "custom model") · \(configuration) · \(scope) · audio \(usesAudio)")
    if log.includeText && diagnosticID == nil { trace("Typed request", value) }
    if log.enabled {
      let hash = value.lowercased().filter { $0.isLetter || $0.isNumber }.hashValue
      if let lastRequest, lastRequest.hash == hash, turnStarted - lastRequest.at < 90 {
        trace("Repeated request", "Same Live request within 90 seconds", suspected: true)
      }
      lastRequest = (hash, turnStarted)
    }
    func blocked(_ reason: String) {
      draft = value
      status = reason
      finishTrace(reason, suspected: true)
      discardQueue(reason)
    }
    guard demo || consent else { blocked("Choose what to share in Live settings"); return }
    guard allowsProvider else { blocked("Choose an enabled provider"); return }
    if builtIn {
      models.refresh()
      guard models.isReady else { blocked("Download a local model in Live settings"); return }
    }
    guard onRequestLive?() == true else { blocked("Could not switch to Live"); return }
    guard !requiresKey || !apiKey.isEmpty else { blocked("Enter a \(provider) key in Live settings"); return }
    guard demo || CGPreflightScreenCaptureAccess() else { blocked("Allow Screen Recording in Live settings"); return }
    guard demo || AXIsProcessTrusted() else { blocked("Allow \(ControlPermission.name()) in Live settings"); return }
    guard demo || mode != .drive || CGPreflightListenEventAccess() else {
      blocked("Allow Input Monitoring for Drive or choose Simulate")
      return
    }
    if draft == text { draft = "" }
    working = true
    answer = ""
    if let client, connected {
      processing = true
      status = "Thinking"
      submit(value, to: client)
      return
    }
    pending = value
    status = "Starting Live"
    let id = UUID()
    generation = id
    let process = BrainProcess()
    brain = process
    let dev = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Freefall/.venv/bin/python")
    let bundled = BrainLaunch.bundledPython(bundlePath: Bundle.main.bundlePath)
    guard FileManager.default.isExecutableFile(atPath: bundled)
      || (Bundle.main.bundleURL.pathExtension != "app" && FileManager.default.isExecutableFile(atPath: dev.path))
    else { end("Live runtime missing. Rebuild Sidekick with the bundled planner."); return }
    process.install = BrainLaunch.Install(python: dev.path)
    let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Logs/Sidekick")
    try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    process.logURL = logs.appendingPathComponent("planner.log")
    // Do not inherit a separate Freefall installation's provider, logs or endpoints.
    process.baseEnvironment = process.baseEnvironment.filter {
      ["PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME"].contains($0.key)
    }
    process.baseEnvironment["FREEFALL_DATA_DIR"] = URL.applicationSupportDirectory.appending(path: "Sidekick/Planner").path
    process.baseEnvironment["HF_HOME"] = URL.cachesDirectory.appending(path: "com.rarecreaturesllc.inputmethod.sidekick/HuggingFace").path
    let config = FileManager.default.temporaryDirectory.appendingPathComponent("sidekick-\(id).toml")
    do { try Data().write(to: config, options: .withoutOverwriting) }
    catch { end(error.localizedDescription); return }
    let spec = providerSpec
    if builtIn {
      process.baseEnvironment["HF_HUB_OFFLINE"] = "1"
      process.baseEnvironment["HF_HUB_DISABLE_TELEMETRY"] = "1"
    }
    if usesAudio {
      let folder = FileManager.default.temporaryDirectory.appending(path: "SidekickAudio-\(id)")
      do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
      } catch { try? FileManager.default.removeItem(at: config); end(error.localizedDescription); return }
      audioFolder = folder
      process.baseEnvironment["SIDEKICK_AUDIO_PATH"] = folder.appending(path: "context.wav").path
      audioStart = Task { [weak self] in
        guard let self, self.generation == id else { return }
        do {
          try await self.sound.start(target: self.targetName)
          try await Task.sleep(for: .seconds(2))
          guard self.generation == id else { return }
          self.audioStart = nil
          self.submitFirstTurn()
        } catch {
          if self.generation == id { self.end(error.localizedDescription) }
        }
      }
    }
    let key = service.keyAccount.map { [$0: apiKey] } ?? [:]
    let url = URL(string: "ws://127.0.0.1:\(Int.random(in: 49152...65535))/v1/session")!
    let args = ["--config", config.path, "--provider", spec, "--decider", "local", "--stt", "off", "--only-named-hosted"]
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(40))
      guard !Task.isCancelled, self?.generation == id else { return }
      self?.end("Live timed out waiting for the first frame.")
    }
    process.ensure(brainURL: url.absoluteString, providerSpec: spec, arguments: args, keys: { key }) {
      [weak self] outcome in
      try? FileManager.default.removeItem(at: config)
      guard let self, self.generation == id else { return }
      if case .failed(let reason) = outcome { self.end(reason); return }
      guard case .started = outcome, let owner = process.ownerConnection(for: url) else {
        self.end("Could not verify the local Live service.")
        return
      }
      self.open(owner)
    }
  }

  private func open(_ owner: (url: URL, token: String)) {
    var config = SessionConfig()
    config.brainURL = owner.url
    config.ownerToken = owner.token
    config.sendsMicrophone = false
    config.mode = demo ? .dryRun : mode
    config.driveConsent = !demo && mode == .drive && consent
    config.captureEnabled = !demo
    config.inputTap = controlEnabled
    config.blankFrames = demo
    config.flyToTargets = false
    config.speech = SpeechSettings(enabled: speak)
    if !demo && !targetName.isEmpty {
      config.targetApp = targetName
      config.captureMode = .app
    }
    let session = ClientSession(config: config)
    client = session
    let id = generation
    session.events.connected = { [weak self] _ in
      guard let self, self.generation == id else { return }
      self.trace("Planner connected")
      self.connected = true
      self.sharing = !self.demo
      self.status = self.demo ? "Simulating" : "Reading screen"
      self.submitFirstTurn()
    }
    session.events.frame = { [weak self] _ in
      guard let self, self.generation == id else { return }
      self.submitFirstTurn()
    }
    session.events.say = { [weak self] text in
      guard let self, self.generation == id else { return }
      if self.speak {
        self.lastSpoken = (text, ProcessInfo.processInfo.systemUptime + min(45, 2 + Double(text.count) / 10))
      }
      self.answer = text
      self.status = text
    }
    session.events.label = { [weak self] event in
      guard let self, self.generation == id, self.pending == nil else { return }
      if self.status != event.known.rawValue { self.trace("Planner state", event.known.rawValue) }
      switch event.known {
      case .thinking, .working, .waiting:
        self.working = true
        self.status = event.label
      case .paused:
        self.end("Paused")
      case .listening, .idle:
        if !self.processing { self.working = false }
      }
    }
    session.events.task = { [weak self] task in
      guard let self, self.generation == id, self.processing else { return }
      if task.state == "stopped" { self.end("Stopped"); return }
      guard task.state == "done" else { return }
      if let folder = self.audioFolder {
        try? FileManager.default.removeItem(at: folder.appending(path: "context.wav"))
      }
      self.processing = false
      self.working = false
      if self.answer.isEmpty {
        self.answer = task.notes?.last ?? (self.controlEnabled ? "Done" : "Simulation complete")
      }
      self.status = self.answer
      if self.actionFailed || self.loopDetected {
        self.status = self.loopDetected ? "Repeated action. Please try again." : "An action failed. Please try again."
        self.answer = self.status
        self.discardQueue(self.status)
        self.finishTrace("Action failed", suspected: true)
        self.onFinished?(false)
      } else {
        self.finishTrace(self.controlEnabled ? "Planner reported done" : "Simulation complete")
        self.onFinished?(true)
        self.nextRequest()
      }
    }
    session.events.axQuery = { [weak self] _, count, ms in
      guard let self, self.generation == id else { return }
      self.trace("Accessibility query", "\(count) elements · \(ms.rounded()) ms")
    }
    session.events.safety = { [weak self] event, finished in
      guard let self, self.generation == id, finished, event.withdrawn == true else { return }
      self.trace("Action withdrawn", "Planner did not send the action", suspected: true)
    }
    session.events.commandDone = { [weak self] command, result in
      guard let self, self.generation == id else { return }
      self.recordAction(command, result)
      guard self.controlEnabled, result.ok, result.via != "dry-run",
        result.via == "ax-press" || result.planned.contains(where: { $0.kind == .mouseDown }),
        let point = result.cursor, let screen = NSScreen.screens.first else { return }
      self.onClick?(CGPoint(x: point.x, y: screen.frame.maxY - point.y))
    }
    session.events.approval = { [weak self] request, reply in
      guard let self, self.generation == id else { return }
      self.trace("Approval requested")
      self.ask(request) { [weak self] approved in
        if self?.generation == id { self?.trace("Approval", approved ? "Allowed" : "Declined or expired") }
        reply(approved)
      }
    }
    session.events.emergencyStop = { [weak self] in
      guard let self, self.generation == id else { return }
      self.stop()
    }
    session.events.error = { [weak self] error in
      guard let self, self.generation == id else { return }
      self.trace("Planner error", error.code, suspected: true)
      self.end(error.message)
    }
    session.events.disconnected = { [weak self] why in
      guard let self, self.generation == id else { return }
      self.end(why)
    }
    session.start()
  }

  private func submitFirstTurn() {
    guard audioStart == nil, connected, let client, let pending, demo || client.lastScreenFrameAt != nil else { return }
    timeout?.cancel()
    self.pending = nil
    processing = true
    status = "Thinking"
    submit(pending, to: client)
  }

  private func submit(_ text: String, to client: ClientSession) {
    if let folder = audioFolder {
      let clip = folder.appending(path: "context.wav")
      try? FileManager.default.removeItem(at: clip)
      if let data = sound.snapshot() {
        do { try data.write(to: clip, options: .atomic) }
        catch { draft = text; end(error.localizedDescription); return }
      }
    }
    trace("Sent to planner")
    slowTurn = Task { [weak self, requestID = turnID] in
      try? await Task.sleep(for: .seconds(90))
      guard !Task.isCancelled, let self, self.turnID == requestID, self.approval == nil else { return }
      self.trace("Slow Live task", "Still in progress after 90 seconds", suspected: true)
    }
    client.sendText(text)
  }

  private func ask(_ request: ConfirmRequest, reply: @escaping (Bool) -> Void) {
    guard approval == nil else { reply(false); return }
    let alert = NSAlert()
    alert.messageText = "Allow this Live action?"
    alert.informativeText = request.summary
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Allow once")
    approval = alert
    DispatchQueue.main.asyncAfter(deadline: .now() + min(10, max(1, request.countdown_s))) {
      [weak self, weak alert] in
      if let alert, self?.approval === alert { NSApp.abortModal() }
    }
    NSApp.activate(ignoringOtherApps: true)
    let result = alert.runModal()
    guard approval === alert else { return }
    approval = nil
    reply(result == .alertSecondButtonReturn && !InjectedInput.shared.posting
      && !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent))
  }

  func stop() { end("Stopped") }
  func pause() { end("Paused") }

  private func end(_ message: String) {
    let explicitStop = message == "Stopped" || message == "Paused"
    let unfinished = working
    discardQueue(explicitStop ? message : "Previous action interrupted")
    lastSpoken = nil
    generation = UUID()
    audioStart?.cancel()
    audioStart = nil
    sound.stop()
    if let audioFolder { try? FileManager.default.removeItem(at: audioFolder) }
    audioFolder = nil
    timeout?.cancel()
    if approval != nil { approval = nil; NSApp.abortModal() }
    if let pending { draft = pending }
    pending = nil
    processing = false
    client?.stopSpeaking()
    client?.userStop()
    client?.close()
    client = nil
    if let brain { DispatchQueue.global().async { brain.stop() } }
    brain = nil
    status = BrainLaunch.redact(message, secrets: [apiKey].filter { !$0.isEmpty })
    if turnID != nil {
      // Provider and process errors may contain request bodies. Keep only a safe category.
      let reason: String
      switch message {
      case "Stopped", "Paused": reason = message
      case "Live timed out waiting for the first frame.": reason = "Screen capture timed out"
      default: reason = connected ? "Live service interrupted" : "Live startup failed"
      }
      finishTrace(reason, suspected: true)
    } else if connected && message != "Stopped" && message != "Paused" {
      let log = diagnostics
      let id = log.begin("Live")
      log.event("Unexpected disconnect", id: id, suspected: true)
      log.finish(id, "Disconnected")
    }
    working = false
    connected = false
    sharing = false
    if unfinished { onFinished?(false) }
    if explicitStop { onEndSession?() }
  }

  /// Exercises the bundled planner and signed owner handshake without opening
  /// the microphone, capturing a screen, reading API keys or posting input.
  static func runOfflineChecks() -> Never {
    let name = UUID().uuidString
    let dir = URL.temporaryDirectory.appending(path: name)
    let prefs = UserDefaults(suiteName: name)!
    let log = Diagnostics(directory: dir, defaults: prefs)
    log.start()
    let live = LiveController(diagnostics: log)
    live.turnID = log.begin("Live")
    let simulated = ExecOutcome(ok: true, via: "dry-run")
    for index in 0..<6 {
      let line = index.isMultiple(of: 2) ? "click 21 30" : "click 35 42"
      live.recordAction(WireCommand(cmdID: String(index), line: line), simulated)
      precondition(live.loopDetected == (index == 5))
    }
    precondition(log.records.first?.suspected == true)
    live.finishTrace("Test loop")
    let profile = live.models.mac
    print("Hardware:", profile.summary, "Metal budget", profile.budget, "Recommended:", profile.recommendation?.title ?? "Unavailable")
    func choice(_ memory: Int, _ cores: Int) -> LiveModel? {
      MacProfile(identifier: "Test", chip: "Apple M6", memory: memory, gpu: "Apple M6",
                 cores: cores, budget: UInt64(memory) * 800_000_000).recommendation
    }
    precondition(choice(32, 12) == .moe && choice(24, 10) == .medium && choice(8, 8) == .small)
    precondition(choice(4, 8) == nil && choice(32, 8) == .medium)
    precondition(live.mode == .drive && !live.consent)
    precondition(live.builtIn && live.providerSpec.hasPrefix("mlx:/") && !live.cloudEnabled && !live.usesAudio)
    live.provider = "OpenAI"
    precondition(!live.allowsProvider)
    live.cloudEnabled = true
    live.apiKey = "fixture"
    precondition(live.allowsProvider)
    live.cloudEnabled = false
    precondition(live.builtIn && live.apiKey.isEmpty && !live.consent)
    var clicks = 0
    var results: [Bool] = []
    live.onRequestLive = { true }
    live.onClick = { _ in clicks += 1 }
    live.onFinished = { results.append($0) }
    live.send("No disclosure yet")
    guard live.draft == "No disclosure yet", !live.active, live.brain == nil else {
      print("Live disclosure check failed")
      exit(1)
    }
    live.provider = "Demo"
    live.send("hello")
    live.send("second request", diagnosticID: log.begin("Live"))
    precondition(live.queue.count == 1)
    let deadline = Date().addingTimeInterval(45)
    while live.working && Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }
    let ok = live.connected && !live.sharing && !live.working && !live.answer.isEmpty
      && clicks == 0 && results == [true, true] && live.queue.isEmpty && live.client?.config.sendsMicrophone == false
      && live.client?.config.captureEnabled == false && live.client?.config.mode == .dryRun
    print("Live simulation:", live.status)
    live.send("cancel this turn")
    live.send("queued after cancelled turn", diagnosticID: log.begin("Live"))
    live.stop()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    guard ok, !live.active, !live.sharing, live.client == nil, results == [true, true, false], live.queue.isEmpty else {
      print("Live checks failed")
      exit(1)
    }
    precondition(log.records.first?.outcome == "Cancelled" && log.records.dropFirst().first?.suspected == true)
    precondition(log.records.contains { $0.outcome == "Simulation complete" })
    precondition(!log.records.flatMap(\.events).contains { $0.detail.contains("cancel this turn") })
    log.shutdown()
    prefs.removePersistentDomain(forName: name)
    try? FileManager.default.removeItem(at: dir)
    print("Live checks passed")
    exit(0)
  }
}

struct LiveSettings: View {
  @ObservedObject var controller: LiveController
  @State private var screenAllowed = false
  @State private var accessAllowed = false


  private func permissions() {
    screenAllowed = CGPreflightScreenCaptureAccess()
    accessAllowed = AXIsProcessTrusted()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label(controller.sharing ? "Sharing screen" : controller.connected ? "Simulation" : "Session",
              systemImage: controller.sharing ? "rectangle.inset.filled.and.person.filled" : "display")
          .font(.title2.bold())
        Spacer()
        if controller.active { Button("End session", role: .destructive) { controller.stop() } }
      }
      if controller.active && controller.usesAudio { SoundStatus(sound: controller.sound) }
      Text(controller.status).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      HStack {
        TextField("Ask Sidekick…", text: $controller.draft, axis: .vertical)
          .lineLimit(1...5)
          .onSubmit { if !controller.working { controller.send(controller.draft) } }
        Button("Send") { controller.send(controller.draft) }
          .disabled(controller.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || controller.working)
      }
      Divider()
      Group {
        Toggle("Enable cloud providers for this launch", isOn: $controller.cloudEnabled)
        Picker("Provider", selection: $controller.provider) {
          Text("On this Mac").tag("On this Mac")
          ForEach(BrainLaunch.providers.filter {
            $0.scripted || (controller.cloudEnabled && $0.keyAccount != nil)
          }, id: \.name) { service in
            Text(service.name).tag(service.name)
          }
        }
        if controller.demo {
          Text("Offline simulation with a blank screen. The demo follows a script and never controls your Mac.")
        } else {
          if controller.builtIn {
            LocalModelView(manager: controller.models)
            if controller.models.selection.files.hasAudio {
              Toggle("Include recent app audio", isOn: $controller.includeAudio)
              Text("Live uses up to 10 seconds of sound per turn, starting when you send. Leave the app blank to include all other apps.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
          } else if controller.requiresKey {
            TextField(controller.service.defaultModel, text: $controller.model)
            Text(controller.service.keyHint).font(.callout).foregroundStyle(.secondary)
            SecureField("API key for this launch", text: $controller.apiKey)
          }
          Picker("Actions", selection: $controller.mode) {
            Text("Simulate").tag(InputMode.dryRun)
            Text("Background").tag(InputMode.background)
            Text("Drive").tag(InputMode.drive)
          }.pickerStyle(.segmented)
          if controller.mode == .dryRun {
            Text("Simulation only. Apps stay closed and clicks and keys are skipped. Choose Drive to control your Mac.")
              .font(.callout.bold()).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
          }
          TextField("App name (blank shares entire screen)", text: $controller.target)
          if !screenAllowed {
            Button("Allow Screen Recording…") {
              _ = CGRequestScreenCaptureAccess()
              permissions()
              if !screenAllowed {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
              }
            }
          }
          if !accessAllowed {
            Button("Allow \(ControlPermission.name())…") {
              NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
          }
          if controller.mode == .drive {
            Text("Drive uses the real mouse and keyboard. Enable Input Monitoring and press Escape twice to stop.")
            Button("Open Input Monitoring…") {
              NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
            }
          }
          Toggle(isOn: $controller.consent) {
            Text(controller.disclosure).fixedSize(horizontal: false, vertical: true)
          }
        }
        Text("Live listens continuously, including while it works. Pause between instructions. Use Stop or switch to Dictation to stop listening.")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Toggle("Read replies aloud", isOn: $controller.speak)
      }.disabled(controller.active)
      Text("Speech is transcribed on this Mac. Each completed turn goes to the selected planner. End the session to stop sharing.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .padding(.vertical, 8)
    .onAppear { permissions() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in permissions() }
  }
}

private struct SoundStatus: View {
  @ObservedObject var sound: LiveSound
  var body: some View { Label(sound.status, systemImage: "speaker.wave.2") }
}
