import AppKit
import Carbon.HIToolbox
@preconcurrency import FreefallClient
import FreefallCore
import SwiftUI

/// One owner-authenticated planner session per Live conversation. Sidekick
/// finalizes speech locally. Freefall receives only text, never microphone PCM.
@MainActor final class LiveController: ObservableObject {
  @Published var actionHint = ""

  // The compact Live surface is visual only. Never send a callout to a
  // synthesizer, conversation, clipboard, model, or the answer card.
  func showAction(_ label: String) {
    quickFeedback?.cancel()
    quickFeedback = nil
    guard actionHint != label else { return }
    actionHint = label
  }

  /// Keep even a sub-frame native action legible without delaying input.
  /// The next action or an emergency stop owns the pill immediately.
  func finishAction(_ finalLabel: String? = nil) {
    if let finalLabel { showAction(finalLabel) }
    guard !actionHint.isEmpty else { return }
    quickFeedback?.cancel()
    quickFeedback = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(1100)) } catch { return }
      guard let self, !Task.isCancelled, !self.working else { return }
      self.actionHint = ""
      self.quickFeedback = nil
    }
  }

  // Use only approved display names. Never display typed data, paths or URLs.
  static func hint(_ command: FreefallCore.Command) -> String? {
    switch command {
    case .open(let target):
      if ["Downloads", "Desktop", "Documents"].contains(target) { return "Opening " + target }
      let label = LiveAction.openApp(target).feedback
      return label == "Opening app" ? "Opening…" : label
    case .press(let keys): return keys == ["cmd", "l"] ? "Focusing URL bar" : "Using shortcut"
    case .click(_, _, .right, _): return "Right-clicking"
    case .double: return "Double-clicking"
    case .click, .pressElement, .holdMouse: return "Clicking…"
    case .move: return "Moving pointer"
    case .type, .typeElement: return "Typing…"
    case .scroll: return "Scrolling…"
    case .inspect: return "Checking screen"
    case .wait: return "Waiting…"
    case .focusElement: return "Focusing field"
    case .copyRegion: return "Copying area"
    case .drag: return "Dragging…"
    default: return nil
    }
  }

  // Planner notes can contain raw command arguments. Only promote a note
  // when there was no action and no explicit answer from the assistant.
  static func completionReply(answer: String, note: String?, acted: Bool) -> String {
    let text = (answer.isEmpty ? (acted ? "" : note ?? "") : answer)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if text.lowercased().hasPrefix("instant:") { return "" }
    return text
  }

  /// Legacy planners also emit a terminal "done" event when their turn budget
  /// runs out. A failure notice is never a successful acknowledgement.
  static func endedWithoutVerification(_ note: String) -> Bool {
    let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
    return ["Stopped after ", "Task exceeded its time limit", "Task ended without verification",
            "Stopped: the same actions", "Model call failed", "Task failed", "Task stopped"]
      .contains(where: text.hasPrefix)
  }

  /// How a finished planner task is reported.
  enum PlannerEnding { case done, needsInput, clickSent, stepsSent, repeated, unfinished, contradicted }

  /// The planner reports "done" only after checking the settled screen, so a
  /// retried or repeated step on the way there is not a failure. Without that
  /// check nothing is called done, and steps that were sent are not called failed.
  /// `failed`: the last action failed. `sent`: at least one action was posted.
  nonisolated static func plannerEnding(confirmed: Bool, needsInput: Bool, clickSent: Bool, sent: Bool,
                                        failed: Bool, looped: Bool) -> PlannerEnding {
    if confirmed { return needsInput ? .needsInput : .done }
    if looped { return .repeated }
    if failed || !sent { return .unfinished }
    return clickSent && !needsInput ? .clickSent : .stepsSent
  }

  /// What macOS says outranks the model. Its "no" is never a success. Its
  /// "yes" (the whole request, not so before) settles steps that were sent.
  nonisolated static func settled(_ ending: PlannerEnding, _ verdict: LiveProof.Verdict) -> PlannerEnding {
    switch (verdict, ending) {
    case (_, .needsInput): return ending
    case (.contradicted, _): return .contradicted
    case (.confirmed, .clickSent), (.confirmed, .stepsSent): return .done
    default: return ending
    }
  }

  @Published var status = "Ready"
  private static let downloadNotice = "Download your model in Live settings."
  func refreshReadiness() {
    guard !active, !listening, builtIn, status == Self.downloadNotice, models.isReady else { return }
    status = listeningIssue ?? "Ready"
  }
  @Published var working = false
  @Published var listening = false {
    didSet {
      guard listening != oldValue else { return }
      if listening {
        prepareObservation()
        if brainHooks != nil || (observation.active && !working && models.mac.memory >= 16) { prewarmBrain() }
      } else {
        stopObservation()
        answerSpeech.stop()
        reason.stop()
        if !working { guardrail.stop() }
        if plannerIdle != nil { evictPlannerWhenIdle() }
        if client == nil && !working { stopBrain() }
      }
    }
  }
  let observation = LiveObservation()
  let answerSpeech = LiveAnswerSpeech()
  private(set) var lastExchange: LiveExchange?
  private var expireExchange: Task<Void, Never>?
  func rememberExchange(_ exchange: LiveExchange?) {
    expireExchange?.cancel()
    lastExchange = exchange
    guard exchange != nil else { expireExchange = nil; return }
    expireExchange = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(60)) } catch { return }
      self?.lastExchange = nil
    }
  }
  @Published var streamingAnswer = false
  @Published var sharing = false

  // One active capture owner. The planner needs its own sequence numbers,
  // mappings and action validation. Hand capture back on disconnect.
  func prepareObservation(forQuestion: Bool = false) {
    guard builtIn, listening || (forQuestion && working && !checkingFromSettings), client == nil, consent, canListen, guardrail.desktopAvailable else { return }
    observation.onStop = { [weak self] in
      guard let self else { return }
      self.rememberExchange(nil)
      self.sharing = self.connected && !self.demo
    }
    observation.start(target: targetName)
    sharing = observation.active
  }

  func stopObservation() {
    rememberExchange(nil)
    observation.stop()
    sharing = connected && !demo
  }

  func stopPlannerSpeech() { client?.stopSpeaking() }

  @Published var connected = false
  @Published var answer = ""
  @Published var draft = ""
  let models = LocalModelManager()
  let sound = LiveSound()
  private var audioFolder: URL?
  private var audioStart: Task<Void, Never>?
  @Published var includeAudio = false { didSet { consent = false } }
  @Published var cloudEnabled = false {
    didSet {
      if !cloudEnabled && (requiresKey || usesPlan) {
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
      if self?.working == false { self?.stopBrain() }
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
      sessionMemory.clear()  // never what was asked under another provider
      if usesPlan { checkPlan() }
    }
  }
  /// What `codex login status` says, for the ChatGPT plan.
  @Published private(set) var planSignIn = ChatGPTPlan.SignIn.unchecked
  /// Ask the Codex CLI whether it is signed in. Runs only its status command;
  /// Sidekick never opens Codex's own files.
  func checkPlan() {
    Task { [weak self] in
      let found = await Task.detached(priority: .userInitiated) { () -> ChatGPTPlan.SignIn in
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let nvm = (try? FileManager.default.contentsOfDirectory(atPath: home + "/.nvm/versions/node"))?
          .map { "\(home)/.nvm/versions/node/\($0)/bin" } ?? []
        switch AgentAccounts.check(.codex, env: env, home: home, nvmBins: nvm) {
        case .signedIn: return .chatgpt
        case .missing: return .missing
        case .apiKeyOnly: return .apiKey
        case .signedOut: return .signedOut
        default: return .unknown
        }
      }.value
      guard let self, self.usesPlan else { return }
      self.planSignIn = found
      if !self.working, self.consent { self.status = self.listeningIssue ?? "Ready" }
    }
  }
  /// Why the ChatGPT plan cannot plan yet. An answer Codex did not give in
  /// time is left for the planner to report.
  var planIssue: String? {
    guard usesPlan else { return nil }
    return [.missing, .signedOut, .apiKey].contains(planSignIn) ? planSignIn.summary : nil
  }
  @Published var apiKey = ""
  @Published var model = "" { didSet { consent = false } }
  @Published var mode: InputMode = .drive { didSet { consent = false } }
  // SwiftUI may commit an unchanged target again when the field loses focus.
  // Revoke for every byte change, even canonically equivalent Unicode spellings.
  @Published var target = "" {
    didSet { if !target.utf8.elementsEqual(oldValue.utf8) { consent = false } }
  }
  @Published var consent = false {
    didSet {
      guard consent != oldValue else { return }
      if !consent { stop(); stopBrain() }
      else {
        if !working { status = listeningIssue ?? "Ready" }
        notifyIfReady()
      }
    }
  }
  var readyAtApproval: (() -> Bool)?
  var onListeningReady: (() -> Void)?
  var canListen: Bool { listeningIssue == nil }
  var listeningIssue: String? {
    if demo { return nil }
    if IsSecureEventInputEnabled() { return "Live paused for secure input." }
    if !allowsProvider { return "Choose a provider in Live settings." }
    if builtIn && !models.isReady { return Self.downloadNotice }
    if requiresKey && apiKey.isEmpty { return "Enter your provider key in Live settings." }
    if let planIssue { return planIssue }
    if !CGPreflightScreenCaptureAccess() { return "Allow Screen Recording in Live settings." }
    if !AXIsProcessTrusted() { return "Allow \(ControlPermission.name()) in Live settings." }
    if mode == .drive && !CGPreflightListenEventAccess() {
      return "Allow Input Monitoring for Drive in Live settings."
    }
    if !consent { return "Approve sharing and controls in Live settings to begin." }
    return nil
  }

  private func notifyIfReady() {
    let ticket = generation
    // Becoming eligible later isn't another request to turn on the mic.
    guard canListen, readyAtApproval?() != false else { return }
    Task { @MainActor [weak self] in
      guard let self, self.generation == ticket, self.canListen, self.readyAtApproval?() != false,
            self.generation == ticket else { return }
      self.onListeningReady?()
    }
  }

  // Only a deliberate entry into Live can bring up this disclosure.
  func requestConsent() {
    guard !demo, !consent, !active, allowsProvider, (!builtIn || models.isReady),
      !requiresKey || !apiKey.isEmpty, planIssue == nil, CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(),
      mode != .drive || CGPreflightListenEventAccess(), NSApp.modalWindow == nil else { return }
    let alert = NSAlert()
    alert.messageText = mode == .drive ? "Allow Live to control your Mac?" : "Start Live?"
    alert.informativeText = disclosure + " Live listens continuously while selected. Switch to Dictation or press Stop to end. This approval lasts for this launch and these settings."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Start Live")
    let previous = NSWorkspace.shared.frontmostApplication
    NSApp.activate(ignoringOtherApps: true)
    let lost = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
      object: NSApp, queue: .main) { _ in NSApp.abortModal() }
    let result = alert.runModal()
    NotificationCenter.default.removeObserver(lost)
    if let previous, previous != .current, NSApp.isActive { previous.activate(options: []) }
    if result == .alertSecondButtonReturn && !InjectedInput.shared.posting
      && !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent) { consent = true }
  }

  @Published var speak = false {
    didSet {
      guard speak != oldValue else { return }
      if !speak { answerSpeech.stop() }
      client?.setSpeech(SpeechSettings(enabled: speak), key: { nil })
    }
  }
  var onCancelPendingSpeech: (() -> Void)?
  var onClick: ((CGPoint) -> Void)?
  var onEndSession: (() -> Void)?
  var onRequestLive: (() -> Bool)?
  // A deliberate voice start must not submit a draft or resume an objective.
  func startVoiceFromSettings() {
    guard !demo, consent, !active, !listening, !sharing, !checkingFromSettings,
          NSApp.modalWindow == nil, !InjectedInput.shared.posting,
          !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent) else { return }
    if let issue = listeningIssue { status = issue; return }
    guard idleForTypedCheck?() == true else { status = "Finish the current recording first."; return }
    guard onRequestLive?() == true, listening else {
      if status == "Ready" { status = "Check voice setup before starting Live." }
      return
    }
    onPrepareDesktop?()
  }

  /// An idle settings check never changes voice mode. The app owns the
  /// recorder and must attest that no dictation or retry is in progress.
  var idleForTypedCheck: (() -> Bool)?
  var typedCheckID: UUID?
  var localDraft: String?
  var checkingFromSettings: Bool { typedCheckID != nil }
  var onFinished: ((Bool) -> Void)?

  let guardrail = LiveGuard()
  let native = LiveNative()
  let interaction = LiveInteraction()
  let reason = LiveReason()
  var performance = LivePerformance()
  var execution: Task<Void, Never>?
  var operationID = UUID()
  var plannerIdle: Task<Void, Never>?
  var driveInProgress = false
  var onPrepareDesktop: (() -> Void)?
  var onResumeListening: (() -> Void)?
  var objective: LiveObjectiveEngine?
  @Published var objectiveProgress = ""
  @Published var reportURL: URL?
  @Published var recoveryAvailable = false
  var visualDecision: (evidence: LiveScreen.Evidence, key: String, met: Bool)?
  var suppressReplies = false
  var quickFeedback: Task<Void, Never>?
  var benchmark: LiveBenchmarkSink?
  var currentRequestSpoken = false

  /// One planner process (and its loaded model) per Live session: client
  /// sessions come and go, the brain stays until Live ends, the model or
  /// provider changes, memory runs low, a local question needs the memory,
  /// or it sat idle for `brainIdleSeconds`.
  private var brain: BrainProcess?
  /// What the running brain was started with: a different one restarts it.
  private var brainSignature: String?
  /// Stable for the brain's lifetime, so `ensure` reuses it.
  private var brainURL: URL?
  private var brainConfig: URL?
  private var brainIdle: Task<Void, Never>?
  nonisolated static let brainIdleSeconds = 600
  /// Stand-ins for the brain process in the offline checks; nil in the app.
  var brainHooks: BrainHooks?
  private var plannerLogs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Logs/Sidekick")
  private var client: ClientSession?
  private var generation = UUID()
  private var timeout: Task<Void, Never>?
  var approval: NSAlert?
  /// The safety gate's causes for the line it is asking about (by cmd_id):
  /// structured `parts` LiveIntent classes; `reason` is for traces.
  private var asked: (id: String, parts: [LiveIntent.Part]?, why: String)?
  /// The owner's own words for the request the planner works on: a line
  /// with an effect he must ask for runs only if they name it (LiveIntent).
  private var ownerWords = ""
  /// What this session's earlier requests were and how they ended, for the
  /// planner. In memory only, until Live stops.
  private var sessionMemory = LiveMemory()
  /// The request under way, until its end is in `sessionMemory`.
  private var remembering: String?
  /// Words sent to the running planner task, until it says it took them.
  private var steering: [(text: String, id: UUID, spoken: Bool, front: pid_t?)] = []
  /// A cmd+q already approved for this request: one quit per request.
  private var quitApproved = false
  /// The sends already approved for this request: one per message he asks for.
  private var sendApproved = LiveSends()
  private var pending: String?
  private var pendingAfter: Double?
  private static let screenWait: Double = 4
  /// `front`: the app in front when the request arrived (never Sidekick).
  private var queue: [(text: String, id: UUID, spoken: Bool, front: pid_t?)] = []
  var requestIsWaiting: Bool { !queue.isEmpty }
  /// The app in front when the request the planner works on arrived: the
  /// app its destructive keys are bound to when it names none.
  private var requestFront: pid_t?
  var onFailedTurn: ((UUID) -> Void)?
  func markFailedTurn() {
    if let turnID { onFailedTurn?(turnID) }
  }
  var pendingWaitSpeech: (() -> Bool?)?

  func waitSpeech(_ id: UUID, startedListening: Bool) -> Bool? {
    guard !queue.isEmpty else { return false }
    guard validDrive(id) else { return nil }
    if listening { return pendingWaitSpeech?() }
    return startedListening || queue.contains(where: { $0.spoken }) ? nil : false
  }

  // The local speaker queues lines. Remember only process-local token
  // fingerprints. A collision can suppress speech but cannot authorize it.
  private var spokenReplies: [(tokens: [Int], key: Int?, until: TimeInterval)] = []

  private static func replyTokens(_ text: String) -> [Int] {
    text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(\.hashValue)
  }

  // ASR can fuse words or convert spelled numbers to digits. Compare only
  // a complete, single app or volume action, including its exact parameter.
  private static func replyKey(_ route: LiveRoute) -> Int? {
    guard case .actions(let actions) = route, actions.count == 1 else { return nil }
    switch actions[0] {
    case .openApp, .quitApp, .volume: return actions[0].hashValue
    default: return nil
    }
  }

  /// A line heard from now on. A streamed answer registers each line as it
  /// plays, so its guard ends soon after that line does.
  func rememberPlayedReply(_ text: String) { rememberReply(text, from: nil) }

  /// A line the planner's speaker plays after those already queued.
  func rememberReply(_ text: String) { rememberReply(text, from: spokenReplies.last?.until) }

  private func rememberReply(_ text: String, from start: TimeInterval?) {
    let now = ProcessInfo.processInfo.systemUptime
    spokenReplies.removeAll { $0.until <= now }
    let tokens = Self.replyTokens(text)
    guard !tokens.isEmpty else { return }
    let until = min(now + 45, max(now, start ?? now) + 2 + Double(text.count) / 10)
    if spokenReplies.count >= 8 { spokenReplies.removeFirst() }
    let key = text.utf8.count <= 512 ? Self.replyKey(LiveRouter.route(text)) : nil
    spokenReplies.append((tokens, key, until))
  }

  var speechOwner: (turn: UUID?, operation: UUID, busy: Bool)? {
    let now = ProcessInfo.processInfo.systemUptime
    guard mode == .drive, !demo, !checkingFromSettings, !guardrail.interruptionPending,
          !spokenReplies.contains(where: { $0.until > now }) else { return nil }
    return (turnID, operationID, working)
  }

  func activeSpokenReplies() -> [[Int]] {
    let now = ProcessInfo.processInfo.systemUptime
    spokenReplies.removeAll { $0.until <= now }
    // A single ASR segment can span consecutive queued utterances.
    let lines = spokenReplies.map(\.tokens)
    // Keep keys out of the concatenated word stream.
    let keys = spokenReplies.compactMap { $0.key.map { [$0] } }
    return (lines.count > 1 ? [lines.flatMap { $0 }] + lines : lines) + keys
  }

  func isSpokenReply(_ text: String, route: LiveRoute? = nil, captured: [[Int]]? = nil) -> Bool {
    let replies = captured ?? activeSpokenReplies()
    guard !replies.isEmpty else { return false }
    let words = Self.replyTokens(text)
    if !words.isEmpty && replies.contains(where: { $0.firstRange(of: words) != nil }) { return true }
    guard let key = Self.replyKey(route ?? LiveRouter.route(text)) else { return false }
    return replies.contains([key])
  }

  // A reply and a user interruption can arrive as one transcript. Neither
  // the echoed command nor a guessed remainder may act on the desktop.
  private func mixedReply(_ text: String, route: LiveRoute, replies: [[Int]]) -> Bool {
    guard !replies.isEmpty, text.utf8.count <= 1024 else { return false }
    // An echoed "Open <app>" blended with an interruption can become
    // a new app name. Ask again before lookup or planning. Different,
    // fully recognized native requests still have their normal route.
    switch route {
    case .lookup, .planner:
      func opening(_ words: [Int]) -> Int? {
        let verb = words.dropFirst(words.first == "please".hashValue ? 1 : 0)
        guard verb.count >= 2, let first = verb.first,
              first == "open".hashValue || first == "launch".hashValue else { return nil }
        return first
      }
      if let verb = opening(Self.replyTokens(text)), replies.contains(where: { opening($0) == verb }),
         !LiveRouter.containsControlWord(text) { return true }
    default: break
    }
    // A literal can itself contain an apparent sentence boundary. A later
    // insertion after a separate echoed app launch is still ambiguous.
    if case .actions(let actions) = route, let first = actions.first {
      switch first.descriptor.parameter {
      case .literal, .search, .link: return false
      default: break
      }
    }
    if let cut = text.indices.first(where: {
      ".!?,;".contains(text[$0]) && text[text.index(after: $0)...].first?.isWhitespace == true
    }) {
      let prefix = Self.replyTokens(String(text[..<cut]))
      guard !prefix.isEmpty, replies.contains(where: { $0.firstRange(of: prefix) != nil }) else { return false }
      let rest = text[text.index(after: cut)...].trimmingCharacters(in: .whitespacesAndNewlines)
      return LiveRouter.route(rest).isSafetyControl || (prefix.count >= 2 && rest.contains(where: \.isLetter))
    }
    // Without punctuation require the entire reply and an exact control.
    let parts = text.split(whereSeparator: \.isWhitespace)
    return replies.contains { line in
      guard line.count >= 2, line.count < parts.count else { return false }
      let boundary = parts[line.count].startIndex
      return Self.replyTokens(String(text[..<boundary])) == line && LiveRouter.route(String(text[boundary...])).isSafetyControl
    }
  }

  /// The last action failed / any action was posted, this turn.
  private(set) var actionFailed = false, actionSent = false
  /// The app the planner's last posted action went to, to name what to check.
  private var actedIn: String?
  /// What macOS can say about the planner task under way.
  private var proof: LiveProofRun?

  func discardQueue(_ reason: String) {
    for request in queue {
      if request.spoken { onFailedTurn?(request.id) }
      diagnostics.event("Queued request cancelled", reason, id: request.id)
      diagnostics.finish(request.id, "Cancelled")
    }
    queue.removeAll()
    for request in steering {
      if request.spoken { onFailedTurn?(request.id) }
      diagnostics.finish(request.id, "Cancelled")
    }
    steering.removeAll()
  }

  /// Words for the task the planner is on. Before it has the request they
  /// become part of it; after that the planner takes them, or says that the
  /// task is over (`steered`). False when no planner task is under way.
  private func steer(_ value: String, id: UUID, spoken: Bool, front: pid_t?) -> Bool {
    guard working, objective == nil, !demo, execution == nil, ownerWords.utf8.count + value.utf8.count < 8_000 else { return false }
    if let pending {
      self.pending = pending + "\n" + value
      tookWords(value, id: id)
      return true
    }
    guard processing, connected, let client, steering.count < 4 else { return false }
    steering.append((value, id, spoken, front))
    trace("Added to the running task", "Sent to planner")
    client.steer(value)
    status = "Changing the task"
    return true
  }

  /// The words count as part of his request from here on, and the facts read
  /// for the request as it was no longer decide how it ended.
  private func tookWords(_ value: String, id: UUID) {
    ownerWords += "\n" + value
    remembering = ownerWords
    proof = nil
    diagnostics.finish(id, "Added to the running task")
  }

  /// The planner's answer to the oldest `steer`. Too late for the task: the
  /// words are the next request.
  private func steered(taken: Bool) {
    guard !steering.isEmpty else { return }
    let request = steering.removeFirst()
    if taken { tookWords(request.text, id: request.id); return }
    queue.insert((request.text, request.id, request.spoken, request.front), at: 0)
    if !working { nextRequest() }
  }

  func nextRequest() {
    guard !queue.isEmpty, !working, !guardrail.interruptionPending else { return }
    let request = queue.removeFirst()
    // Echo classification belongs to arrival. A later reply may
    // repeat an instruction already waiting in the queue.
    submit(request.text, diagnosticID: request.id, spoken: request.spoken, settingsCheck: nil, queued: true,
           heardIn: request.front)
  }

  private var processing = false
  var builtIn: Bool { provider == "On this Mac" }
  var service: BrainLaunch.Provider { BrainLaunch.provider(named: builtIn ? "Local" : provider) }
  var allowsProvider: Bool {
    builtIn || demo || (cloudEnabled && (requiresKey || usesPlan) && service.name == provider)
  }
  /// Plans through the user's own Codex CLI and ChatGPT plan: no key, but the
  /// screen leaves this Mac like with any cloud provider.
  var usesPlan: Bool { service.name == ChatGPTPlan.providerName }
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
    let host = builtIn ? "Gemma on this Mac" : usesPlan ? "OpenAI through your ChatGPT plan" : provider
    let control = mode == .drive ? "move my pointer and type" : "act in apps"
    return "Share \(area), accessibility context and requests with \(host) until stopped."
      + (builtIn ? " While listening, Live keeps two masked frames for up to five seconds and the last question and answer for up to one minute in memory." : "")
      + (usesAudio ? (targetName.isEmpty ? " Include audio from all other apps." : " Include this app’s audio.") : "")
      + (demo ? "" : " Your last requests and how they ended stay in memory for up to 30 minutes, or until you stop, so you can refer to them." + (builtIn ? "" : " They are sent along with your next request."))
      + (controlEnabled ? " Allow Sidekick to \(control)." : " Simulate actions only.")
  }

  private var turnID: UUID?
  var turnStarted = ProcessInfo.processInfo.systemUptime
  private var lastRequest: (hash: Int, at: TimeInterval)?
  private var actionWindow: [Int] = []
  private var loopDetected = false
  /// The same line failing with the same error, in a row this turn. Process-local hash only.
  private var failureStreak: (line: Int, verb: String, code: String, count: Int)?
  nonisolated static let repeatedFailureLimit = 3
  private var slowTurn: Task<Void, Never>?

  func trace(_ stage: String, _ detail: String = "", suspected: Bool = false) {
    guard let turnID else { return }
    diagnostics.event(stage, detail, id: turnID, suspected: suspected)
  }

  func finishTrace(_ outcome: String, suspected: Bool = false) {
    slowTurn?.cancel()
    slowTurn = nil
    guard let turnID else { return }
    let ms = Int((ProcessInfo.processInfo.systemUptime - turnStarted) * 1000)
    trace("Live ended", "\(outcome) · \(ms) ms", suspected: suspected)
    diagnostics.finish(turnID, outcome)
    self.turnID = nil
    if let remembering {
      // What was said about it, except an answer about the screen: that one
      // stays in the short question memory (LiveExchange).
      let said = outcome.hasPrefix("Planner") ? status : outcome
      sessionMemory.add(remembering, outcome: said, now: ProcessInfo.processInfo.systemUptime)
      self.remembering = nil
    }
  }

  /// The planner ended the task itself for a known reason: say which,
  /// instead of "Live service interrupted". nil for other errors.
  static func plannerFailureOutcome(_ code: String) -> String? {
    switch code {
    case "max_turns": return "Ran out of steps before finishing"
    case "stuck": return "Stuck on the same step"
    case "timeout": return "Took too long"
    case "stopped": return "Stopped before finishing"
    default: return nil
    }
  }

  /// Why an action kept failing, in plain words, from its error code.
  static func failureReason(verb: String, code: String, count: Int = repeatedFailureLimit) -> String {
    let why: String
    switch code {
    case "stale_target": why = "the screen changed or was not captured in time"
    case "mode_unavailable": why = "control of this Mac is off"
    case "": why = "it did not work"
    default: why = "it was refused (\(code))"
    }
    return "“\(verb)” \(count > 1 ? "kept failing" : "failed") because \(why)"
  }

  /// What the user reads when the planner gave up. A timeout keeps the
  /// brain's own message, which can say the local model is too slow.
  static func plannerFailureMessage(_ outcome: String, code: String, message: String,
                                    streak: (verb: String, code: String, count: Int)?) -> String {
    if code == "timeout", !message.isEmpty { return "\(outcome): \(message)" }
    guard let streak else { return "\(outcome). Please try again." }
    return "\(outcome): \(failureReason(verb: streak.verb, code: streak.code, count: streak.count)). Please try again."
  }

  static func protectedMessage(_ name: String) -> String {
    "I can’t click or type in \(name). Sidekick never controls protected apps like Passwords or Keychain Access."
  }

  /// A protected app the planner's input would land in. Pointer input
  /// (`points`, Quartz global points; both ends of a drag): the app owning
  /// the window under each point. Keys and text (no points): the app with
  /// keyboard focus.
  nonisolated static func protectedApp(at points: [CGPoint]) -> String? {
    func name(_ pid: pid_t) -> String? {
      let app = NSRunningApplication(processIdentifier: pid)
      return LiveAppCatalog.plannerRefused.contains(app?.bundleIdentifier ?? "") ? (app?.localizedName ?? "this app") : nil
    }
    guard !points.isEmpty else {
      // Waits at most 0.1 s and sets no timeout on the system-wide element
      // (one there would apply to every Accessibility call Sidekick makes).
      if let pid = FrontApp.focusedPID(), let app = name(pid) { return app }
      return NSWorkspace.shared.frontmostApplication.flatMap { name($0.processIdentifier) }
    }
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else { return nil }
    let me = ProcessInfo.processInfo.processIdentifier
    for point in points {
      if let pid = windowOwner(at: point, windows: windows, me: me, isProtected: { name($0) != nil }),
         let app = name(pid) { return app }
    }
    return nil
  }

  /// The owner of the window a pointer lands in, front to back: the first
  /// window under `point` that is a normal window (layer 0) or belongs to a
  /// protected app at any layer. Other apps' overlays (menu bar extras,
  /// floating click-through layers) and Sidekick's own windows are skipped.
  nonisolated static func windowOwner(at point: CGPoint, windows: [[String: Any]], me: pid_t,
                                      isProtected: (pid_t) -> Bool) -> pid_t? {
    for w in windows {
      guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
            (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
            let b = w[kCGWindowBounds as String] as? [String: CGFloat],
            CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(point)
      else { continue }
      if isProtected(pid) || (w[kCGWindowLayer as String] as? Int ?? 0) == 0 { return pid }
    }
    return nil
  }

  static func waitsForUser(_ code: String) -> Bool { code == "user_active" || code == "user_active_partial" }

  /// The same line failed the same way too often to go on. Not for a line that
  /// came too late for its screen: the planner looks again, since an earlier
  /// step may have finished the task, and has its own limits.
  static func endsTurn(failures count: Int, code: String) -> Bool {
    count >= repeatedFailureLimit && code != "stale_target"
  }

  static func repeatedFailureMessage(verb: String, code: String) -> String {
    "Stopped: " + failureReason(verb: verb, code: code) + ". Please try again."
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
    // Which frame check failed and the frame ages: local codes and seconds only.
    if let note = result.diagnostic?.prefix(160), !note.isEmpty { detail += " · \(note)" }
    performance.frameCheck(error: result.error, diagnostic: result.diagnostic)
    if let client { performance.displayLead(client.displayLead) }
    if result.ok, parsed?.isGuideSafe != true {
      actedIn = mode == .drive ? NSWorkspace.shared.frontmostApplication?.localizedName : targetName.isEmpty ? nil : targetName
    }
    let failureCode = String(result.error?.prefix { $0.isLowercase || $0 == "_" }.prefix(48) ?? "")
    if result.ok {
      failureStreak = nil
      if parsed?.isGuideSafe != true {
        actionFailed = false
        actionSent = true
      }
    } else if !Self.waitsForUser(failureCode) {
      // A line held back while the user works is not a failure of the line.
      actionFailed = true
      let code = failureCode
      let key = command.line.hashValue
      let count = failureStreak.map { $0.line == key && $0.code == code ? $0.count + 1 : 1 } ?? 1
      failureStreak = (key, verb, code, count)
    }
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

  /// Only an explicit settings submission can enter this path. Neither
  /// an absent speech ID nor a queued turn proves a typed user action.
  func sendFromSettings(_ text: String, localOnly: Bool = false) {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.lowercased().hasPrefix("/mcp") {
      guard !active, !listening, !checkingFromSettings, queue.isEmpty else { return }
      guard !localOnly, let lookup = LiveMCP(value) else {
        status = "Use Send with /mcp alias followed by an optional query."
        return
      }
      guard consent, builtIn, mode == .drive, !usesAudio, !sharing, !demo,
            !guardrail.interruptionPending, idleForTypedCheck?() == true,
            NSApp.modalWindow == nil, !InjectedInput.shared.posting,
            !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent) else {
        status = "Use On this Mac and Drive with app audio off. Stop listening first."
        return
      }
      let id = UUID()
      operationID = id
      typedCheckID = id
      localDraft = text
      currentRequestSpoken = false
      actionFailed = false
      actionSent = false
      turnStarted = LivePerformance.now()
      turnID = diagnostics.begin("MCP")
      working = true
      answer = ""
      status = "Checking tool"
      execution = Task { [weak self] in await self?.runMCP(lookup, id: id) }
      return
    }
    if localOnly {
      guard !active, !listening, !checkingFromSettings, queue.isEmpty else { return }
      guard let action = Self.localAction(value) else {
        status = "Try Open Safari, Open TextEdit, Focus empty editor or Type followed by quoted text."
        return
      }
      submit(text, diagnosticID: nil, spoken: false, settingsCheck: nil, localAction: action)
      return
    }
    guard let request = LiveObjectiveRequest.parse(value) else {
      // A mistyped local name or path must not become a planner prompt.
      if value.firstMatch(of: #/(?i)^(?:check|preflight|test) (?:the )?(?:live )?(?:objective|plan|workflow)\b/#) != nil {
        if !working { status = "Choose a saved objective by name." }
        return
      }
      send(text)
      return
    }
    switch request {
    case .check, .probe:
      guard builtIn, mode == .drive, !usesAudio else {
        if !working { status = "Choose On this Mac and Drive, with app audio off, to check an objective." }
        return
      }
      if listening || connected { send(text); return }
      guard !working else { draft = text; return }
      submit(text, diagnosticID: nil, spoken: false, settingsCheck: request)
    default: send(text)
    }
  }

  static func localAction(_ value: String) -> LiveAction? {
    #if SIDEKICK_QA
    if ["Yappy open", "Yappy insertion", "Yappy try sample text"].contains(value) {
      return .click(String(value.dropFirst(6)))
    }
    if value.hasPrefix("TextEdit check "),
       case .actions(let steps) = LiveRouter.route(String(value.dropFirst("TextEdit check ".count))),
       steps.count == 1, let action = steps.first, action.isValid, action.textEditProbe { return action }
    #endif
    guard case .actions(let actions) = LiveRouter.route(value), actions.count == 1,
          let action = actions.first, action.isValid else { return nil }
    switch action {
    case .openApp("Safari"), .openApp("TextEdit"), .focusField("empty editor"): return action
    case .insert(let text):
      guard LiveNative.safeWebText(text), LiveRouter.quotedTyping(value) == text else { return nil }
      return action
    default: return nil
    }
  }

  func send(_ text: String, diagnosticID: UUID? = nil, spoken: Bool? = nil, capturedReplies: [[Int]]? = nil) {
    submit(text, diagnosticID: diagnosticID, spoken: spoken, settingsCheck: nil, capturedReplies: capturedReplies)
  }

  private func submit(_ text: String, diagnosticID: UUID?, spoken: Bool?, settingsCheck: LiveObjectiveRequest?,
                      localAction: LiveAction? = nil, queued: Bool = false, capturedReplies: [[Int]]? = nil,
                      heardIn: pid_t? = nil) {
    let start = LivePerformance.now()
    // What "this tab" meant: the app in front when the request arrived.
    let arrival = queued ? heardIn : Self.frontOtherThanSidekick()
    let fromSpeech = spoken ?? (diagnosticID != nil)
    var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return }
    let log = diagnostics
    let requestID = diagnosticID ?? log.begin("Live")
    if value.lowercased().hasPrefix("/mcp") {
      log.finish(requestID, "MCP requires explicit Settings submission")
      return
    }
    var route: LiveRoute = localAction.map { .actions([$0]) }
      ?? (settingsCheck != nil ? .planner : LiveRouter.route(value, finalSpeech: fromSpeech && capturedReplies?.isEmpty == true))
    let safetyControl = route.isSafetyControl
    // Only the typed submission owns its exact draft. Speech and dequeued
    // requests may coincide with later edits, including normalized Unicode.
    func consumeDraft() {
      if !fromSpeech && !queued && draft.utf8.elementsEqual(text.utf8) { draft = "" }
    }
    // Demo never dispatches ordinary commands or timed waits locally.
    if demo && !safetyControl && localAction == nil { route = .planner }
    if guardrail.interruptionPending && !safetyControl {
      if fromSpeech { onFailedTurn?(requestID) }
      log.finish(requestID, "User interruption")
      return
    }
    if checkingFromSettings && !safetyControl {
      if !fromSpeech && !queued && draft.isEmpty { draft = value }
      if fromSpeech { onFailedTurn?(requestID) }
      log.finish(requestID, "Check in progress · request not queued")
      return
    }
    // A long transcript may hold a misheard word and still be the reply being read.
    if !safetyControl, fromSpeech, !queued,
       isSpokenReply(value, route: route, captured: capturedReplies)
         || (value.split(whereSeparator: \.isWhitespace).count >= 5
             && LiveAnswerSpeech.echoes(value, replies: capturedReplies ?? [])) {
      log.finish(requestID, "Ignored spoken reply")
      return
    }
    if fromSpeech && !queued { interruptAnswer(for: value, accepted: true) }
    // Words about the task under way change it; "after that, ..." waits for
    // its end. Neither starts over, and neither is an unclear fragment.
    if working, !queued, !safetyControl, objective == nil {
      switch LiveFollowUp.read(value) {
      case .add where !(fromSpeech && mixedReply(value, route: route, replies: capturedReplies ?? [])):
        if steer(value, id: requestID, spoken: fromSpeech, front: arrival) { consumeDraft(); return }
      // Words that would read as a broken-off fragment alone keep their "then".
      case .then(let next) where !LiveRouter.spokenFragment(next):
        value = next
        route = demo ? .planner : LiveRouter.route(next, finalSpeech: fromSpeech && capturedReplies?.isEmpty == true)
        if case .control = route { value = text.trimmingCharacters(in: .whitespacesAndNewlines); route = .planner }
      default: break
      }
    }
    if fromSpeech && mode == .drive && !demo && !safetyControl {
      let overlap = !queued && mixedReply(value, route: route, replies: capturedReplies ?? [])
      // Only an explicit listening control after a known reply can win
      // here. Never extract a desktop request from overlapping speech.
      if overlap, working, let replies = capturedReplies,
         let dot = value.range(of: ". "),
         case .control(let control) = LiveRouter.route(value, finalSpeech: true),
         control == .stopListening || (control == .pause && LiveRouter.explicitLivePause(value[dot.upperBound...])),
         let key = Self.replyKey(LiveRouter.route(String(value[..<dot.lowerBound]))),
         replies.contains([key]),
         replies.allSatisfy({ $0 == [key] || $0 == Self.replyTokens(String(value[..<dot.lowerBound])) }) {
        route = .control(control)
      } else if overlap || (route == .planner && LiveRouter.spokenFragment(value)) {
        let question = overlap ? "I heard overlapping speech. Please repeat your request."
          : "Please say what to do and which item to use."
        if working || overlap {
          let busy = working
          if busy { end("Cancelled") }
          else {
            onCancelPendingSpeech?()
            discardQueue("Overlapping speech")
            closePlanner()
          }
          if !busy || status == "Cancelled" {
            suppressReplies = false
            status = (busy ? "Task cancelled. " : "") + question
          }
          onFailedTurn?(requestID)
          log.finish(requestID, "Ambiguous speech")
          return
        }
        route = .clarify(question)
      }
    }
    // An emergency command must never queue behind an app launch, a model,
    // another utterance, or a busy external application.
    if case .control(let control) = route {
      consumeDraft()
      // The keyboard can cancel a captured request before recognition finishes.
      // An active turn already revokes pending speech through onFinished.
      if control == .cancel, !fromSpeech, listening, !working { onCancelPendingSpeech?() }
      performance.routed(.control, ms: LivePerformance.ms(start))
      handleControl(control)
      log.finish(requestID, "Live control")
      return
    }
    // "Actually, open Notes instead" replaces the running task rather than
    // waiting behind it. Objectives still require an explicit pause.
    if working, objective == nil, !queued, LiveRouter.supersedes(value) {
      trace("Correction", "Cancelled the running task for the new request")
      end("Cancelled")
    }
    if working && objective != nil {
      if !fromSpeech && !queued && draft.isEmpty { draft = value }
      if fromSpeech { onFailedTurn?(requestID) }
      log.finish(requestID, "Objective active · pause before changing instructions")
      return
    }
    if working {
      guard queue.count < 8 else {
        let empty = draft.isEmpty
        if empty { draft = value }
        log.event("Queue full", empty ? "Request left in draft" : "Existing draft kept", id: requestID, suspected: true)
        if fromSpeech { onFailedTurn?(requestID) }
        log.finish(requestID, "Busy")
        return
      }
      queue.append((value, requestID, fromSpeech, arrival))
      consumeDraft()
      log.event("Queued behind current action", id: requestID)
      return
    }
    actionFailed = false
    actionSent = false
    turnID = requestID
    turnStarted = start
    currentRequestSpoken = fromSpeech
    let request = demo || localAction != nil ? nil : settingsCheck ?? LiveObjectiveRequest.parse(value)
    let routeMS = LivePerformance.ms(start)
    actionWindow.removeAll()
    loopDetected = false
    failureStreak = nil
    let modelName = builtIn ? models.selection.title : service.defaultModel
    let configuration = (demo ? InputMode.dryRun : mode).rawValue
    let scope = demo ? "blank" : targetName.isEmpty ? "display" : "app"
    trace("Live request", "\(provider) · \(model.isEmpty ? modelName : "custom model") · \(configuration) · \(scope) · audio \(usesAudio)")
    if localAction == nil, log.includeText, request == nil, !fromSpeech, value.count <= 180 {
      // A declined request can mention local files or account details.
      switch route {
      case .clarify: break
      default:
        if !LiveFiles.safe(value).hasPrefix("Details withheld") { trace("Typed request", value) }
      }
    }
    if log.enabled {
      let hash = value.lowercased().filter { $0.isLetter || $0.isNumber }.hashValue
      if let lastRequest, lastRequest.hash == hash, turnStarted - lastRequest.at < 90 {
        trace("Repeated request", "Same Live request within 90 seconds", suspected: true)
      }
      lastRequest = (hash, turnStarted)
    }
    func blocked(_ reason: String) {
      if draft.isEmpty || settingsCheck != nil { draft = value }
      status = reason
      markFailedTurn()
      finishTrace(reason, suspected: true)
      discardQueue(reason)
    }
    // The isolated benchmark ends in an inert, in-memory receiver. It cannot
    // enter either the native driver or the planner with a simulated grant.
    if let benchmark {
      benchmark.accept(route, request, started: start, permission: { _ in false })
      finishTrace("Inert benchmark")
      return
    }
    guard demo || consent else { blocked("Choose what to share in Live settings"); return }
    guard allowsProvider else { blocked("Choose an enabled provider"); return }
    if settingsCheck != nil || localAction != nil {
      guard builtIn, consent, mode == .drive, !usesAudio, !active, !listening, !sharing,
        approval == nil, execution == nil, objective == nil, !driveInProgress,
        queue.isEmpty, guardrail.desktopAvailable, idleForTypedCheck?() == true,
        NSApp.modalWindow == nil, !InjectedInput.shared.posting,
        !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent) else {
        blocked("Use On this Mac and Drive with app audio off. Finish dictation or the current session first.")
        return
      }
    } else {
      if builtIn {
        models.refresh()  // its files can be deleted while Sidekick runs
        guard models.isReady else { blocked("Download a local model in Live settings"); return }
      }
      guard onRequestLive?() == true else { blocked("Could not switch to Live"); return }
    }
    guard !requiresKey || !apiKey.isEmpty else { blocked("Enter a \(provider) key in Live settings"); return }
    if let planIssue { blocked(planIssue); return }
    guard demo || CGPreflightScreenCaptureAccess() else { blocked("Allow Screen Recording in Live settings"); return }
    guard demo || AXIsProcessTrusted() else { blocked("Allow \(ControlPermission.name()) in Live settings"); return }
    guard demo || mode != .drive || CGPreflightListenEventAccess() else {
      blocked("Allow Input Monitoring for Drive or choose Simulate")
      return
    }
    answerSpeech.stop()
    streamingAnswer = false
    observation.interact()
    if localAction == nil { consumeDraft() }
    plannerIdle?.cancel()
    suppressReplies = false
    showAction("")
    working = true
    answer = ""
    if localAction != nil || settingsCheck != nil {
      // Neither Settings path may fall through to the planner or voice session.
      let id = UUID()
      operationID = id
      typedCheckID = id
      if let localAction {
        localDraft = text
        beginLocalAction(localAction, id: id, routeMS: routeMS)
      }
      else if let settingsCheck { beginObjective(settingsCheck, id: id, routeMS: routeMS) }
      return
    }
    requestFront = arrival
    ownerWords = value
    remembering = demo ? nil : value
    quitApproved = false
    sendApproved = LiveSends()
    if !demo && routeLive(value, route: route, request: request, routeMS: routeMS, heardIn: arrival,
                          allowChatChoice: builtIn && fromSpeech && !queued) { return }
    beginPlanner(value)
  }

  func beginPlanner(_ value: String) {
    reason.stop()
    plannerIdle?.cancel()
    pending = value
    actedIn = nil
    // The state before the planner acts. Its model is given none of this.
    let claims = controlEnabled && mode != .guide ? LiveProof.parse(value, drive: mode == .drive) : LiveProof()
    let about = targetName.isEmpty ? requestFront.flatMap { NSRunningApplication(processIdentifier: $0) } ?? native.mostRecent
      : LiveNative.runningApps(targetName).first
    proof = claims.claims.isEmpty ? nil : LiveProofRun(claims, apps: native.apps, app: about)
    if let client, connected {
      let after = client.clock.now()
      // Reuse at most one normal capture interval, never across a gap.
      pendingAfter = after - 0.125
      submitFirstTurn()
      if pending == nil { return }
      pendingAfter = after
      client.refreshScreen()
      status = "Reading screen"
      timeout = Task { [weak self, id = generation] in
        do { try await Task.sleep(for: .seconds(Self.screenWait)) } catch { return }
        guard let self, self.generation == id, self.pendingAfter == after else { return }
        self.end("Live timed out waiting for a fresh frame.")
      }
      return
    }
    status = "Starting Live"
    // Before the new generation: replacing a brain closes a client session
    // still connecting, which parks the request in the draft.
    guard let (process, url, args) = prepareBrain() else { return }
    if pending == nil {
      pending = value
      if draft == value { draft = "" }
    }
    let id = UUID()
    generation = id
    if usesAudio, audioFolder != nil {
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
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(40))
      guard !Task.isCancelled, self?.generation == id else { return }
      self?.end("Live timed out waiting for the first frame.")
    }
    ensureBrain(process, url, args) { [weak self] outcome in
      guard let self, self.generation == id else { return }
      if case .failed(let reason) = outcome { self.stopBrain(); self.end(reason); return }
      guard case .started = outcome, let owner = self.brainOwner(process, url) else {
        self.stopBrain()
        self.end("Could not verify the local Live service.")
        return
      }
      self.open(owner)
    }
  }

  /// The brain for the current provider and mode: the running one when it
  /// was started for them, else a new one (the old one stops). Its URL, port,
  /// config path and arguments stay the same while it lives, so
  /// `BrainProcess.ensure` reuses the process and its loaded model. nil after
  /// `end` said why it cannot start.
  private func prepareBrain(quiet: Bool = false) -> (BrainProcess, URL, [String])? {
    brainIdle?.cancel()
    brainIdle = nil
    let spec = providerSpec
    let signature = [spec, mode.rawValue, String(demo), String(usesAudio), plannerLogs.path].joined(separator: "|")
    if brain != nil && brainSignature != signature { stopBrain() }
    let dev = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Freefall/.venv/bin/python")
    let bundled = BrainLaunch.bundledPython(bundlePath: Bundle.main.bundlePath)
    guard FileManager.default.isExecutableFile(atPath: bundled)
      || (Bundle.main.bundleURL.pathExtension != "app" && FileManager.default.isExecutableFile(atPath: dev.path))
    else { if !quiet { end("Live runtime missing. Rebuild Sidekick with the bundled planner.") }; return nil }
    let process: BrainProcess
    if let brain, brainURL != nil, brainConfig != nil {
      process = brain
    } else {
      let brainID = UUID()
      process = BrainProcess()
      process.install = BrainLaunch.Install(python: dev.path)
      try? FileManager.default.createDirectory(at: plannerLogs, withIntermediateDirectories: true)
      process.logURL = plannerLogs.appendingPathComponent("planner.log")
      // Do not inherit a separate Freefall installation's provider, logs or endpoints.
      process.baseEnvironment = process.baseEnvironment.filter {
        ["PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME"].contains($0.key)
      }
      // The planner keeps its control socket in ~/.freefall and is confined to
      // the one in this app's home, which a test copy moves without changing HOME.
      process.baseEnvironment["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
      if mode == .drive && !demo { process.baseEnvironment["SIDEKICK_ROUTED"] = "1" }
      process.baseEnvironment["FREEFALL_DATA_DIR"] = URL.applicationSupportDirectory.appending(path: "Sidekick/Planner").path
      process.baseEnvironment["HF_HOME"] = URL.cachesDirectory.appending(path: "com.rarecreaturesllc.inputmethod.sidekick/HuggingFace").path
      if builtIn {
        process.baseEnvironment["HF_HUB_OFFLINE"] = "1"
        process.baseEnvironment["HF_HUB_DISABLE_TELEMETRY"] = "1"
      }
      if usesAudio {
        // The brain reads this path for its whole life; each task rewrites the clip.
        let folder = FileManager.default.temporaryDirectory.appending(path: "SidekickAudio-\(brainID)")
        do {
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                  attributes: [.posixPermissions: 0o700])
        } catch { if !quiet { end(error.localizedDescription) }; return nil }
        audioFolder = folder
        process.baseEnvironment["SIDEKICK_AUDIO_PATH"] = folder.appending(path: "context.wav").path
      }
      brain = process
      brainSignature = signature
      brainURL = URL(string: "ws://127.0.0.1:\(Int.random(in: 49152...65535))/v1/session")!
      // Created once per brain, never over an existing file, and read again
      // if `ensure` restarts the process: kept until `stopBrain`.
      let config = FileManager.default.temporaryDirectory.appendingPathComponent("sidekick-\(brainID).toml")
      do { try Data().write(to: config, options: .withoutOverwriting) }
      catch { stopBrain(); if !quiet { end(error.localizedDescription) }; return nil }
      brainConfig = config
      // The development runtime lives outside the app and is never shipped.
      if builtIn, Bundle.main.bundleURL.pathExtension == "app", let resources = Bundle.main.resourceURL {
        let model = models.directory
        let data = URL(fileURLWithPath: process.baseEnvironment["FREEFALL_DATA_DIR"]!)
        let cache = URL(fileURLWithPath: process.baseEnvironment["HF_HOME"]!)
        let state = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".freefall")
        let audio = audioFolder
        process.baseEnvironment[ModelSandbox.cacheVariable] = ModelSandbox.cacheName
        process.confine = { command in
          for folder in [data, cache, state] {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
          }
          guard let limited = ModelSandbox.command(resources: resources, model: model, executable: command.executable,
            arguments: command.arguments, server: true, data: data, cache: cache, state: state, config: config,
            audio: audio) else { return nil }
          var confined = command
          confined.executable = limited.executable
          confined.arguments = limited.arguments
          return confined
        }
      }
    }
    guard let url = brainURL, let config = brainConfig else { return nil }
    // The local decider abstains on step_done, so every Drive task would end "unverified".
    // Judge completion with the same vision model (on this Mac its weights are shared by path).
    let decider = demo ? "local" : "local+verify:\(spec)"
    let args = ["--config", config.path, "--provider", spec, "--decider", decider, "--stt", "off",
                "--only-named-hosted", "--warm"]
    return (process, url, args)
  }

  private func removeBrainConfig() {
    if let brainConfig { try? FileManager.default.removeItem(at: brainConfig) }
  }

  /// Start the brain and load its model when a Live session starts
  /// listening, so the first task does not wait for it. Failures are left
  /// for that task to report.
  func prewarmBrain() {
    guard !demo, !working, client == nil, !requiresKey || !apiKey.isEmpty, planIssue == nil, !builtIn || localModelReady,
      let (process, url, args) = prepareBrain(quiet: true) else { return }
    if builtIn { reason.stop() }  // one copy of the local model at a time
    ensureBrain(process, url, args) { [weak self] outcome in
      guard let self, self.brain === process else { return }
      if case .started = outcome { self.scheduleBrainStop() }
      // A task waiting on this brain reports the failure itself.
      else if self.client == nil && !self.working { self.stopBrain() }
    }
  }

  /// While Live listens, an idle brain stays `brainIdleSeconds`; otherwise it
  /// stops with the client session, as before.
  func scheduleBrainStop() {
    brainIdle?.cancel()
    brainIdle = nil
    guard brain != nil, client == nil else { return }
    guard listening else { stopBrain(); return }
    brainIdle = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(Self.brainIdleSeconds)) } catch { return }
      guard let self, !self.working, self.client == nil else { return }
      self.stopBrain()
    }
  }

  /// The running brain for a local question about the model in `directory`,
  /// started if needed. A question during warm-up waits for that same brain
  /// instead of loading a second copy of the model. nil when this brain
  /// cannot answer (another provider or model, or it did not start).
  func answerBrain(for directory: URL) async -> (url: URL, token: String)? {
    guard builtIn, localModelReady, providerSpec == "mlx:" + directory.path,
      let (process, url, args) = prepareBrain(quiet: true) else { return nil }
    // `ensure` runs one call at a time: behind a warm-up, this one reuses its brain.
    let started = Handoff()
    ensureBrain(process, url, args) { started.finish($0 == .started) }
    await withTaskCancellationHandler {
      await withCheckedContinuation { started.wait($0) }
    } onCancel: { started.finish(false) }
    guard !Task.isCancelled, started.value, brain === process, let owner = brainOwner(process, url)
    else { return nil }
    return owner
  }

  /// A local question or objective step the brain answered counts as brain
  /// activity: the idle stop starts again (`brainIdleSeconds` while Live
  /// listens, a minute otherwise, as for the question worker).
  func brainAnswered() {
    brainIdle?.cancel()
    brainIdle = nil
    guard brain != nil, client == nil else { return }
    let seconds = listening ? Self.brainIdleSeconds : 60
    brainIdle = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard let self, self.client == nil else { return }
      if self.working { self.brainAnswered() } else { self.stopBrain() }
    }
  }

  /// Stops the brain process and frees its model; closes a client session first.
  func stopBrain() {
    if client != nil { closePlanner(rearm: false) }
    brainIdle?.cancel()
    brainIdle = nil
    removeBrainConfig()
    if let brain { DispatchQueue.global().async { brain.stop() } }
    brain = nil
    brainSignature = nil
    brainURL = nil
    brainConfig = nil
    if let audioFolder {
      // Remove the recording even when the directory itself cannot be removed.
      try? FileManager.default.removeItem(at: audioFolder.appending(path: "context.wav"))
      try? FileManager.default.removeItem(at: audioFolder)
    }
    audioFolder = nil
  }

  private func open(_ owner: (url: URL, token: String)) {
    asked = nil
    var config = SessionConfig()
    config.brainURL = owner.url
    config.ownerToken = owner.token
    config.sendsMicrophone = false
    config.mode = demo ? .dryRun : mode
    config.driveConsent = !demo && mode == .drive && consent
    config.captureEnabled = !demo
    if !demo {
      stopObservation()
      config.capture.maxFPS = 8
      config.capture.heartbeat = 0.35
      config.capture.excludedBundles = LiveAppCatalog.protectedApps
    }
    config.inputTap = controlEnabled
    config.blankFrames = demo
    config.flyToTargets = false
    config.allowRegionCopy = false  // A planner proposal cannot authorize replacing the clipboard.
    // The user keeps working: their input holds the next action, never cancels the task.
    config.yieldsToUser = true
    config.speech = SpeechSettings(enabled: speak)
    if !demo && !targetName.isEmpty {
      config.targetApp = targetName
      config.captureMode = .app
    } else {
      // The real controls of the app in front, so the planner presses them
      // by number instead of guessing where they are on the picture.
      config.frontElements = !demo
    }
    let session = ClientSession(config: config)
    client = session
    let id = generation
    if config.driveConsent {
      session.events.approach = { [weak self] point, authorized in
        try await LivePointer.approach(point) { [weak self] in
          guard let self, self.generation == id, self.processing, self.consent,
                self.mode == .drive, !self.demo, self.guardrail.desktopAvailable,
                self.approval == nil else { return false }
          return authorized()
        }
      }
    }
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
      guard let self, self.generation == id, !self.guardrail.interruptionPending else { return }
      if self.speak {
        self.rememberReply(text)
      }
      self.answer = text
      self.status = text
    }
    session.events.label = { [weak self] event in
      guard let self, self.generation == id, self.pending == nil, self.processing else { return }
      if self.status != event.known.rawValue { self.trace("Planner state", event.known.rawValue) }
      // The wait has its own status (yielding).
      if event.known == .waiting { self.working = true; return }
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
    // Unverified is an error followed by a terminal task update on the same connection.
    // Hold the turn until both arrive so the old stop cannot end the next request.
    var plannerTask: String?
    var retired = Set<String>()
    var unverified = false
    var blocked = false
    session.events.task = { [weak self] task in
      guard let self, self.generation == id, self.processing, !self.guardrail.interruptionPending else { return }
      // The server can repeat a completed task with additional notes or
      // a routine before the next request receives its own active update.
      guard !retired.contains(task.task_id), task.origin != "model" else { return }
      if task.state == "active", task.startedByUser, plannerTask == nil, !unverified {
        plannerTask = task.task_id
        return
      }
      guard task.state == "done" || task.state == "stopped" else { return }
      if let plannerTask, task.task_id != plannerTask { return }
      if task.state == "stopped" && !unverified { self.end("Stopped"); return }
      guard plannerTask != nil else { self.end("Planner task not verified."); return }
      retired.insert(task.task_id)
      let uncertain = unverified
      unverified = false
      plannerTask = nil
      if let folder = self.audioFolder {
        try? FileManager.default.removeItem(at: folder.appending(path: "context.wav"))
      }
      guard let proof = self.proof else { self.finishPlanner(task, uncertain: uncertain, verdict: .unknown); return }
      let turn = self.turnID
      Task { [weak self] in
        let verdict = await proof.verdict()
        guard let self, self.generation == id, self.processing, !self.guardrail.interruptionPending,
          self.turnID == turn, self.proof === proof else { return }
        self.finishPlanner(task, uncertain: uncertain, verdict: verdict)
      }
    }
    session.events.axQuery = { [weak self] _, count, ms in
      guard let self, self.generation == id else { return }
      self.trace("Accessibility query", "\(count) elements · \(ms.rounded()) ms")
    }
    session.events.safety = { [weak self] event, finished in
      guard let self, self.generation == id, finished else { return }
      if event.withdrawn != true { blocked = event.outcome == "block" }
      // Sent just before the gate asks about the same line.
      if event.outcome == "confirm" {
        // For the trace: the line without its text, and the gate's reason.
        let why = ([event.command ?? "?"] + (event.parts ?? []).map(Self.traced)).joined(separator: " · ")
        self.asked = (event.cmd_id, event.parts.map(Self.intentParts), String(why.prefix(240)))
      }
      if event.withdrawn == true { self.sendApproved.giveBack(event.cmd_id) }  // the brain never sent the line
      if event.withdrawn == true { self.trace("Action withdrawn", "Planner did not send the action", suspected: true) }
    }
    session.events.commandStarting = { [weak self] command in
      guard let self, self.generation == id else { return }
      self.proof?.acting()
      guard self.processing, self.controlEnabled,
        let hint = Self.hint(command) else { return }
      self.showAction(hint)
    }
    // A simulation posts nothing, so it needs no refusal.
    if mode == .drive && !demo { session.events.protectedTarget = { _, points in Self.protectedApp(at: points) } }
    session.events.commandDone = { [weak self] command, result in
      guard let self, self.generation == id else { return }
      self.recordAction(command, result)
      if LiveSends.unrun(ok: result.ok, error: result.error, via: result.via, posted: result.postedAt != nil) {
        self.sendApproved.giveBack(command.cmd_id)
      }
      if result.error == "protected_app" {
        // Never driven: say so at once instead of letting the planner retry.
        let name = result.localNote.map { String($0.dropLast(" is protected".count)) } ?? "that app"
        self.end(Self.protectedMessage(name), outcome: "Protected app")
        return
      }
      if let streak = self.failureStreak, Self.endsTurn(failures: streak.count, code: streak.code) {
        // The planner would keep sending it until it ran out of turns.
        self.trace("Repeated failure", "\(streak.verb) failed \(streak.count) times · \(streak.code)", suspected: true)
        self.end(Self.repeatedFailureMessage(verb: streak.verb, code: streak.code), outcome: "Repeated failure")
        return
      }
      guard self.mode == .drive, !self.demo, self.consent, result.ok, result.via != "dry-run",
        result.via == "ax-press" || result.planned.contains(where: { $0.kind == .mouseDown }),
        let point = result.cursor, let screen = NSScreen.screens.first else { return }
      self.onClick?(CGPoint(x: point.x, y: screen.frame.maxY - point.y))
    }
    session.events.approval = { [weak self] request, reply in
      guard let self, self.generation == id else { reply(false); return }
      // No prompt: a line his request names runs at once. Any other is refused
      // and ends the task, saying what was not done and what to say.
      guard self.processing, self.consent, self.controlEnabled, self.guardrail.desktopAvailable,
            self.approval == nil else { reply(false); return }
      if case .refuse(let outcome, let message) = self.decide(request) {
        self.trace("Approval", "Declined · " + outcome + self.askedAbout(request), suspected: true)
        reply(false)
        if self.generation == id && self.processing { self.end(message, outcome: outcome) }
        return
      }
      self.trace("Approval", "Allowed · no prompt")
      reply(true)
    }
    session.events.reviewReturn = { [weak self] request, reply in
      guard let self, self.generation == id else { reply(nil); return }
      self.reviewReturn(request, generation: id, reply: reply)
    }
    session.events.emergencyStop = { [weak self] in
      guard let self, self.generation == id else { return }
      self.stop()
    }
    session.events.yielding = { [weak self] waiting in
      guard let self, self.generation == id, self.processing else { return }
      if waiting { self.status = LiveGuard.waitingForPause }
      else if self.status == LiveGuard.waitingForPause { self.status = "Working" }
    }
    session.events.steered = { [weak self] _, taken in
      guard let self, self.generation == id else { return }
      self.trace("Added words", taken ? "Taken by the running task" : "The task had ended · next request")
      self.steered(taken: taken)
      if taken, let named = Self.namedApp(in: self.ownerWords, running: Self.regularApps()) { session.requestApp = named }
    }
    session.events.error = { [weak self] error in
      guard let self, self.generation == id else { return }
      if error.code == "unverified", self.processing, plannerTask != nil {
        unverified = true
        return
      }
      self.trace("Planner error", error.code, suspected: true)
      if error.code == "stopped", blocked {
        self.end("Stopped. That step was blocked for safety and was not done.", outcome: "Blocked step")
      } else if let outcome = Self.plannerFailureOutcome(error.code) {
        self.end(Self.plannerFailureMessage(outcome, code: error.code, message: error.message,
                                            streak: self.failureStreak.map { ($0.verb, $0.code, $0.count) }),
                 outcome: outcome)
      } else {
        self.end(error.message)
      }
    }
    session.events.disconnected = { [weak self] why in
      guard let self, self.generation == id else { return }
      self.end(why)
    }
    session.start()
    // Freefall installs its own emergency tap synchronously before connecting.
    // Keep a single tap and return ownership when closing the client.
    if client === session, mode == .drive, !demo { guardrail.stop() }
  }

  /// The planner's own ending, corrected by what macOS says.
  private func finishPlanner(_ task: TaskUpdated, uncertain: Bool, verdict: LiveProof.Verdict) {
    self.proof = nil
    self.processing = false
    self.working = false
    self.evictPlannerWhenIdle()
    self.answer = uncertain ? "" : Self.completionReply(answer: self.answer, note: task.notes?.last,
      acted: !self.actionHint.isEmpty)
    let failure = uncertain || task.click_sent == true || Self.endedWithoutVerification(self.answer) ||
      Self.endedWithoutVerification(task.notes?.last ?? "")
    let ending = Self.settled(Self.plannerEnding(confirmed: !failure, needsInput: task.needs_input == true,
      clickSent: uncertain && task.state == "stopped" && task.startedByUser && task.click_sent == true,
      sent: self.actionSent && self.controlEnabled, failed: self.actionFailed, looped: self.loopDetected), verdict)
    switch ending {
    case .clickSent, .stepsSent, .repeated, .unfinished, .contradicted:
      if ending == .clickSent {
        self.showAction("")
      } else if !self.actionHint.isEmpty {
        self.finishAction("Check the result")
      }
      switch ending {
      case .clickSent, .stepsSent: self.status = LiveProof.unsure(self.actedIn ?? "the app")
      case .contradicted:
        if case .contradicted(let why) = verdict { self.status = "Not finished. " + why }
      case .repeated: self.status = "Repeated action. Please try again."
      default: self.status = "Task unfinished. Check the result."
      }
      self.answer = self.status
      self.discardQueue(self.status)
      self.markFailedTurn()
      self.finishTrace(ending == .clickSent ? "Click sent · unverified" :
        ending == .stepsSent ? "Steps sent · unverified" :
        ending == .contradicted ? "Contradicted by macOS" : "Action failed", suspected: true)
      self.onFinished?(false)
    case .needsInput:
      self.status = self.answer.isEmpty ? "Waiting for your reply" : self.answer
      self.showAction("")
      self.discardQueue("Waiting for your reply")
      self.markFailedTurn()
      self.finishTrace("Planner requested input")
      self.onFinished?(false)
    case .done:
      // It was so before the task: not something Sidekick did.
      if verdict == .already { self.answer = "It was already that way." }
      self.status = self.answer.isEmpty ? (self.controlEnabled ? "Done" : "Simulation complete") : self.answer
      self.finishAction()
      self.finishTrace(!self.controlEnabled ? "Simulation complete" : verdict == .confirmed ? "Planner done · confirmed by macOS" :
        verdict == .already ? "Planner done · already so" : "Planner reported done")
      self.onFinished?(true)
      // The brain answers words added in time before it says done, so what
      // is still unanswered came too late: it is the next request.
      self.queue.insert(contentsOf: self.steering, at: 0)
      self.steering.removeAll()
      self.nextRequest()
    }
  }

  private func submitFirstTurn() {
    guard !guardrail.interruptionPending, audioStart == nil, connected, let client, let pending else { return }
    if let after = pendingAfter, client.clock.now() - after >= Self.screenWait {
      end("Live timed out waiting for a fresh frame.")
      return
    }
    guard demo || client.hasRecentScreen(after: pendingAfter) else { return }
    pendingAfter = nil
    timeout?.cancel()
    self.pending = nil
    // Destructive keys from the planner post only while an app this request
    // names is in front; when it names none, the app it was said in.
    client.requestApp = Self.namedApp(in: pending, running: Self.regularApps()) ?? requestFront.flatMap(Self.requestApp(pid:))
    if let named = client.requestApp { trace("Request names", named.description) }
    processing = true
    status = "Thinking"
    submit(pending, to: client)
  }

  /// The apps a request names ("close the Finder window", "go to Spotify and
  /// search for an artist", "copy the title from Safari and paste it in
  /// Notes"): by a spoken name the router knows ("chrome", "vs code", "spot
  /// ify"), a catalog key or a running app's name, in one of the phrases
  /// below. Longest name first; a name matched is not read again as a
  /// shorter name inside it. Several apps: all of them. Destructive keys
  /// from the planner post only while one of them is in front.
  nonisolated static func namedApp(in text: String, running: [(name: String, bundle: String)]) -> RequestApp? {
    let norm = RequestApp.normalized
    var words = " " + norm(text) + " "
    // Normalized name -> display names it can mean.
    var spoken: [String: Set<String>] = [:]
    for (name, shown) in LiveRouter.applications { spoken[norm(name), default: []].insert(shown) }
    for key in LiveAppCatalog.identifiers.keys where spoken[norm(key)] == nil {
      spoken[norm(key)] = [running.first { LiveAppCatalog.identifiers[key]!.contains($0.bundle) }?.name ?? key.capitalized]
    }
    for app in running where !norm(app.name).isEmpty { spoken[norm(app.name), default: []].insert(app.name) }
    var shown: Set<String> = [], bundles: Set<String> = [], names: Set<String> = []
    for key in spoken.keys.sorted(by: { ($0.count, $1) > ($1.count, $0) }) {
      let phrases = [" \(key) window", " \(key) tab", " \(key) app ", " \(key) document",
                     " in \(key) ", " in the \(key) ", " from \(key) ", " of \(key) ", " \(key)'s ", " \(key)’s ",
                     " quit \(key) ", " close \(key) ", " open \(key) ", " reopen \(key) ", " launch \(key) ",
                     " start \(key) ", " go to \(key) ", " switch to \(key) ", " bring up \(key) ",
                     " search \(key) for ", " on \(key) and "]
      guard phrases.contains(where: words.contains) || words.hasSuffix(" on \(key) ") else { continue }
      words = words.replacingOccurrences(of: " \(key) ", with: " \u{1} ")
        .replacingOccurrences(of: " \(key)'", with: " \u{1}'").replacingOccurrences(of: " \(key)’", with: " \u{1}’")
      for app in spoken[key] ?? [] {
        let n = norm(app)
        var ids = Set(LiveAppCatalog.identifiers[n] ?? [])
        ids.formUnion(running.filter { norm($0.name) == n }.map(\.bundle))
        shown.insert(running.first { norm($0.name) == n }?.name ?? app)
        if ids.isEmpty { names.insert(n) } else { bundles.formUnion(ids) }
      }
    }
    guard !shown.isEmpty else { return nil }
    return RequestApp(name: shown.sorted().joined(separator: ", "), bundles: bundles, names: names)
  }

  static func regularApps() -> [(name: String, bundle: String)] {
    NSWorkspace.shared.runningApplications.compactMap {
      guard $0.activationPolicy == .regular, let id = $0.bundleIdentifier else { return nil }
      return ($0.localizedName ?? "", id)
    }
  }

  /// The frontmost app's pid, unless it is Sidekick.
  static func frontOtherThanSidekick() -> pid_t? {
    let front = NSWorkspace.shared.frontmostApplication
    return front == .current ? nil : front?.processIdentifier
  }

  /// A running app as the app a request was said in.
  static func requestApp(pid: pid_t) -> RequestApp? {
    guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
    let name = app.localizedName ?? ""
    if let bundle = app.bundleIdentifier { return RequestApp(name: name, bundles: [bundle]) }
    return name.isEmpty ? nil : RequestApp(name: name, bundles: [], names: [RequestApp.normalized(name)])
  }

  private func submit(_ text: String, to client: ClientSession) {
    if let folder = audioFolder {
      let clip = folder.appending(path: "context.wav")
      do {
        // A silent turn must not inherit the previous turn’s still-readable WAV.
        do { try FileManager.default.removeItem(at: clip) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
        if let data = try sound.snapshot(target: targetName, bound: client.executor.boundTarget()) {
          try data.write(to: clip, options: .atomic)
        }
      } catch {
        if draft.isEmpty { draft = text }
        end(error.localizedDescription)
        return
      }
    }
    trace("Sent to planner")
    client.setMemory(sessionMemory.context(now: ProcessInfo.processInfo.systemUptime), history: false)
    slowTurn = Task { [weak self, requestID = turnID] in
      try? await Task.sleep(for: .seconds(90))
      guard !Task.isCancelled, let self, self.turnID == requestID, self.approval == nil else { return }
      self.trace("Slow Live task", "Still in progress after 90 seconds", suspected: true)
    }
    client.sendText(text)
  }

  typealias Focus = (role: String, title: String, context: String)

  // Candidate metadata only. A fresh, same-owner AX path is required below.
  nonisolated static func routineReturn(bundle: String, focus: Focus?, absence: AXError? = nil,
    parents: [String] = []) -> Bool {
    let music = ["com.spotify.client", "com.apple.Music"].contains(bundle)
    guard let focus else { return music && absence == .noValue }
    guard absence == nil, focus.context.isEmpty, !LiveControlQuery.risky(focus.title),
      parents.last == "AXWindow", !parents.dropLast().contains(where: {
        ["", "AXWindow", "AXWebArea", "AXSheet", "AXDialog", "AXAlert", "AXMenu", "AXPopover", "AXForm"].contains($0)
      }) else { return false }
    let name = focus.title.lowercased()
    if music {
      if focus.role == "AXRow" || focus.role == "AXCell" {
        return parents.contains { ["AXList", "AXTable", "AXOutline"].contains($0) }
      }
      return ["AXSearchField", "AXTextField"].contains(focus.role)
        && ["search", "what do you want to play?"].contains(name)
    }
    let browsers = ["com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox",
      "com.microsoft.edgemac", "com.brave.Browser"]
    if browsers.contains(bundle) {
      return parents.contains("AXToolbar") && ["AXTextField", "AXComboBox", "AXSearchField"].contains(focus.role)
        && ["address and search bar", "search or enter address", "smart search field"].contains(name)
    }
    return ["com.apple.finder", "com.apple.Notes"].contains(bundle)
      && focus.role == "AXSearchField" && name == "search"
  }

  // Never use AXSearch.focus's inherited names or lossy nil for permission.
  // No AXValue, URLs, document names or dialog contents are read here.
  private struct ReturnTarget: @unchecked Sendable {
    let window: AXNode
    let field: AXNode?
    let role: String
    let routine: Bool
    /// The field's own title, description, placeholder, help and id: a
    /// card or password field is refused whatever he asked.
    var names: [String] = []
    /// The whole text of a dialog, sheet or web modal around the field (nil
    /// when there is none; empty when it could not be read whole).
    var dialog: String?

    static func read(app: NSRunningApplication, bundle: String, classify: Bool) -> ReturnTarget? {
      let deadline = ProcessInfo.processInfo.systemUptime + 0.25
      let result = probe(app: app, bundle: bundle, classify: classify, deadline: deadline)
      return ProcessInfo.processInfo.systemUptime < deadline ? result : nil
    }

    private static func probe(app: NSRunningApplication, bundle: String, classify: Bool,
      deadline: Double) -> ReturnTarget? {
      let pid = app.processIdentifier
      let root = LiveNative.Target.bounded(.application(pid: pid))
      guard app.isActive, !app.isTerminated, app.bundleIdentifier == bundle,
        root.attr(kAXFrontmostAttribute) as? Bool == true,
        let window = LiveNative.Target.child(root, kAXFocusedWindowAttribute),
        window.pid == pid, window.role == "AXWindow", window.subrole == "AXStandardWindow",
        window.attr(kAXModalAttribute) as? Bool == false,
        window.attr(kAXMinimizedAttribute) as? Bool == false else { return nil }
      var raw: CFTypeRef?
      let sheets = AXUIElementCopyAttributeValue(window.element, "AXSheets" as CFString, &raw)
      guard sheets == .noValue || sheets == .attributeUnsupported
        || (sheets == .success && (raw as? [AXUIElement])?.isEmpty == true) else { return nil }
      guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
      raw = nil
      let status = AXUIElementCopyAttributeValue(root.element, kAXFocusedUIElementAttribute as CFString, &raw)
      guard status == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
        guard raw == nil, routineReturn(bundle: bundle, focus: nil, absence: status) else { return nil }
        // With no focus path, a missing sheets API needs independent evidence.
        if sheets == .attributeUnsupported {
          guard let children = window.attr(kAXChildrenAttribute) as? [AXUIElement], children.count <= 32,
            children.allSatisfy({ child in
              let role = LiveNative.Target.bounded(AXNode(child)).role
              return ProcessInfo.processInfo.systemUptime < deadline &&
                !["", "AXSheet", "AXDialog", "AXAlert", "AXPopover"].contains(role)
            }) else { return nil }
        }
        return ReturnTarget(window: window, field: nil, role: "", routine: true)
      }
      let field = LiveNative.Target.bounded(AXNode(raw as! AXUIElement))
      let role = field.role
      guard !role.isEmpty, let subrole = metadata(field, kAXSubroleAttribute),
        !AXSearch.isSecure(role: role, subrole: subrole),
        field.attr(kAXEnabledAttribute) as? Bool == true, field.attr(kAXFocusedAttribute) as? Bool == true,
        LiveNative.Target(app: app, id: bundle, root: root, window: window, focus: field, document: 0)
          .ownsFocus(field, requireWindow: true) else { return nil }
      let reported = AXSearch.reportedRole(role: role, subrole: subrole)
      // An unreadable name is a veto, like the other metadata here.
      var names: [String] = []
      for key in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute,
                  kAXIdentifierAttribute] {
        guard let name = metadata(field, key) else { return nil }
        if !name.isEmpty { names.append(String(name.prefix(500))) }
      }
      let routine = classify && field.pid == pid && ElementContext.layer(role: role, subrole: subrole) == nil
        && recognized(field, role: reported, window: window, bundle: bundle, pid: pid, deadline: deadline)
      return ReturnTarget(window: window, field: field, role: reported, routine: routine, names: names,
                          dialog: dialogAround(field, deadline: deadline))
    }

    /// The dialog, sheet or web modal (role=dialog) the field sits in, read
    /// whole: nil when there is none within 64 parents; empty when its text
    /// runs past 300 nodes or the deadline, so it counts as unreadable.
    private static func dialogAround(_ field: AXNode, deadline: Double) -> String? {
      var node = field.parent.map(LiveNative.Target.bounded)
      for _ in 0..<64 {
        guard let a = node else { return nil }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return "" }
        let role = a.role, own = a.title.isEmpty ? a.label : a.title
        if ElementContext.isDialog(role: role, subrole: a.subrole, title: own) {
          var texts: [String] = [], stack = Array(a.children.reversed()), seen = 0
          while let next = stack.popLast() {
            seen += 1
            guard seen <= 300, ProcessInfo.processInfo.systemUptime < deadline else { return "" }
            let n = LiveNative.Target.bounded(next)
            if ElementContext.isSecure(role: n.role, subrole: n.subrole) { continue }
            if n.role == "AXStaticText", let v = n.value, !v.isEmpty { texts.append(v) }
            stack.append(contentsOf: n.children.reversed())
          }
          return ElementContext.dialogText(title: own, texts: texts, limit: .max)
        }
        if role == "AXWindow" || role == "AXApplication" { return nil }
        node = a.parent.map(LiveNative.Target.bounded)
      }
      return nil
    }

    private static func recognized(_ field: AXNode, role: String, window: AXNode, bundle: String,
      pid: pid_t, deadline: Double) -> Bool {
      guard let owner = LiveNative.Target.child(field, kAXWindowAttribute),
        CFEqual(owner.element, window.element) else { return false }
      var node = field, parents: [String] = []
      for _ in 0..<13 {
        guard ProcessInfo.processInfo.systemUptime < deadline,
          let parent = LiveNative.Target.child(node, kAXParentAttribute), parent.pid == pid else { return false }
        let kind = parent.role
        guard !kind.isEmpty, kind != "AXWebArea", let subrole = metadata(parent, kAXSubroleAttribute),
          !AXSearch.isSecure(role: kind, subrole: subrole),
          ElementContext.layer(role: kind, subrole: subrole) == nil else { return false }
        parents.append(kind)
        if kind == "AXWindow" {
          guard CFEqual(parent.element, window.element) else { return false }
          break
        }
        node = parent
      }
      guard parents.last == "AXWindow" else { return false }
      if ["AXRow", "AXCell"].contains(role), field.attr(kAXSelectedAttribute) as? Bool != true { return false }
      var named = false
      for key in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue"] {
        guard let name = metadata(field, key) else { return false }
        if name.isEmpty { continue }
        guard routineReturn(bundle: bundle, focus: (role, name, ""), parents: parents) else { return false }
        named = true
      }
      return named
    }

    // Optional metadata can be absent, but a timeout or unreadable attribute is a veto.
    private static func metadata(_ node: AXNode, _ key: String) -> String? {
      var value: CFTypeRef?
      switch AXUIElementCopyAttributeValue(node.element, key as CFString, &value) {
      case .success: return value as? String
      case .noValue, .attributeUnsupported: return ""
      default: return nil
      }
    }

    static func ready(_ app: NSRunningApplication) -> Bool {
      app.isActive && !app.isTerminated && !IsSecureEventInputEnabled() &&
        NSEvent.modifierFlags.intersection([.command, .option, .control, .shift, .function]).isEmpty &&
        NSEvent.pressedMouseButtons == 0
    }

    func stillFocused(app: NSRunningApplication, bundle: String, automatic: Bool) -> Bool {
      guard let next = Self.read(app: app, bundle: bundle, classify: automatic),
        !automatic || next.routine, role == next.role,
        CFEqual(window.element, next.window.element), Self.ready(app) else { return false }
      if let field, let current = next.field { return CFEqual(field.element, current.element) }
      return field == nil && next.field == nil
    }
  }

  /// One part for a Declined trace (it reaches Send Debug Logs): its kind,
  /// rule and keys, or a target's role and the first 24 characters of its
  /// own name. Never dialog text.
  static func traced(_ part: SafetyPart) -> String {
    let flags = [("money", part.money), ("credentials", part.credentials), ("destructive", part.destructive),
                 ("discard", part.discard), ("unreadable", part.unreadable)].filter { $0.1 == true }.map(\.0)
    var out = [part.kind, part.rule, part.keys?.joined(separator: "+")].compactMap { $0 }
    if ["target", "return_field"].contains(part.kind) {
      out += [part.role ?? "", "\"" + String((part.names?.first ?? "").prefix(24)) + "\""]
    }
    return (out + flags).joined(separator: " ")
  }

  static func intentParts(_ parts: [SafetyPart]) -> [LiveIntent.Part] {
    parts.map {
      LiveIntent.Part(kind: $0.kind, rule: $0.rule, keys: $0.keys, score: $0.score, role: $0.role, names: $0.names,
                      dialog: $0.dialog, in_dialog: $0.in_dialog, unreadable: $0.unreadable, money: $0.money,
                      credentials: $0.credentials, destructive: $0.destructive, discard: $0.discard)
    }
  }

  /// The gate's question about `request`, answered from the owner's words.
  /// `returnTarget`: a Return's class from a fresh read of its target, and
  /// `returnNames` its names.
  private func decide(_ request: ConfirmRequest, routine: Bool = false, returnTarget: LiveEffect? = nil,
                      returnNames: [String] = [], returnDialog: String? = nil) -> LiveIntent.Decision {
    let front = NSWorkspace.shared.frontmostApplication
    let apps = NSWorkspace.shared.runningApplications
      .filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
    let parts = asked?.id == request.cmd_id ? asked?.parts : nil
    let decision = LiveIntent.decide(parts: parts, request: ownerWords,
                             drive: mode == .drive, routine: routine, returnTarget: returnTarget,
                             returnNames: returnNames, returnDialog: returnDialog,
                             pressesReturn: request.recheck_return != nil,
                             front: front == .current ? nil : front?.localizedName, apps: apps,
                             saidIn: requestFront.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName })
    // One quit per request: "quit" never quits a second app.
    if decision == .run, parts?.contains(where: { $0.kind == "key" && Set($0.keys ?? []) == ["cmd", "q"] }) == true {
      if quitApproved { return .refuse(outcome: "Not asked: quit", message: LiveEffect.quit.notDone) }
      quitApproved = true
    }
    // One send per message he asks for, however often the planner tries.
    if decision == .run, !routine {
      let name = front == .current ? nil : front?.localizedName
      let step = LiveSends.step(parts ?? [], request: ownerWords, returnTarget: returnTarget, returnNames: returnNames,
                                returnDialog: returnDialog, front: name, apps: apps)
      let limit = LiveSends.limit(ownerWords, apps: apps + [name].compactMap { $0 })
      if !sendApproved.take(step, id: request.cmd_id, limit: limit) {
        return .refuse(outcome: "Not asked: another send", message: LiveSends.notAgain(limit))
      }
    }
    return decision
  }

  /// " · press cmd+w · quits or closes: cmd+w": what the gate asked about,
  /// with nothing typed, for a Declined trace.
  private func askedAbout(_ request: ConfirmRequest) -> String {
    guard let asked, asked.id == request.cmd_id else { return " · no gate detail" }
    return " · " + asked.why
  }

  private func reviewReturn(_ request: ConfirmRequest, generation id: UUID,
    reply: @escaping ((() -> Bool)?) -> Void) {
    // Tripwire lines and Background stop before anything is read.
    if case .refuse(let outcome, let message) = decide(request, routine: true) {
      reply(nil)
      if generation == id, processing {
        trace("Return", "Declined · " + outcome + askedAbout(request), suspected: true)
        end(message, outcome: outcome)
      }
      return
    }
    guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
      app != .current, let classify = request.recheck_return else { reply(nil); return }
    func current() -> Bool {
      generation == id && processing && consent && mode == .drive && controlEnabled && guardrail.desktopAvailable &&
        approval == nil && ReturnTarget.ready(app) && NSWorkspace.shared.frontmostApplication == app &&
        (targetName.isEmpty || AXSearch.app(target: targetName) == app) &&
        client?.reviewingReturn(request, app: app) == true
    }
    guard current() else { reply(nil); return }
    Task { @MainActor in
      let target = await Task.detached(priority: .userInitiated) {
        ReturnTarget.read(app: app, bundle: bundle, classify: classify)
      }.value
      guard let target, current() else { reply(nil); return }
      let automatic = classify && target.routine
      // A Return that may send runs only if he asked to send (or named the
      // key); the focus recheck right before the key stays for every Return.
      // Any text input that is not a recognized search, address or media
      // field may send; any other focus is a Return Live cannot class.
      let textInput = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(target.role)
      if case .refuse(let outcome, let message) = decide(request, routine: automatic,
                                                         returnTarget: textInput ? .send : .unclear,
                                                         returnNames: target.names, returnDialog: target.dialog) {
        reply(nil)
        trace("Return", "Declined · " + outcome + askedAbout(request), suspected: true)
        if processing { end(message, outcome: outcome) }
        return
      }
      trace(automatic ? "Routine Return" : "Return",
            automatic ? "Live · search or media selection" : "Live · focus held, no prompt")
      reply { target.stillFocused(app: app, bundle: bundle, automatic: automatic) }
    }
  }

  func stop() { end("Stopped") }
  func pause() { end("Paused") }

  /// `outcome`: what the turn's diagnostics record says ended it, when the
  /// message alone does not name it.
  func end(_ message: String, outcome: String? = nil) {
    let message = guardrail.emergencyPending ? "Stopped" : message
    let outcome = guardrail.emergencyPending ? nil : outcome
    let explicitStop = message == "Stopped" || message == "Paused"
    let unfinished = working
    discardQueue(explicitStop ? message : "Previous action interrupted")
    if explicitStop || !listening { spokenReplies.removeAll() }
    defer { if message == "Stopped" { remembering = nil; sessionMemory.clear() } }
    let wasConnected = connected
    if explicitStop || !listening { stopObservation() }
    answerSpeech.stop()
    if streamingAnswer { answer = ""; streamingAnswer = false }
    cancelExecution(message)
    closePlanner(rearm: !explicitStop)
    proof = nil
    status = BrainLaunch.redact(message, secrets: [apiKey].filter { !$0.isEmpty })
    if turnID != nil {
      let reason: String
      switch message {
      case _ where outcome != nil: reason = outcome ?? message  // named by the caller
      case "Stopped", "Paused", "Cancelled": reason = message
      case "Live timed out waiting for the first frame.", "Live timed out waiting for a fresh frame.": reason = "Screen capture timed out"
      default: reason = wasConnected ? "Live service interrupted" : "Live interrupted"
      }
      markFailedTurn()
      finishTrace(reason, suspected: message != "Paused")
    } else if wasConnected && message != "Stopped" && message != "Paused" {
      let log = diagnostics
      let id = log.begin("Live")
      log.event("Unexpected disconnect", id: id, suspected: true)
      log.finish(id, "Disconnected")
    }
    working = false
    if unfinished { onFinished?(false) }
    if explicitStop { onEndSession?() }
  }

  func closePlanner(rearm: Bool = true) {
    plannerIdle?.cancel()
    plannerIdle = nil
    generation = UUID()
    audioStart?.cancel()
    audioStart = nil
    sound.stop()
    // The folder lives with the brain; this session's clip does not.
    if let audioFolder { try? FileManager.default.removeItem(at: audioFolder.appending(path: "context.wav")) }
    timeout?.cancel()
    if approval != nil { approval = nil; NSApp.abortModal() }
    pendingAfter = nil
    if let pending, draft.isEmpty { draft = pending }
    pending = nil
    processing = false
    client?.stopSpeaking()
    client?.userStop()
    client?.close()
    client = nil
    connected = false
    sharing = observation.active
    if rearm && listening && !observation.active { prepareObservation() }
    // Only the client session closes here; the brain and its model stay.
    scheduleBrainStop()
    if rearm && listening && !ensureEmergencyStop() { onEndSession?() }
  }

  /// Own double Escape from the first listening frame through idle waits,
  /// including sessions that have never made a planner connection.
  func ensureEmergencyStop() -> Bool {
    guard !demo, mode == .drive, client == nil else { return true }
    guard consent, guardrail.desktopAvailable, guardrail.start() else {
      status = "Check Input Monitoring and close secure fields to continue."
      return false
    }
    return true
  }

  /// How long an idle client session (screen capture, input tap,
  /// connection) stays connected. Closing it leaves the brain and its model
  /// running (`scheduleBrainStop`).
  nonisolated static func plannerKeepWarm(listening: Bool) -> Int { listening ? 90 : 18 }

  func evictPlannerWhenIdle() {
    guard !demo else { return }
    plannerIdle?.cancel()
    let seconds = Self.plannerKeepWarm(listening: listening)
    plannerIdle = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard let self, !self.working else { return }
      self.closePlanner()
      if self.status == "Done" { self.status = "Ready" }
    }
  }

  /// A finished task as the user sees it, and one real, read-only reading.
  private func checkFacts() {
    var results: [Bool] = []
    let (finished, id, sent) = (onFinished, turnID, actionSent)
    onFinished = { results.append($0) }
    defer { onFinished = finished; turnID = id; actionSent = sent; answer = ""; status = "Ready" }
    func finish(_ verdict: LiveProof.Verdict, uncertain: Bool = false) -> String {
      turnID = diagnostics.begin("Live")
      (answer, actionSent, actionFailed, loopDetected, actedIn) = ("Done", true, false, false, "Spotify")
      finishPlanner(TaskUpdated(taskID: "t", state: "done", title: ""), uncertain: uncertain, verdict: verdict)
      return status
    }
    precondition(finish(.contradicted("Notes isn’t open.")) == "Not finished. Notes isn’t open." && results == [false])
    precondition(finish(.unknown) == "Done" && finish(.already) == "It was already that way." && results == [false, true, true])
    precondition(finish(.unknown, uncertain: true) == "I’m not sure that worked. Check Spotify before trying again.")
    precondition(results == [false, true, true, false])

    var verdicts: [LiveProof.Verdict] = [], times: [Double] = []
    let apps = native.apps
    Task {
      for open in [true, false] {  // Finder always runs
        let run = LiveProofRun(LiveProof(claims: [.running("Finder", open)], whole: true), apps: apps, app: nil)
        await run.started()
        let start = LivePerformance.now()
        verdicts.append(await run.verdict())
        times.append(LivePerformance.ms(start))
      }
    }
    let deadline = Date().addingTimeInterval(8)
    while verdicts.count < 2 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(verdicts == [.already, .contradicted(LiveProof.Claim.running("Finder", false).denial)], "\(verdicts)")
    print("Planner facts checks passed · read \(times[0].rounded(.up)) ms, contradicted after \(times[1].rounded()) ms")
  }

  /// Exercises the bundled planner and signed owner handshake without opening
  /// the microphone, capturing a screen, reading API keys or posting input.
  static func checkPlannerEnding() {
    func ending(_ confirmed: Bool, input: Bool = false, click: Bool = false, sent: Bool = true,
                failed: Bool = false, looped: Bool = false) -> PlannerEnding {
      plannerEnding(confirmed: confirmed, needsInput: input, clickSent: click, sent: sent, failed: failed, looped: looped)
    }
    // A screen check outranks a failed or repeated step on the way there.
    precondition(ending(true) == .done && ending(true, failed: true) == .done && ending(true, looped: true) == .done)
    precondition(ending(true, input: true, failed: true) == .needsInput)
    // Without it nothing is done, and only a failed or missing action is called unfinished.
    precondition(ending(false) == .stepsSent && ending(false, click: true) == .clickSent)
    precondition(ending(false, failed: true) == .unfinished && ending(false, click: true, failed: true) == .unfinished)
    precondition(ending(false, sent: false) == .unfinished && ending(false, looped: true) == .repeated)
    // A model that says done when macOS shows otherwise never reports success.
    let all = [PlannerEnding.done, .clickSent, .stepsSent, .repeated, .unfinished]
    precondition(all.allSatisfy { settled($0, .contradicted("Notes isn’t open.")) == .contradicted })
    precondition(all.allSatisfy { settled($0, .unknown) == $0 && settled($0, .already) == $0 })
    precondition(settled(.stepsSent, .confirmed) == .done && settled(.clickSent, .confirmed) == .done)
    precondition(settled(.unfinished, .confirmed) == .unfinished && settled(.repeated, .confirmed) == .repeated)
    precondition(settled(.needsInput, .contradicted("")) == .needsInput)
    precondition(plannerFailureMessage(plannerFailureOutcome("stopped")!, code: "stopped", message: "Task stopped: command failed or denied",
                                       streak: ("click", "ax_failed", 1))
      == "Stopped before finishing: “click” failed because it was refused (ax_failed). Please try again.")
    print("Planner ending checks passed")
  }

  /// Starts the packaged planner exactly as Live does, confined and with the
  /// built-in model's settings, and proves it is ours. With the model
  /// installed it also finishes one simulated turn on a blank picture.
  /// Captures no screen and posts no input (scripts/test-planner-start.sh).
  static func runPlannerCheck() -> Never {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    func finish(_ message: String, _ code: Int32) -> Never {
      print(message)
      try? FileManager.default.removeItem(at: dir)
      exit(code)
    }
    let live = LiveController(diagnostics: Diagnostics(directory: dir, defaults: UserDefaults(suiteName: dir.lastPathComponent)!))
    live.plannerLogs = dir.appendingPathComponent("Logs")
    // The test copy's layout: a private home that HOME does not name.
    let home = NSHomeDirectory()
    guard home != ProcessInfo.processInfo.environment["HOME"] else { finish("Planner check: needs a private home", 1) }
    guard live.builtIn, let (process, url, args) = live.prepareBrain(), process.confine != nil else {
      finish("Planner check: no confined built-in planner", 1)
    }
    func stop(_ message: String, _ code: Int32) -> Never {
      let log = (try? String(contentsOf: live.plannerLogs.appendingPathComponent("planner.log"), encoding: .utf8)) ?? ""
      process.stop()  // before the home folder goes
      live.stopBrain()
      finish(code == 0 ? message : message + "\n" + log.suffix(3000), code)
    }
    var outcome: BrainProcess.Outcome?
    live.ensureBrain(process, url, args) { outcome = $0 }
    func wait(_ seconds: Double, _ done: () -> Bool) {
      let deadline = Date().addingTimeInterval(seconds)
      while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
    }
    wait(60) { outcome != nil }
    guard case .started? = outcome, let owner = live.brainOwner(process, url) else {
      stop("Planner did not start: \(outcome.map { "\($0)" } ?? "no answer")", 1)
    }
    var config = SessionConfig()
    (config.brainURL, config.ownerToken, config.mode) = (owner.url, owner.token, .dryRun)
    (config.sendsMicrophone, config.captureEnabled, config.blankFrames, config.inputTap) = (false, false, true, false)
    let session = ClientSession(config: config)
    var connected = false, active = false, ended: String?, code: String?
    session.events.connected = { _ in connected = true }
    session.events.disconnected = { ended = "disconnected: \($0)" }
    session.events.error = { code = $0.code }
    session.events.task = {
      if $0.state == "active" { active = true } else if active { ended = $0.state }
    }
    session.start()
    wait(30) { connected || ended != nil }
    // The control socket opens after the port, in the folder the profile allows.
    func control() -> Bool {
      (try? FileManager.default.contentsOfDirectory(atPath: home + "/.freefall"))?.contains { $0.hasPrefix("control-") } == true
    }
    wait(10) { control() || !process.running }
    wait(1) { !process.running }
    guard connected, control(), process.running else { stop("Planner stopped after it started", 1) }
    guard live.models.isReady else { stop("Packaged planner started. TURN NOT TESTED: no model", 0) }
    session.sendText("Say hello")
    wait(120) { ended != nil }
    session.close()
    // A failed turn also ends "stopped". On a picture that never changes, only "not verified" is no failure.
    guard ended == "done" || (ended == "stopped" && code == "unverified") else {
      stop("Planner turn failed: \(ended ?? "no answer") \(code ?? "")", 1)
    }
    stop("Packaged planner started and finished a turn (\(ended!))", 0)
  }

  static func runOfflineChecks() -> Never {
    LiveScreen.checkEpoch()
    LiveAnswerSpeech.check()
    LiveExchange.check()
    for question in ["What does this mean?", "What just popped up?", "Is this correct?",
                     "What was that error?", "What app am I using?", "Read the text."] {
      precondition(LivePlanBuilder.localQuestion(question))
    }
    for command in ["Click the blue button", "Open Finder", "Read the page then click Reply", "Stop"] {
      precondition(!LivePlanBuilder.localQuestion(command))
    }
    LiveNative.runOfflineChecks()
    LiveInteraction.check()
    precondition(DirectInsertion.allowsEditing(.attributeUnsupported, value: nil, role: "AXTextArea", canReplace: true))
    precondition(!DirectInsertion.allowsEditing(.attributeUnsupported, value: nil, role: "AXButton", canReplace: true))
    precondition(!DirectInsertion.allowsEditing(.noValue, value: nil, role: "AXTextArea", canReplace: false))
    precondition(!DirectInsertion.allowsEditing(.cannotComplete, value: nil, role: "AXTextArea", canReplace: true))
    precondition(!DirectInsertion.allowsEditing(.success, value: false, role: "AXTextArea", canReplace: true))
    precondition(routineReturn(bundle: "com.spotify.client", focus: nil, absence: .noValue))
    precondition(routineReturn(bundle: "com.apple.Music", focus: ("AXRow", "Track", ""), parents: ["AXTable", "AXWindow"]))
    precondition(routineReturn(bundle: "com.apple.Safari", focus: ("AXTextField", "Smart Search Field", ""), parents: ["AXToolbar", "AXWindow"]))
    precondition(!routineReturn(bundle: "com.apple.Terminal", focus: nil))
    precondition(!routineReturn(bundle: "com.spotify.client", focus: ("AXButton", "Delete", "")))
    precondition(!routineReturn(bundle: "com.spotify.client", focus: ("AXRow", "", "Confirm")))
    precondition(!routineReturn(bundle: "com.openai.chat", focus: ("AXTextArea", "Message", "")))
    print("Live Return focus and approval checks passed")
    checkProtectedWindows()
    checkRequestApp()
    checkPlannerApprovals()
    checkFrameCounters()
    checkBrainLifetime()
    precondition(LiveMCP("/mcp weather New York")?.query == "New York")
    precondition(LiveMCP("/mcp clock")?.query == "")
    for invalid in ["/mcp", "/mcp ../foo", "/mcp tool\nrun", "/mcp tool " + String(repeating: "x", count: 2049)] {
      precondition(LiveMCP(invalid) == nil)
    }
    checkBrainAnswers()
    let name = UUID().uuidString
    let dir = URL.temporaryDirectory.appending(path: name)
    let prefs = UserDefaults(suiteName: name)!
    let log = Diagnostics(directory: dir, defaults: prefs)
    checkSpokenControls(log)
    LiveEndpoint.checkSpeechControls()
    log.start()
    let live = LiveController(diagnostics: log)
    // BrainProcess rotates prior logs on start. Tests must never rotate production history.
    live.plannerLogs = dir.appendingPathComponent("Logs")
    live.turnID = log.begin("Live")
    let simulated = ExecOutcome(ok: true, via: "dry-run")
    for index in 0..<6 {
      let line = index.isMultiple(of: 2) ? "click 21 30" : "click 35 42"
      live.recordAction(WireCommand(cmdID: String(index), line: line), simulated)
      precondition(live.loopDetected == (index == 5))
    }
    precondition(log.records.first?.suspected == true)
    live.finishTrace("Test loop")
    // The same line failing the same way three times stops the turn with the reason.
    let failing = log.begin("Live")
    live.turnID = failing
    let stale = ExecOutcome(ok: false, error: "stale_target", via: "none")
    for index in 0..<3 {
      live.recordAction(WireCommand(cmdID: "f\(index)", line: "open \"Zed\""), stale)
      precondition(live.failureStreak?.count == index + 1 && live.failureStreak?.code == "stale_target")
    }
    // Held back while the user works: neither counts nor resets.
    live.recordAction(WireCommand(cmdID: "f3", line: "open \"Zed\""), ExecOutcome(ok: false, error: "user_active", via: "none"))
    precondition(live.failureStreak?.count == 3)
    live.recordAction(WireCommand(cmdID: "f4", line: "open \"Zed\""), ExecOutcome(ok: false, error: "mode_unavailable", via: "none"))
    precondition(live.failureStreak?.count == 1)
    live.recordAction(WireCommand(cmdID: "f4", line: "open \"Notes\""), ExecOutcome(ok: false, error: "mode_unavailable", via: "none"))
    precondition(live.failureStreak?.count == 1)
    live.recordAction(WireCommand(cmdID: "f5", line: "open \"Notes\""), ExecOutcome(ok: true, via: "workspace"))
    precondition(live.failureStreak == nil)
    precondition(live.actionSent && !live.actionFailed)
    // His typing holds a line back: never a failed task.
    live.recordAction(WireCommand(cmdID: "f6", line: "click 21 30"), ExecOutcome(ok: false, error: "user_active", via: "none"))
    precondition(!live.actionFailed)
    live.recordAction(WireCommand(cmdID: "f7", line: "click 21 30"), stale)
    live.recordAction(WireCommand(cmdID: "f8", line: "say \"Hi\""), ExecOutcome(ok: true, via: "none"))
    precondition(live.actionFailed)  // speech does not make up for a failed click
    live.recordAction(WireCommand(cmdID: "f9", line: "click 21 30"), ExecOutcome(ok: true, via: "cgevent"))
    precondition(!live.actionFailed)
    checkPlannerEnding()
    live.checkFacts()
    precondition(endsTurn(failures: 3, code: "ax_failed") && !endsTurn(failures: 2, code: "ax_failed"))
    precondition(!endsTurn(failures: 9, code: "stale_target"))
    precondition(repeatedFailureMessage(verb: "open", code: "stale_target")
      == "Stopped: “open” kept failing because the screen changed or was not captured in time. Please try again.")
    precondition(plannerFailureOutcome("max_turns") == "Ran out of steps before finishing")
    precondition(plannerFailureOutcome("model_error") == nil)
    precondition(plannerKeepWarm(listening: true) > plannerKeepWarm(listening: false))
    precondition(plannerFailureMessage("Ran out of steps before finishing", code: "max_turns", message: "x",
                                       streak: ("click", "stale_target", 1))
      == "Ran out of steps before finishing: “click” failed because the screen changed or was not captured in time. Please try again.")
    precondition(plannerFailureMessage("Stuck on the same step", code: "stuck", message: "x", streak: ("click", "stale_target", 2))
      .contains("“click” kept failing"))
    precondition(plannerFailureMessage("Took too long", code: "timeout",
                                       message: "Timed out. The model on this computer is too slow: pick a smaller model.",
                                       streak: nil).hasSuffix("pick a smaller model."))
    precondition(plannerFailureMessage("Ran out of steps before finishing", code: "max_turns", message: "x", streak: nil)
      == "Ran out of steps before finishing. Please try again.")
    live.end(repeatedFailureMessage(verb: "open", code: "stale_target"), outcome: "Repeated failure")
    precondition(log.records.first { $0.id == failing }?.outcome == "Repeated failure")
    precondition(live.status.hasPrefix("Stopped: “open” kept failing"))
    print("Repeated failures stop the turn and name the reason")
    let profile = live.models.mac
    print("Hardware:", profile.summary, "Metal budget", profile.budget, "Recommended:", profile.recommendation?.title ?? "Unavailable")
    func choice(_ memory: Int, _ cores: Int) -> LiveModel? {
      MacProfile(identifier: "Test", chip: "Apple M6", memory: memory, gpu: "Apple M6",
                 cores: cores, budget: UInt64(memory) * 800_000_000).recommendation
    }
    precondition(choice(32, 12) == .moe && choice(24, 10) == .medium && choice(8, 8) == .small)
    precondition(choice(4, 8) == nil && choice(32, 8) == .medium)
    precondition(live.mode == .drive && !live.consent)
    let scopes = ["", "Safari", "safari", "Safari ", "TextEdit", "Yappy", "Café", "Cafe\u{301}"]
    for original in scopes {
      for committed in scopes {
        live.target = original
        live.consent = true
        live.target = committed
        precondition(live.consent == original.utf8.elementsEqual(committed.utf8))
        live.consent = false
        live.target = committed
        precondition(!live.consent && !live.active)
      }
    }
    live.target = ""
    print("128 same-target commit and changed-target revocation checks passed")
    // Settings-only checks never override consent or start a queued turn.
    // No recorder, screen access, planner or input tap is active in this test.
    live.onRequestLive = { preconditionFailure("Unexpected voice session") }
    #if SIDEKICK_QA
    for command in ["select all", "go to the beginning of the document", "scroll down one page"] {
      let action = localAction("TextEdit check " + command)
      precondition(action?.localEditor("com.apple.TextEdit", scope: "TextEdit") == true)
      precondition(action?.localEditor("com.apple.Safari", scope: "TextEdit") == false)
      precondition(action?.localEditor("com.apple.TextEdit", scope: "") == false)
    }
    for command in ["copy", "paste", "cut", "undo", "type “hello”", "select all then cut", "press Return", "close window"] {
      precondition(localAction("TextEdit check " + command) == nil)
    }
    for step in ["open", "insertion", "try sample text", "insert", "dismiss", "send", "open and type", ""] {
      precondition((localAction("Yappy " + step) != nil) == ["open", "insertion", "try sample text"].contains(step))
    }
    #endif
    precondition(localAction("Focus empty editor") == .focusField("empty editor"))
    precondition(localAction("Open Safari") == .openApp("Safari"))
    precondition(localAction("Open TextEdit") == .openApp("TextEdit"))
    for phrase in ["hello", "QA 2358 👩🏽‍💻 café 한글 日本語", "👨‍👩‍👧‍👦", "🏳️‍🌈", "❤️‍🔥"] {
      for count in [1, 2, 12] {
        let text = String(repeating: phrase, count: count)
        precondition(localAction("Type “\(text)”") == .insert(text))
      }
    }
    for rejected in ["Open Safari and paste", "Type hello", "Type “line\nbreak”", "Press Return",
                     "Open Terminal", "Select all", "Search for a test", "Run objective Fixture"] {
      precondition(localAction(rejected) == nil)
      live.sendFromSettings(rejected, localOnly: true)
      precondition(!live.active && !live.checkingFromSettings && live.execution == nil)
    }
    live.sendFromSettings("Open TextEdit", localOnly: true)
    precondition(live.draft == "Open TextEdit" && !live.active && !live.checkingFromSettings)
    for text in ["Check objective Fixture", "Test objective Fixture"] {
      live.sendFromSettings(text)
      precondition(live.draft == text && !live.active && !live.checkingFromSettings && live.execution == nil)
    }
    live.draft = ""
    live.sendFromSettings("Test objective ../unexpected")
    precondition(live.draft.isEmpty && !live.active)
    let checkID = UUID()
    live.operationID = checkID
    live.typedCheckID = checkID
    live.working = true
    live.sendFromSettings("Run objective Fixture")
    precondition(live.queue.isEmpty && live.draft == "Run objective Fixture")
    live.completeTurn(checkID, outcome: "Inert check", message: "", success: true)
    precondition(live.operationID != checkID && !live.checkingFromSettings && !live.active)
    live.typedCheckID = live.operationID
    live.working = true
    live.sendFromSettings("Stop")
    precondition(!live.checkingFromSettings && !live.working && live.status == "Stopped")
    live.onRequestLive = nil
    print("Settings check consent, isolation and Stop passed")
    // A standalone wait must be interruptible even before a planner session.
    // Feed the in-memory arbiter directly. Do not install a system input tap.
    live.guardrail.onEmergency = { [weak live] in live?.stop() }
    live.guardrail.canStop = { [weak live] in live?.active == true }
    let device = live.guardrail.configuredTap()
    live.wireUserActivity()
    live.beginWait(30)
    live.draft = "Queued test while waiting"
    live.send(live.draft, diagnosticID: log.begin("Live"), spoken: false)
    precondition(live.working && live.queue.count == 1 && live.draft.isEmpty)
    // Typing, clicks, scrolls and pointer moves while Live acts cancel neither
    // the task nor the queued request. They only hold the next native action.
    live.driveInProgress = true
    // Assistive drift in place and key or button releases are not activity.
    let still = live.guardrail.clock.now()
    for input in [ObservedInput(kind: .keyUp, keyCode: 0, time: still), ObservedInput(kind: .mouseUp, time: still, x: 9, y: 9)]
      + (0..<6).map({ ObservedInput(kind: .mouseMove, time: still + 0.01 * Double($0), x: 300 + Double($0 % 3) * 5, y: 0) }) {
      device.handle(input)
    }
    precondition(!live.guardrail.userActive && !live.native.userActive())
    let busy = live.guardrail.clock.now()
    for input in [ObservedInput(kind: .keyDown, keyCode: 0, time: busy), ObservedInput(kind: .mouseDown, time: busy, x: 9, y: 9),
                  ObservedInput(kind: .scroll, time: busy, x: 9, y: 9), ObservedInput(kind: .flagsChanged, time: busy, flags: 1 << 17)]
      + (0..<4).map({ ObservedInput(kind: .mouseMove, time: busy + 0.01 * Double($0), x: 80 * Double($0), y: 0) }) {
      device.handle(input)
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    precondition(live.working && live.queue.count == 1 && !live.guardrail.interruptionPending)
    precondition(live.guardrail.userIdle < LiveGuard.pauseIdle && live.native.userActive())
    // A native action stops before its next event: nothing posted means not
    // done (it runs in the next pause), never a failure of the task.
    let held = LiveNative.Run(allowed: { _ in true }, userActive: live.native.userActive)
    do { try held.willDispatch(); preconditionFailure("Dispatched while the user was active") } catch {}
    precondition(LiveController.stoppedForUser(held.result(.denied, LiveGuard.stoppedForUser)))
    // Switching apps (deactivating Sidekick, restoring the target) waits for
    // the user's pause too, then happens with no wait in between.
    final class Switch { var at: Double? }
    let switched = Switch()
    Task { @MainActor in _ = await live.afterUserPause(live.operationID) { switched.at = live.guardrail.clock.now() } }
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    precondition(switched.at == nil, "Switched apps while the user was active")
    let pauseBy = Date().addingTimeInterval(3)
    while switched.at == nil && Date() < pauseBy { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    precondition((switched.at ?? 0) - (busy + 0.03) >= LiveGuard.pauseIdle, "No app switch after the user paused")
    live.driveInProgress = false
    print("User input while Live acts held the next action and app switches, and cancelled nothing")
    device.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 1))
    live.guardrail.localEscapePressed(at: 1.01)
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    precondition(live.working)
    device.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: 1.25))
    // The tap returns before deferred teardown. A completion in that gap
    // must not consume the stop or advance to the queued request.
    precondition(live.guardrail.emergencyPending && live.guardrail.interruptionPending)
    for owner in [live.operationID, UUID()] {
      for success in [false, true] {
        live.completeTurn(owner, outcome: "Late result", message: "", success: success)
        precondition(live.working && live.queue.count == 1 && live.guardrail.interruptionPending)
      }
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(!live.working && live.queue.isEmpty && live.execution == nil && live.status == "Stopped")
    precondition(!live.guardrail.emergencyPending && !live.guardrail.interruptionPending)
    live.beginWait(30)
    // Callbacks retained by an old monitor must not stop the new wait.
    for time in [2.0, 2.24] {
      device.handle(ObservedInput(kind: .keyDown, keyCode: 53, time: time))
    }
    precondition(!live.guardrail.interruptionPending)
    live.guardrail.localEscapePressed(at: 1.5)
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    precondition(live.working)
    live.guardrail.localEscapePressed(at: 1.7)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(!live.working && live.execution == nil && live.status == "Stopped")
    print("Double Escape cancelled the wait and discarded queued work")
    for stop in ["Stop, stop!", "Stop and cancel", "Cancel then stop now"] {
      live.beginWait(30)
      live.send("Queued fixture")
      precondition(live.working && live.queue.count == 1)
      live.send(stop)
      precondition(!live.working && live.queue.isEmpty && live.execution == nil && live.status == "Stopped")
      live.send(stop)
      precondition(!live.active && live.queue.isEmpty && live.brain == nil)
    }
    print("Compound stops preempted active work, discarded the queue and stayed idle")
    // A speaker and the keyboard can submit identical text independently.
    // A subsequent keyboard edit can also look identical after normalization.
    for text in ["Stop", "Pause", "Cancel"] {
      live.draft = text
      live.send(text, diagnosticID: log.begin("Live"))
      precondition(live.draft == text && !live.working)
      live.send(text, spoken: false)
      precondition(live.draft.isEmpty)
    }
    let manual = "Type \"Cafe\u{301}\""
    live.draft = manual
    live.beginWait(30)
    live.send("Type \"Café\"", spoken: false)
    let destinations = (0..<8).map { _ in log.begin("Live") }
    var discarded = [UUID]()
    live.onFailedTurn = { discarded.append($0) }
    for (i, id) in destinations.enumerated() { live.send("Open fixture \(i)", diagnosticID: id) }
    precondition(discarded == [destinations.last!])
    precondition(live.draft.utf8.elementsEqual(manual.utf8) && live.queue.count == 8)
    live.stop()
    precondition(Set(discarded) == Set(destinations) && discarded.count == destinations.count)
    live.onFailedTurn = nil
    precondition(live.queue.isEmpty && live.draft.utf8.elementsEqual(manual.utf8))
    live.draft = ""
    print("Speech, controls and a full Live queue preserved the manual draft")
    precondition(LiveController.endedWithoutVerification("Stopped after 10 turns without finishing"))
    precondition(LiveController.endedWithoutVerification("Task ended without verification"))
    precondition(!LiveController.endedWithoutVerification("Done"))
    precondition(live.builtIn && live.providerSpec.hasPrefix("mlx:/") && !live.cloudEnabled && !live.usesAudio)
    live.provider = "OpenAI"
    precondition(!live.allowsProvider)
    live.cloudEnabled = true
    live.apiKey = "fixture"
    precondition(live.allowsProvider)
    live.cloudEnabled = false
    precondition(live.builtIn && live.apiKey.isEmpty && !live.consent)
    live.provider = ChatGPTPlan.providerName
    precondition(!live.allowsProvider && live.usesPlan && !live.requiresKey)
    live.cloudEnabled = true
    precondition(live.allowsProvider && live.providerSpec == "chatgpt:default" && live.disclosure.contains("OpenAI"), live.providerSpec)
    live.cloudEnabled = false
    precondition(live.builtIn && !live.consent)
    // Words about a task that has not reached the planner become part of it,
    // later words wait, and an unanswered addition is never lost.
    live.working = true
    live.pending = "Draw a circle"
    live.ownerWords = "Draw a circle"
    live.send("make it red", diagnosticID: log.begin("Live"))
    precondition(live.pending == "Draw a circle\nmake it red" && live.ownerWords == live.pending && live.queue.isEmpty)
    live.pending = nil
    live.send("After that, draw a square", diagnosticID: log.begin("Live"))
    live.send("then play some jazz", diagnosticID: log.begin("Live"))
    precondition(live.queue.map(\.text) == ["After that, draw a square", "play some jazz"] && live.working)
    live.steering = [("make it blue", log.begin("Live"), true, nil), ("also add a line", log.begin("Live"), true, nil)]
    live.steered(taken: true)
    precondition(live.ownerWords.hasSuffix("\nmake it blue") && live.queue.count == 2)
    live.steered(taken: false)
    precondition(live.queue.map(\.text).first == "also add a line" && live.queue.count == 3 && live.steering.isEmpty)
    precondition(!live.ownerWords.contains("line"))
    live.stop()
    precondition(live.queue.isEmpty && live.sessionMemory.context(now: ProcessInfo.processInfo.systemUptime).isEmpty)
    live.ownerWords = ""
    live.draft = ""
    print("Additions to a running task checked")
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

/// The sends one request has used. A send counts from its approval until the
/// client says nothing of it ran; one that may have run stays counted.
struct LiveSends {
  enum Step { case none, opens, sends }
  private var sent = Set<String>(), opened = Set<String>(), unnamed = 0

  /// Whether this step may run. A Reply or Forward button that opens a message
  /// is not its send, but only once per message: on some pages it posts.
  mutating func take(_ step: Step, id: String?, limit: Int) -> Bool {
    if step == .none || id.map({ sent.contains($0) || opened.contains($0) }) == true { return true }
    if step == .opens, let id, opened.count < limit { opened.insert(id); return true }
    guard sent.count + unnamed < limit else { return false }
    if let id { sent.insert(id) } else { unnamed += 1 }
    return true
  }

  mutating func giveBack(_ id: String?) {
    guard let id else { return }
    sent.remove(id)
    opened.remove(id)
  }

  /// The client posted nothing: given back to a busy user, or refused before
  /// its first event because the screen changed. Anything else may have sent.
  static func unrun(ok: Bool, error: String?, via: String, posted: Bool) -> Bool {
    !ok && !posted && via == "none" && ["user_active", "stale_target"].contains(error)
  }

  static func notAgain(_ limit: Int) -> String {
    "I did not send again. You asked for \(limit == 1 ? "one send" : "\(limit) sends"). Say send it if you want another."
  }

  /// What a line LiveIntent lets run does. Return in a search, name, address
  /// or subject field or an email's body sends nothing, nor does a click on a
  /// text field or typing in one.
  static func step(_ parts: [LiveIntent.Part], request: String, returnTarget: LiveEffect? = nil,
                   returnNames: [String] = [], returnDialog: String? = nil, front: String? = nil,
                   apps: [String] = []) -> Step {
    let naming = LiveIntent.names(request, apps: apps + [front].compactMap { $0 })
    func quiet(_ names: [String], role: String?) -> Bool {
      LiveIntent.searchField(names) || naming && LiveIntent.namingField(names, role: role, front: front)
        || names.contains { ["to", "cc", "bcc", "subject", "message body", "email body"]
          .contains(LiveIntent.words($0).joined(separator: " ")) }
    }
    var step = Step.none
    for part in parts {
      let effects = LiveIntent.classify(part).effects, names = part.names ?? []
      switch part.kind {
      case "key" where effects.contains(.send): return .sends
      case "return_field" where effects.contains(.send):
        if part.in_dialog == true || !quiet(names + returnNames, role: part.role) { return .sends }
      case "focus_unknown" where part.rule == "typed": continue
      case "focus_unknown", "return_review":
        if returnTarget == .send, returnDialog != nil || !quiet(returnNames, role: nil) { return .sends }
      case "target" where effects.contains(.send):
        if ["textfield", "textarea", "searchfield", "combobox", "field", "document"].contains(part.role ?? "")
          || LiveIntent.movesForward(names, request: request, front: front) { continue }
        let opens = part.in_dialog != true && !names.isEmpty && names.allSatisfy {
          let w = LiveIntent.words($0)
          return ["reply", "forward"].contains(w.first) && w.dropFirst().allSatisfy(["all", "to", "button"].contains)
        }
        if !opens { return .sends }
        step = .opens
      default: continue
      }
    }
    return step
  }

  /// The most sends one request gets, whatever it asks for.
  static let most = 10

  /// How many sends his words ask for: the highest of the send commands with
  /// their own object ("send the photo and send the invoice"), the people
  /// named ("text Mom and Dad I'm late") and a number of messages ("reply to
  /// all three emails", "send it twice"); `most` for "everyone" or "all of
  /// them". "Reply all" is one message, and "reply to Bob and send it" one
  /// send. Nothing after a colon or a quote counts: it may be content.
  static func limit(_ request: String, apps: [String] = []) -> Int {
    let said = String(request.prefix { !":\"“”".contains($0) })
    let general: Set<String> = ["message", "email", "mail", "reply", "text", "note", "post", "response", "answer"]
    let plurals: Set<String> = ["messages", "emails", "texts", "replies", "posts", "notes", "tweets", "invites",
                                "comments", "threads", "copies", "times", "people", "friends", "contacts"]
    let counts = ["both": 2, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
                  "ten": 10]
    let sends = LiveIntent.verbs[.send]!, texts: Set<String> = ["text", "message", "email"]
    let marks: Set<String> = [",", "and", "then", "but"], group: Set<String> = ["everyone", "everybody"]
    let nobody = group.union(LiveIntent.objects).union(LiveIntent.speaks).union(["him"])
    var people = Set<String>(), commands = 0, number = 1
    for s in LiveIntent.sentences(said) {
      /// The person named at `i`, and where the words after the name start.
      func person(_ i: Int) -> (name: String, end: Int)? {
        if i + 1 < s.count, s[i].text == "my", !marks.contains(s[i + 1].text) { return (s[i + 1].text, i + 2) }
        guard i < s.count, s[i].name || LiveIntent.kin.contains(s[i].text), !nobody.contains(s[i].text) else { return nil }
        // "Bob Smith and Alice": the rest of a full name before the next one.
        let end = s[(i + 1)...].firstIndex { !$0.name || LiveIntent.speaks.contains($0.text) } ?? s.count
        return (s[i].text, end)
      }
      var start = true
      for (i, word) in s.enumerated() {
        if marks.contains(word.text) { start = true; continue }
        guard start, !LiveIntent.leads.contains(word.text) else { continue }
        start = false
        guard sends.contains(word.text) || texts.contains(word.text) else { continue }
        let end = s[(i + 1)...].firstIndex { marks.contains($0.text) } ?? s.count
        let next = s[(i + 1)..<end].map(\.text)
        // Whom it goes to: "text Bob", "send Bob the doc", "send it to Bob".
        let content = next.indices.first { $0 > 0 && LiveIntent.speaks.contains(next[$0]) } ?? next.count
        let to = next[..<content].firstIndex(of: "to").flatMap { person(i + 2 + $0) }
        var who = texts.contains(word.text) ? person(i + 1) ?? to : to ?? person(i + 1)
        if who != nil, texts.contains(word.text) { commands += 1 }
        while let found = who {
          people.insert(found.name)
          let more = s[found.end...].firstIndex { ![",", "and"].contains($0.text) } ?? s.count
          who = more > found.end ? person(more) : nil
        }
        // The number comes before any word that could start the message.
        for (k, word) in next.enumerated() {
          let after = next[(k + 1)...], leading = k == 0 || next[k - 1] == "to"
          let each = after.first == "of" && ["them", "these", "those"].contains(after.dropFirst().first)
          if word == "twice" { number = max(number, 2); break }
          if let n = counts[word] ?? Int(word) {
            if n > 1, each || after.prefix(2).contains(where: plurals.contains)
              || after.isEmpty && k > 0 && next[k - 1] == "all" { number = max(number, n) }
            break
          }
          if leading, group.contains(word) || ["each", "every"].contains(word) && (each || general.contains(after.first ?? ""))
            || word == "all" && (each || after.prefix(3).contains(where: plurals.contains)
                                 && !after.prefix(3).contains { counts[$0] != nil || Int($0) != nil }) {
            number = most
            break
          }
          guard ["to", "all", "of"].contains(word) || general.contains(word) || plurals.contains(word)
            || LiveIntent.objects.contains(word) || person(i + 1 + k) != nil || k > 0 && next[k - 1] == "my" else { break }
        }
      }
    }
    // "it", no object, or "the message" after another command is that
    // command's own message, not one more.
    for command in LiveIntent.commands(said, apps: apps) where !command.timed && sends.contains(command.verb) {
      let next = command.rest.map(\.text).filter { !LiveIntent.trailing.contains($0) }
      let same = next.isEmpty || ["it", "them"].contains(next[0])
        || next.count > 1 && ["the", "this", "that", "my"].contains(next[0]) && general.contains(next[1])
      if !same || commands == 0 { commands += 1 }
    }
    return min(most, max(1, people.count, commands, number))
  }
}

extension LiveController {
  /// Local questions through the brain that holds the model, with stand-ins
  /// for the brain process and its socket (never a process or a model): a
  /// question during warm-up waits for that brain, every way out of an
  /// answer starts the idle stop again, and a planner request closes an
  /// answer in flight.
  static func checkBrainAnswers() {
    /// Plays the brain on /v1/answer: proves the token, then sends `after`
    /// once the request is in. A pending receive wakes on close.
    final class Socket: BrainAnswer.Socket, @unchecked Sendable {
      static let token = String(repeating: "t", count: 64)
      private let lock = NSLock()
      private var inbox: [BrainAnswer.Message] = []
      private var waiter: CheckedContinuation<BrainAnswer.Message, Error>?
      private(set) var sent = 0
      private(set) var closed = false
      let after: [BrainAnswer.Message]
      init(_ after: [BrainAnswer.Message]) { self.after = after }

      static func event(_ type: String, _ data: [String: Any]) -> BrainAnswer.Message {
        .text(String(decoding: try! JSONSerialization.data(withJSONObject: ["type": type, "data": data]), as: UTF8.self))
      }

      func send(_ message: BrainAnswer.Message) async throws {
        let count: Int? = lock.withLock {
          if closed { return nil }
          sent += 1
          return sent
        }
        guard let count else { throw URLError(.networkConnectionLost) }
        if count == 1, case .text(let text) = message,
          let hello = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let nonce = (hello["data"] as? [String: Any])?["owner_nonce"] as? String {
          push(Self.event("answer.ready", ["owner_proof": BrainLaunch.ownerProof(token: Self.token, role: .brain, nonce: nonce)]))
        } else if count == 2 {
          after.forEach(push)
        }
      }

      private func push(_ message: BrainAnswer.Message) {
        lock.lock()
        if let waiting = waiter { waiter = nil; lock.unlock(); waiting.resume(returning: message); return }
        inbox.append(message)
        lock.unlock()
      }

      func receive() async throws -> BrainAnswer.Message {
        try await withCheckedThrowingContinuation { continuation in
          lock.lock()
          if !inbox.isEmpty { let message = inbox.removeFirst(); lock.unlock(); continuation.resume(returning: message); return }
          if closed { lock.unlock(); continuation.resume(throwing: URLError(.networkConnectionLost)); return }
          waiter = continuation
          lock.unlock()
        }
      }

      func close() {
        lock.lock()
        closed = true
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume(throwing: URLError(.networkConnectionLost))
      }
    }
    final class Fake {
      var ensured: [BrainProcess] = []
      var waiting: [(BrainProcess.Outcome) -> Void] = []
      var warm = false
      var next: [BrainAnswer.Message] = []
      var sockets: [Socket] = []
      var answer: Result<String, Error>?
    }
    let fake = Fake()
    let live = LiveController(diagnostics: Diagnostics(directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                                       defaults: UserDefaults(suiteName: UUID().uuidString)!))
    live.plannerLogs = URL.temporaryDirectory.appending(path: UUID().uuidString)
    live.brainHooks = BrainHooks(
      ensure: { process, done in
        fake.ensured.append(process)
        if fake.warm { done(.started) } else { fake.waiting.append(done) }
      },
      owner: { ($0, Socket.token) },
      socket: {
        let socket = Socket(fake.next)
        fake.sockets.append(socket)
        return socket
      })
    live.reason.brain = { try await live.askBrain($0) }
    // The worker would load the real model: no question here may reach it.
    live.reason.releaseBrain = { preconditionFailure("A question fell back to the worker") }
    func wait(_ what: String, _ done: () -> Bool) {
      let by = Date().addingTimeInterval(5)
      while !done() {
        precondition(Date() < by, what)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
      }
    }
    func ask(_ after: [BrainAnswer.Message]) -> Task<String, Error> {
      fake.next = after
      return Task { @MainActor in try await live.reason.generate(directory: live.models.directory, system: "", prompt: "What is open?") }
    }
    func answer(_ task: Task<String, Error>) -> Result<String, Error> {
      fake.answer = nil
      Task { @MainActor in fake.answer = await task.result }
      wait("No answer") { fake.answer != nil }
      return fake.answer!
    }
    func cancelled(_ result: Result<String, Error>) -> Bool {
      if case .failure(let error) = result { return error is CancellationError }
      return false
    }

    live.listening = true  // the session's warm-up
    guard let brain = live.brain, fake.ensured.count == 1 else {
      print("Skipped the brain answer checks: no bundled runtime")
      live.listening = false
      return
    }
    // A question during warm-up waits for that brain: no second process, no answer yet.
    let first = ask([Socket.event("answer.done", ["text": "Two windows.", "totalMS": 90])])
    wait("The question did not wait on the warming brain") { fake.ensured.count == 2 }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(fake.ensured.allSatisfy { $0 === brain } && fake.sockets.isEmpty, "A question started a second brain")
    fake.warm = true
    fake.waiting.forEach { $0(.started) }
    fake.waiting = []
    precondition((try? answer(first).get()) == "Two windows." && live.reason.answeredByBrain && live.brain === brain)
    precondition(live.brainIdle != nil, "An answer left the brain without its idle stop")

    // A refusal, or a cancelled question, still starts the idle stop again.
    let failed = answer(ask([Socket.event("answer.error", ["code": "inference"])]))
    guard case .failure(LiveReason.Failure.inference) = failed else { preconditionFailure("The refusal changed") }
    precondition(live.brain === brain && live.brainIdle != nil, "A refused answer left the brain without its idle stop")
    let hung = ask([])
    wait("The request was not sent") { fake.sockets.count == 3 && fake.sockets[2].sent == 2 }
    hung.cancel()
    precondition(cancelled(answer(hung)) && fake.sockets[2].closed, "Cancelling left the answer's socket open")
    precondition(live.brain === brain && live.brainIdle != nil, "A cancelled answer left the brain without its idle stop")

    // Another model, or another directory, is not this brain's to answer.
    let other = Task { @MainActor in await live.answerBrain(for: URL(fileURLWithPath: "/tmp/another-model")) == nil }
    fake.answer = nil
    Task { @MainActor in fake.answer = .success(String(await other.value)) }
    wait("No answer") { fake.answer != nil }
    precondition((try? fake.answer?.get()) == "true" && fake.ensured.count == 4, "Asked the brain about another model")

    // A planner request closes the answer in flight and plans with the same brain.
    let inflight = ask([])
    wait("The request was not sent") { fake.sockets.count == 4 && fake.sockets[3].sent == 2 }
    fake.warm = false  // the planner's session never opens here
    live.beginPlanner("Open the notes")
    precondition(cancelled(answer(inflight)) && fake.sockets[3].closed, "A planner request left the answer open")
    precondition(fake.ensured.count == 6 && fake.ensured.allSatisfy { $0 === brain } && live.brain === brain,
                 "The planner started a second brain")
    live.closePlanner(rearm: false)
    live.listening = false
    precondition(live.brain == nil && live.brainIdle == nil)
    live.reason.stop()
    print("Live brain answer checks passed")
  }

  /// A client session closing leaves the brain (and its model) running while
  /// Live listens; the session's end, or a close outside Live, stops it.
  /// Never starts a process: the brain here is one that never ran.
  static func checkBrainLifetime() {
    let live = LiveController(diagnostics: Diagnostics(directory: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                                       defaults: UserDefaults(suiteName: UUID().uuidString)!))
    live.provider = "Demo"  // no pre-warm
    func fake() {
      live.brain = BrainProcess()
      live.brainSignature = "fixture"
      live.brainURL = URL(string: "ws://127.0.0.1:1/v1/session")
      live.brainConfig = URL.temporaryDirectory.appending(path: "sidekick-\(UUID()).toml")
    }
    fake()
    live.listening = true
    live.closePlanner()
    precondition(live.brain != nil && live.brainIdle != nil && live.client == nil && !live.connected && !live.processing)
    live.end("Task failed")  // a failed task keeps the brain too
    precondition(live.brain != nil && live.brainIdle != nil)
    live.listening = false  // Live ended
    precondition(live.brain == nil && live.brainIdle == nil && live.brainURL == nil && live.brainSignature == nil)
    fake()
    live.closePlanner()  // outside Live: the brain goes with the client session, as before
    precondition(live.brain == nil)
    // A local answer counts as brain activity: the idle stop starts again.
    fake()
    live.listening = true
    live.brainAnswered()
    precondition(live.brain != nil && live.brainIdle != nil)
    live.listening = false
    precondition(live.brain == nil && live.brainIdle == nil)
    // Only "model" and a lost or unproven connection send a question to the worker.
    precondition([BrainAnswer.Failure.unreachable, .unverified, .refused("model")].allSatisfy {
      reasonFailure($0) == .unavailable
    })
    precondition(reasonFailure(.refused("invalid")) == .invalid && reasonFailure(.refused("busy")) == .busy
      && reasonFailure(.refused("length")) == .truncated && reasonFailure(.refused("empty")) == .inference
      && reasonFailure(.refused("inference")) == .inference && reasonFailure(.malformed) == .inference
      && reasonFailure(.timeout) == .timeout)
    // The config is created once per brain (never over a file) and kept until stopBrain.
    live.plannerLogs = URL.temporaryDirectory.appending(path: UUID().uuidString)
    if let (_, _, arguments) = live.prepareBrain(quiet: true), let config = live.brainConfig {
      precondition(FileManager.default.fileExists(atPath: config.path))
      precondition(live.prepareBrain(quiet: true)?.2 == arguments && live.brainConfig == config)
      precondition(FileManager.default.fileExists(atPath: config.path))
      live.stopBrain()
      precondition(!FileManager.default.fileExists(atPath: config.path))
    } else {
      print("Skipped the brain config check: no bundled runtime")
    }
    fake()
    live.stopBrain()
    precondition(live.brain == nil && live.audioFolder == nil)
    precondition(brainIdleSeconds == 600 && plannerKeepWarm(listening: true) == 90)
    print("Live brain lifetime checks passed")
  }

  /// The request names the app destructive keys need in front.
  /// A planner line runs without a prompt or is refused; Live never asks.
  static func checkPlannerApprovals() {
    typealias Part = LiveIntent.Part
    func decide(_ parts: [Part]?, _ request: String, drive: Bool = true, returns: Bool = false,
                returnTarget: LiveEffect? = nil, returnNames: [String] = [], front: String? = nil,
                apps: [String] = []) -> LiveIntent.Decision {
      LiveIntent.decide(parts: parts, request: request, drive: drive, returnTarget: returnTarget,
                        returnNames: returnNames, pressesReturn: returns, front: front, apps: apps)
    }
    func refused(_ decision: LiveIntent.Decision) -> String? {
      if case .refuse(let outcome, _) = decision { return outcome }
      return nil
    }
    func key(_ rule: String, _ keys: [String]) -> [Part] { [Part(kind: "key", rule: rule, keys: keys)] }
    func button(_ names: [String], dialog: String = "", inDialog: Bool = false) -> Part {
      Part(kind: "target", role: "button", names: names, dialog: dialog, in_dialog: inDialog)
    }
    // Every cause the real gate sends, with requests that must and must not
    // unlock it (Freefall/tests/test_approval_reasons.py writes the file).
    struct Case: Decodable {
      let reason: String
      let parts: [Part]
      let presses_return: Bool
      let requests: [[String]]
      let return_target: String?
      let return_names: [String]?
      let front_app: String?
      let apps: [String]?
      let said_in: String?
      let return_dialog: String?
    }
    struct Fixture: Decodable { let cases: [Case] }
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Freefall/protocol/approval-reasons.json")
    guard let data = try? Data(contentsOf: url), let fixture = try? JSONDecoder().decode(Fixture.self, from: data),
      fixture.cases.count >= 60 else {
      preconditionFailure("approval-reasons.json is missing or malformed")
    }
    var checked = 0
    for item in fixture.cases {
      let fresh = item.return_target.map { LiveEffect(rawValue: $0)! }
      for pair in item.requests {
        let got = LiveIntent.decide(parts: item.parts, request: pair[0], drive: true, returnTarget: fresh,
                                    returnNames: item.return_names ?? [], returnDialog: item.return_dialog,
                                    pressesReturn: item.presses_return, front: item.front_app, apps: item.apps ?? [],
                                    saidIn: item.said_in)
        let want: LiveIntent.Decision? = pair[1] == "run" ? .run : pair[1] == "unchecked" ? LiveIntent.uncheckedStop : nil
        if let want {
          precondition(got == want, "\(item.reason) · \(pair[0]) → \(got)")
        } else {
          precondition(refused(got) == "Not asked: \(pair[1])", "\(item.reason) · \(pair[0]) → \(got)")
        }
        checked += 1
      }
    }
    // The verb counts only as a command to Sidekick.
    for request in ["type the email to Bob, I'll send it myself", "I don't want you to send it yet", "read Anna's reply",
                    "type a reply", "never send it", "don't open Mail and send it"] {
      precondition(!LiveIntent.asked(.send, in: request), request)
    }
    for request in ["send it", "please send it", "can you send it", "open Mail and send it", "ok, go ahead and send it",
                    "write hi to Sam, then send it", "Reply to Anna: on my way"] {
      precondition(LiveIntent.asked(.send, in: request), request)
    }
    precondition(!LiveIntent.asked(.close, in: "find a café close to me") && !LiveIntent.asked(.quit, in: "exit full screen"))
    precondition(LiveIntent.asked(.close, in: "close the tab") && LiveIntent.asked(.quit, in: "quit Safari"))
    for request in ["remove the background from this photo", "delete the last word", "remove the red-eye"] {
      precondition(!LiveIntent.asked(.delete, in: request), request)
    }
    precondition(LiveIntent.asked(.delete, in: "delete this photo") && LiveIntent.asked(.delete, in: "remove the old files"))
    precondition(LiveIntent.namedChords("Press command W") == [["cmd", "w"]])
    precondition(LiveIntent.namedChords("hit cmd-shift-q") == [["cmd", "shift", "q"]])
    precondition(LiveIntent.namedChords("don't press command W").isEmpty)
    precondition(LiveIntent.words("sendMessage pay-now purchase_item e-transfer com.app.Delete")
      == ["send", "message", "pay", "now", "purchase", "item", "e", "transfer", "com", "app", "delete"])
    // Quit and close only for exactly cmd+q and cmd+w; any other variant is
    // refused whatever he says.
    precondition(refused(decide(key("closes", ["cmd", "q", "shift"]), "press command shift Q")) == "Not asked: other")
    // A held key, a system or custom rule, a part of a kind Live does not
    // know, and a part missing its fields never run.
    for parts in [[Part(kind: "held")], key("system", ["cmd", "l"]), [Part(kind: "rule")], [Part(kind: "new")],
                  [Part(kind: "target", role: "button")], [Part(kind: "key", rule: "closes")],
                  [Part(kind: "return_field")]] {
      precondition(refused(decide(parts, "send it and close the tab")) == "Not asked: other", parts.first!.kind)
    }
    // The score speaks only when nothing names the target, and stops the
    // step unless he asked for an effect by name.
    let risk = Part(kind: "risk", score: 0.81)
    precondition(refused(decide([risk], "type please send me the report")) == "Not asked: risk")
    precondition(decide([button(["Send"]), risk], "send it") == .run)
    // Names are classed apart: a name cannot carry another cause.
    precondition(refused(decide([button(["Send; risk 0.10 >= 0.6", "Pay"])], "send it")) == "Not asked: payment")
    precondition(refused(decide([button(["OK"], dialog: "", inDialog: true)], "click OK")) == "Not asked: other")
    // A fresh read of the Return target replaces an unknown focus.
    let unknown = [Part(kind: "focus_unknown")]
    precondition(decide(unknown, "search for socks", returns: true, returnTarget: .send)
      == .refuse(outcome: "Not asked: send", message: LiveEffect.send.notDone))
    precondition(LiveIntent.decide(parts: unknown, request: "search for socks", drive: true, routine: true,
                                   pressesReturn: true) == .run)
    // ...but a card or password field is refused even as a routine Return.
    precondition(refused(LiveIntent.decide(parts: unknown, request: "send it", drive: true, routine: true,
                                           returnNames: ["Card number"], pressesReturn: true)) == "Not asked: payment")
    // Tripwires and missing or empty parts stop, in Drive and Background.
    for parts in [[Part(kind: "tripwire")], [risk, Part(kind: "tripwire")], [], nil] as [[Part]?] {
      precondition(decide(parts, "send it") == LiveIntent.uncheckedStop, "\(String(describing: parts))")
      precondition(decide(parts, "send it", drive: false) == LiveIntent.uncheckedStop, "\(String(describing: parts))")
    }
    precondition(decide(key("closes", ["cmd", "w"]), "close the window", drive: false) == LiveIntent.backgroundStop)
    precondition(checked >= 250, "\(checked)")
    print("Live planner approval checks passed")
  }

  static func checkRequestApp() {
    // An Esc marked on the tap's thread is seen at once by a read on main.
    let escape = LiveGuard.EscapeTime()
    DispatchQueue.global().sync { escape.mark(5) }
    precondition(escape.value == 5)
    escape.mark(3)
    precondition(escape.value == 5)
    // A waiting sensitive action runs only in the app it was said in.
    let close = [LiveAction.browser(.closeTab)], open = [LiveAction.openApp("Safari"), .window(.closeWindow)]
    precondition(heardElsewhere(close, heardIn: 10, front: 11) && !heardElsewhere(close, heardIn: 10, front: 10))
    precondition(!heardElsewhere(close, heardIn: nil, front: 11))
    precondition(!heardElsewhere(open, heardIn: 10, front: 11))  // names and opens its app first
    precondition(!heardElsewhere([.browser(.back)], heardIn: 10, front: 11))  // not sensitive
    precondition(heardElsewhere([.edit(.paste)], heardIn: 10, front: nil))
    // Every sensitive action counts, not only the first.
    precondition(heardElsewhere([.browser(.back), .browser(.closeTab)], heardIn: 10, front: 11))
    precondition(!heardElsewhere([.browser(.back), .browser(.closeTab)], heardIn: 10, front: 10))
    let running = [(name: "Zed", bundle: "dev.zed.Zed"), (name: "Finder", bundle: "com.apple.finder")]
    precondition(namedApp(in: "Close the Finder window", running: running)
      == RequestApp(name: "Finder", bundles: ["com.apple.finder"]))
    precondition(namedApp(in: "quit Zed please", running: running) == RequestApp(name: "Zed", bundles: ["dev.zed.Zed"]))
    precondition(namedApp(in: "delete the last line in TextEdit", running: running)?.bundles == ["com.apple.TextEdit"])
    precondition(namedApp(in: "close finder windows", running: running)?.name == "Finder")
    precondition(namedApp(in: "close the active tab in Safari", running: running)?.bundles == ["com.apple.Safari"])
    precondition(namedApp(in: "close this window", running: running) == nil)
    precondition(namedApp(in: "play some music", running: running) == nil)
    // Spoken spellings the router knows, catalog keys, running names.
    let spotify: Set<String> = ["com.spotify.client"]
    for (request, bundles) in [("close the chrome window", ["com.google.Chrome"]),
                               ("close the tab in vs code", ["com.microsoft.VSCode"]),
                               ("delete the line in text edit", ["com.apple.TextEdit"]),
                               ("close the spot ify window", ["com.spotify.client"]),
                               ("quit Google Chrome", ["com.google.Chrome"])] {
      precondition(namedApp(in: request, running: running)?.bundles == Set(bundles), request)
    }
    // Opening phrases, "on X" at the end or before "and", "search X for".
    for request in ["go to Spotify and search for an artist", "reopen Spotify and find another artist",
                    "open Spotify and search for Daft Punk", "launch spotify", "start Spotify now",
                    "switch to Spotify", "bring up Spotify", "play Daft Punk on Spotify",
                    "play Daft Punk on Spotify and turn it up", "search Spotify for Daft Punk"] {
      precondition(namedApp(in: request, running: running)?.bundles == spotify, request)
    }
    precondition(namedApp(in: "turn on spotify radio", running: running) == nil)
    // A running app's name, normalized like the text.
    let busy = running + [(name: "Zoom.us", bundle: "us.zoom.xos")]
    precondition(namedApp(in: "close the zoom us window", running: busy)?.bundles == ["us.zoom.xos"])
    // Installed but not running, outside the catalog: by its display name.
    let slack = namedApp(in: "open Slack and close the thread", running: running)
    precondition(slack?.bundles == [] && slack?.names == ["slack"])
    precondition(slack?.accepts(FrontApp(pid: 9, bundle: "com.tinyspeck.slackmacgap", name: "Slack")) == true)
    precondition(slack?.accepts(FrontApp(pid: 9, bundle: "dev.zed.Zed", name: "Zed")) == false)
    // A longer name is not read again as a shorter one inside it.
    precondition(namedApp(in: "close the Safari Technology Preview window", running: running)?.name
      == "Safari Technology Preview")
    // Several apps: all of them.
    let both = namedApp(in: "copy the title from Safari and paste it in Notes", running: running)
    precondition(both?.bundles == ["com.apple.Safari", "com.apple.Notes"] && both?.name == "Notes, Safari")
    print("Live request app checks passed")
  }

  /// Diagnostics count stale_target reasons and commands that ran only
  /// because of changed cells, from the commands' local diagnostics.
  static func checkFrameCounters() {
    var performance = LivePerformance()
    performance.frameCheck(error: "stale_target", diagnostic: "region_changed · frame_age 0.2s · sample_age 0.1s")
    performance.frameCheck(error: "stale_target", diagnostic: "front_changed:moved · frame_age 0.2s · sample_age 0.1s")
    performance.frameCheck(error: nil, diagnostic: "region_cells_passed · frame_age 0.2s · sample_age 0.1s")
    performance.frameCheck(error: nil, diagnostic: "frame_age 0.2s · sample_age 0.1s")
    performance.frameCheck(error: "stale_target", diagnostic: nil)
    precondition(performance.summary.contains(
      "Frame checks · region_cells_passed 1 · stale:front_changed 1 · stale:region_changed 1"), performance.summary)
    precondition(!performance.summary.contains("display lead"))
    performance.displayLead((max: 0.012, drops: 0))
    performance.displayLead((max: 0.004, drops: 2))
    precondition(performance.summary.contains(
      "Capture · largest display lead 12.0 ms · up to 2 frames dropped ahead in one session"), performance.summary)
    print("Live frame check counters passed")
  }

  /// Pointer refusals follow the window under the point, not the frontmost app.
  static func checkProtectedWindows() {
    func window(_ pid: pid_t, _ rect: CGRect, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
      [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
       kCGWindowBounds as String: ["X": rect.minX, "Y": rect.minY, "Width": rect.width, "Height": rect.height]]
    }
    let me: pid_t = 1, settings: pid_t = 2, safari: pid_t = 3, overlay: pid_t = 4
    let isProtected = { (pid: pid_t) in pid == settings }
    // Front to back: Sidekick's pill, another app's click-through overlay,
    // System Settings on the left, Safari on the right.
    let windows = [window(me, CGRect(x: 0, y: 0, width: 2000, height: 40), layer: 25),
                   window(overlay, CGRect(x: 0, y: 0, width: 2000, height: 2000), layer: 101),
                   window(settings, CGRect(x: 0, y: 0, width: 600, height: 800)),
                   window(safari, CGRect(x: 500, y: 0, width: 1000, height: 800)),
                   window(settings, CGRect(x: 1600, y: 0, width: 200, height: 100), layer: 8, alpha: 0)]
    func owner(_ x: CGFloat, _ y: CGFloat) -> pid_t? {
      windowOwner(at: CGPoint(x: x, y: y), windows: windows, me: me, isProtected: isProtected)
    }
    precondition(owner(900, 400) == safari)  // Safari with System Settings open beside it
    precondition(owner(100, 400) == settings && owner(10, 10) == settings)  // under Sidekick's pill
    precondition(owner(550, 400) == settings)  // overlapping: the front window wins
    precondition(owner(1700, 50) == nil)  // invisible protected window, overlay only
    // A protected app's panel above normal windows refuses at any layer.
    let sheet = [window(settings, CGRect(x: 800, y: 300, width: 200, height: 200), layer: 8)] + windows
    precondition(windowOwner(at: CGPoint(x: 900, y: 400), windows: sheet, me: me, isProtected: isProtected) == settings)
    // An overlay of an unprotected app at a high layer is skipped, not trusted.
    let float = [window(safari, CGRect(x: 0, y: 0, width: 300, height: 300), layer: 3)] + windows
    precondition(windowOwner(at: CGPoint(x: 100, y: 100), windows: float, me: me, isProtected: isProtected) == settings)
    precondition(protectedMessage("Passwords") == "I can’t click or type in Passwords. Sidekick never controls protected apps like Passwords or Keychain Access.")
    // System Settings is driven like any other app.
    precondition(!LiveAppCatalog.plannerRefused.contains("com.apple.systempreferences"))
    precondition(!LiveAppCatalog.protectedApps.contains("com.apple.systempreferences"))
    for id in ["com.apple.Passwords", "com.apple.keychainaccess", "com.apple.SecurityAgent", "com.apple.loginwindow"] {
      precondition(LiveAppCatalog.plannerRefused.contains(id), id)
    }
    precondition(LiveAppCatalog.plannerRefused == LiveAppCatalog.protectedApps)
    print("Live protected window checks passed")
  }
}

extension LiveController {
  private static func checkSpokenControls(_ log: Diagnostics) {
    // A delayed final transcript may stop work after a predecessor failed.
    // Neither a timed wait, resumption nor literal text is a safety control.
    for phrase in ["Stop", "Stop listening", "Cancel", "Pause", "Wait", "Cancel then stop now"] {
      precondition(LiveRouter.route(phrase).isSafetyControl)
    }
    for phrase in ["Type stop", "Type stop listening", "Wait ten seconds", "Resume Live", "Open Notes"] {
      precondition(!LiveRouter.route(phrase).isSafetyControl)
    }
    let test = LiveController(diagnostics: log)
    let manual = "typed e\u{301}"
    // A stale failure cannot touch the new queue. The owning failure
    // must discard every dependent request and notify each speaker once.
    for depth in [1, 2, 8] {
      var failures = [UUID]()
      test.onFailedTurn = { failures.append($0) }
      test.working = true
      test.draft = manual
      let ids = (0..<depth).map { _ in UUID() }
      test.queue = ids.enumerated().map { ("", $0.element, $0.offset.isMultiple(of: 2), nil) }
      let spoken = test.queue.filter { $0.spoken }.map { $0.id }
      test.completeTurn(UUID(), outcome: "Stale", message: "")
      precondition(test.working && test.queue.map({ $0.id }) == ids && failures.isEmpty)
      test.completeTurn(test.operationID, outcome: "Unverified", message: "")
      precondition(!test.working && test.queue.isEmpty && failures == spoken)
      precondition(test.draft.utf8.elementsEqual(manual.utf8))
    }
    test.onFailedTurn = nil
    // A streamed answer's guard ends with its last line. Queued lines add up.
    for queued in [false, true] {
      let now = ProcessInfo.processInfo.systemUptime
      for _ in 0..<5 {
        let line = String(repeating: "word ", count: 20)
        if queued { test.rememberReply(line) } else { test.rememberPlayedReply(line) }
      }
      precondition((test.spokenReplies.last!.until > now + 20) == queued)
      test.spokenReplies.removeAll()
    }
    // Echoes belong to capture, even if playback expires or starts during decode.
    for (phrase, fragment) in [("Open Notes", false), ("In blue.", true)] {
      for echo in [false, true] {
        test.beginWait(30)
        test.draft = manual
        if echo { test.rememberReply(phrase) }
        let replies = test.activeSpokenReplies()
        if echo { test.spokenReplies[0].until = 0 } else { test.rememberReply(phrase) }
        precondition((test.speechOwner != nil) == echo)
        test.send(phrase, spoken: true, capturedReplies: replies)
        precondition(test.working == (echo || !fragment))
        precondition(test.queue.count == (!echo && !fragment ? 1 : 0))
        precondition(test.draft.utf8.elementsEqual(manual.utf8))
        test.stop()
      }
    }
    for tail in ["Stop listening.", "Pause.", "Please pause Live.", "Please pass Live.", "Please pause.",
                 "Don't pause Live.", "Type Stop listening.", "Don't stop listening."] {
      test.beginWait(30)
      test.rememberReply("Open Safari")
      test.send("Open Safari. " + tail, spoken: true, capturedReplies: test.activeSpokenReplies())
      precondition((test.status == "Stopped") == (tail == "Stop listening."))
      precondition((test.status == "Paused") == (tail == "Please pause Live."))
      precondition(test.queue.isEmpty && !test.working && test.draft.utf8.elementsEqual(manual.utf8))
      test.stop()
    }
    test.provider = "Demo"
    // Approval and delivery are separate MainActor turns. Stop can even
    // reenter while the second eligibility check is in progress.
    precondition(test.demo)
    for (event, probes) in [("current", 2), ("late setup", 1), ("busy", 2), ("stop", 1), ("reentrant", 2)] {
      var reads = 0, starts = 0
      test.readyAtApproval = { [weak test] in
        reads += 1
        if reads == 2 && event == "reentrant" { test?.stop() }
        return reads == 1 ? event != "late setup" : event != "busy"
      }
      test.onListeningReady = { starts += 1 }
      test.consent = true
      precondition(starts == 0 && reads == 1)
      if event == "stop" { test.stop() }
      let deadline = Date().addingTimeInterval(1)
      repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
      while reads < probes && Date() < deadline
      precondition(reads == probes && starts == (event == "current" ? 1 : 0))
      test.consent = false
    }
    test.readyAtApproval = nil
    test.onListeningReady = nil
    for spoken in [true, false] {
      for (phrase, status) in [("Stop", "Stopped"), ("Turn off the mic", "Stopped"),
                               ("Pause", "Paused"), ("Wait", "Paused"), ("Cancel", "Cancelled")] {
        test.beginWait(30)
        test.rememberReply("Open Notes")
        test.rememberReply(phrase)
        test.send("OPEN NOTES!", spoken: true)
        precondition(test.queue.isEmpty)
        test.send("Open Notes", spoken: false)
        precondition(test.queue.count == 1 && test.working)
        test.send(phrase, spoken: spoken, capturedReplies: test.activeSpokenReplies())
        precondition(test.draft.utf8.elementsEqual(manual.utf8))
        precondition(!test.active && test.status == status && test.queue.isEmpty)
        precondition(test.execution == nil && test.client == nil && test.brain == nil)
      }
    }
    test.rememberReply("Please open Notes")
    let beforeSafari = test.activeSpokenReplies()
    test.rememberReply("Open Safari")
    let both = test.activeSpokenReplies()
    precondition(!test.isSpokenReply("Open Safari", captured: beforeSafari))
    precondition(test.isSpokenReply("Open Notes. Open Safari.", captured: both))
    precondition(test.isSpokenReply("OPEN notes!") && !test.isSpokenReply("Open note"))
    test.spokenReplies[0].until = 0
    precondition(!test.isSpokenReply("open notes") && test.isSpokenReply("open Safari"))
    test.stop()
    precondition(!test.isSpokenReply("Open Safari"))
    precondition(test.isSpokenReply("Open Safari", captured: both))
    precondition(!test.isSpokenReply("Open Notes then Open Safari", captured: both))
    for request in ["Open Sephora Console.", "Please open codecs.", "Open shut GPT, select all.",
                    "Open TextEdit", "Type Open Safari Council", "Search for open codecs"] {
      let route = LiveRouter.route(request)
      let suspect: Bool
      switch route { case .lookup, .planner: suspect = true; default: suspect = false }
      precondition(test.mixedReply(request, route: route, replies: both) == suspect)
      precondition(!test.mixedReply(request, route: route, replies: []))
    }
    for (spoken, alias, other) in [
      ("Open Chat GPT.", "OpenChat GPT.", "Open Notes."),
      ("Set volume to forty percent.", "Set volume to 40%.", "Set volume to 41%.")
    ] {
      test.rememberReply(spoken)
      let snapshot = test.activeSpokenReplies()
      test.stop()
      precondition(!test.isSpokenReply(alias) && test.isSpokenReply(alias, captured: snapshot))
      for value in [other, "Type " + alias, "Search for " + alias] {
        precondition(!test.isSpokenReply(value, captured: snapshot))
      }
    }
    // An idle typed cancellation owns any earlier unfinished recognition.
    // A spoken cancellation is already ordered before later utterances.
    for phrase in ["Cancel", "Never mind"] {
      for listening in [true, false] {
        for spoken in [true, false] {
          var revoked = 0
          test.listening = listening
          test.onCancelPendingSpeech = { revoked += 1 }
          test.send(phrase, spoken: spoken)
          precondition(revoked == (listening && !spoken ? 1 : 0) && test.status == "Cancelled")
        }
      }
    }
  }
}
