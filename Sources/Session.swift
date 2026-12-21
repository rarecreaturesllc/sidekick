import AVFoundation
import Carbon.HIToolbox
import FluidAudio
import Speech
import SwiftUI
import Synchronization

enum Phase { case ready, loading, preparing, listening, finishing, retry, error }

// Speech can revise its entire current phrase. The user owns the words
// they've corrected, including an intentional deletion of every word.
struct DictationDraft {
  private(set) var prefix: String?
  private(set) var speech = ""
  private var manual = IndexSet()

  func finalized(_ words: String) -> String {
    FillerRemoval.clean(joining(words), preserving: manual)
  }

  mutating func commitVisibleWords() {
    prefix = text
    speech = ""
  }

  var edited: Bool { prefix != nil }
  var text: String { joining(speech) }

  mutating func recognize(_ words: String) { speech = words }

  // Start a fresh segment only when an edit commits recognized words.
  // Typing several characters must not restart recognition for every key.
  mutating func edit(_ value: String, replacing range: NSRange? = nil) -> Bool {
    let before = text
    if value == before { return false }
    // Keep the origin of typed spans when an edit freezes an ASR segment.
    // NSTextView replacement ranges use UTF-16 offsets, including emoji.
    let count = value.utf16.count
    if let range, range.location <= before.utf16.count,
      range.length <= before.utf16.count - range.location,
      count >= before.utf16.count - range.length
    {
      let delta = count - before.utf16.count
      manual.remove(integersIn: range.location..<NSMaxRange(range))
      manual.shift(startingAt: NSMaxRange(range), by: delta)
      manual.insert(integersIn: range.location..<(NSMaxRange(range) + delta))
    } else {
      // A committed IME edit may not include a range. Trust its entire result.
      manual = IndexSet(integersIn: 0..<count)
    }
    // When a word occurs twice, its spelling alone cannot tell us which
    // occurrence was deleted. Use the editor's original UTF-16 range.
    if edited, !speech.isEmpty, value.hasSuffix(speech),
      range.map({ NSMaxRange($0) <= before.utf16.count - speech.utf16.count })
        ?? !before.hasPrefix(value)
    {
      self.prefix = String(value.dropLast(speech.count))
      return false
    }
    let cut = !speech.isEmpty
    prefix = value
    speech = ""
    return cut
  }

  func joining(_ words: String) -> String {
    guard let prefix, let last = prefix.last else { return words }
    guard let first = words.first else { return prefix }
    let spaced =
      !last.isWhitespace && !first.isWhitespace
      && !"([{“‘/-".contains(last) && !".,!?;:%…)]}”’/-".contains(first)
    return prefix + (spaced ? " " : "") + words
  }
}

// Waveform updates should never redraw the dashboard or all of History.
@MainActor final class Meter: ObservableObject {
  @Published var levels = Array(repeating: 0.0, count: 28)
  private var last = ContinuousClock.now
  func reset() {
    levels = Array(repeating: 0.0, count: 28)
    last = .now
  }
  func append(_ value: Double) {
    let now = ContinuousClock.now
    guard now - last >= .milliseconds(32) else { return }
    last = now
    levels = levels.dropFirst() + [value]
  }
}

@MainActor final class Session: ObservableObject {
  @Published var phase: Phase = .ready { didSet { changed() } }
  @Published var liveMode = false {
    didSet {
      if oldValue != liveMode {
        cancelForModeSwitch()
      }
    }
  }
  var requestDictation: (() -> Bool)?
  // A Live turn keeps its speech trace through the synchronous handoff to
  // the planner. Teardown clears the ID before a new recording can start.
  private(set) var diagnosticID: UUID?
  private var lastDictation: (fingerprint: Int, at: ContinuousClock.Instant)?
  private var undoMonitor: Any?
  private var undoTimeout: Task<Void, Never>?

  private func trace(_ stage: String, _ detail: String = "", suspected: Bool = false) {
    guard let id = diagnosticID else { return }
    Diagnostics.shared.event(stage, detail, id: id, suspected: suspected)
  }

  private func endTrace(_ outcome: String) {
    guard let id = diagnosticID else { return }
    diagnosticID = nil
    Diagnostics.shared.finish(id, outcome)
  }

  private func recognized(_ text: String) {
    guard diagnosticID != nil, Diagnostics.shared.enabled else { return }
    if let diagnosticID { Diagnostics.shared.receivedSpeech(diagnosticID) }
    trace("Recognition complete", "\(text.count) characters", suspected: text.isEmpty)
    guard !text.isEmpty else { return }
    if Diagnostics.shared.includeText { trace(liveMode ? "Spoken request" : "Dictation", text) }
    guard !liveMode else { return }
    // Keep only a process-local digest for detecting a quick retry.
    let fingerprint = text.lowercased().filter { $0.isLetter || $0.isNumber }.hashValue
    if let previous = lastDictation, previous.fingerprint == fingerprint,
      ContinuousClock.now - previous.at < .seconds(90)
    {
      trace("Repeated dictation", suspected: true)
    }
    lastDictation = (fingerprint, .now)
  }

  private func stopUndoWatch() {
    if let undoMonitor { NSEvent.removeMonitor(undoMonitor) }
    undoMonitor = nil
    undoTimeout?.cancel()
    undoTimeout = nil
  }

  // This is a hint, not proof of undo. Observe just the first key in a short
  // window when already allowed. Never request access or store keystrokes.
  private func watchForUndo(_ id: UUID) {
    stopUndoWatch()
    guard Diagnostics.shared.enabled, CGPreflightListenEventAccess(),
      let target = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
    let deadline = ContinuousClock.now + .seconds(5)
    undoMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
      self?.stopUndoWatch()
      guard ContinuousClock.now <= deadline, !IsSecureEventInputEnabled(),
        NSWorkspace.shared.frontmostApplication?.processIdentifier == target,
        event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
        event.charactersIgnoringModifiers?.lowercased() == "z" else { return }
      Diagnostics.shared.event("Possible immediate undo", id: id, suspected: true)
    }
    guard undoMonitor != nil else { return }
    undoTimeout = Task { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      if !Task.isCancelled { self?.stopUndoWatch() }
    }
  }

  var onLiveTurn: ((String) -> Void)?
  var onPauseLive: (() -> Void)?
  var onEndLive: (() -> Void)?
  @Published var screenShared = false
  var onInserted: (() -> Void)?
  @Published private(set) var hearingVoice = false
  @Published var expandedLive = false { didSet { if oldValue != expandedLive { changed() } } }
  var inlineLiveControls: Bool { liveMode && (phase == .listening || phase == .preparing) }
  var smallLive: Bool { inlineLiveControls && !expandedLive }
  var recognizing: Bool { !liveDecodes.isEmpty }
  private var endpoint: LiveEndpoint?
  @Published private(set) var editingTurn = false

  // Clicking into the transcript disarms the endpoint even before the first
  // keystroke. The user must explicitly finish an edited Live request.
  func editingBegan() {
    guard liveMode, phase == .listening else { return }
    cancelShortCheck()
    editingTurn = true
    endpoint = nil
  }

  func cancelForModeSwitch() {
    gesture.reset(releaseKey: true)
    cancel()
  }

  @Published var preview = ""
  private var draft = DictationDraft()
  private var segment = 0
  var hasEdits: Bool { draft.edited }
  var endEditing: () -> Void = {}
  @Published var notice = ""
  let meter = Meter()
  @Published var startedAt: Date?
  @Published var inputReady = false
  @Published var retryTitle = "Retry"
  @Published var recoveryAction: String?
  @Published var queued = false
  var showInsertion: () -> Void = {}
  var retryShortcut: () -> Void = {}
  var chooseShortcut: (DictationShortcut) -> Void = { _ in }
  var hideDashboard: () -> Void = {}
  private var recover: (() -> Void)?
  @Published private(set) var nativeInputReady = false
  func refreshInput() {
    let native = Insertion.shared.ready
    let canType = native || AXIsProcessTrusted()
    if nativeInputReady != native { nativeInputReady = native }
    if inputReady != canType { inputReady = canType }
  }

  func enableTyping() {
    refreshInput()
    if !inputReady { Insertion.shared.enableNative(); refreshInput() }
    guard !inputReady else { return }
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    if !AXIsProcessTrustedWithOptions(options as CFDictionary) {
      NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    refreshInput()
  }
  func resolveError() {
    let action = recover
    cancel()
    action?()
  }
  private var stagedEntry: UUID?
  private var recordingPermit: UUID?
  private var finalized: String?

  func beginHistory() {
    recordingPermit = liveMode ? nil : history?.recordingPermit
  }

  func stageFinal(_ text: String) {
    if let recordingPermit, recordingPermit == history?.recordingPermit { finalized = text }
  }

  func saveFinal() {
    let permit = recordingPermit
    let text = finalized
    recordingPermit = nil
    finalized = nil
    guard !liveMode, let permit, permit == history?.recordingPermit, let text else { return }
    stagedEntry = history?.add(text)
  }

  // Sleep and termination can interrupt a finished dictation during delivery.
  func flushForInterruption() {
    saveFinal()
    history?.flush()
  }

  func stageSample() {
    guard inputReady, !busy, phase != .retry else { return }
    stageForInsertion("Hello from Sidekick.")
  }

  func stageForInsertion(_ text: String, entryID: UUID? = nil) {
    guard !busy, !text.isEmpty else { return }
    if liveMode && requestDictation?() != true { return }
    guard !liveMode else { return }
    cancel()
    hideDashboard()
    diagnosticID = Diagnostics.shared.begin("Insertion")
    stagedEntry = entryID
    preview = text
    retryTitle = "Insert"
    notice = "Click a text field, then insert."
    Insertion.shared.requestEditorTree()
    phase = .retry
  }
  @Published var shortcut = true
  @Published var binding: DictationShortcut = .optionSpace
  @Published var shortcutIssue: String?
  @Published var prepared = SecondPass.localModels != nil
  @Published var progress = 0
  @Published var keysUnavailable = false
  @Published var returnPending = false
  @Published var returnArmed = false
  var history: History? {
    didSet {
      oldValue?.didPrune = nil
      history?.didPrune = { [weak self] entries in
        guard let self, let staged = self.stagedEntry,
          !entries.contains(where: { $0.id == staged })
        else { return }
        self.stagedEntry = nil
        if self.phase == .retry || self.phase == .finishing { self.cancel() }
      }
    }
  }
  var showSetup: () -> Void = {}
  var gesture = GestureState()
  var holdMode: Bool { UserDefaults.standard.bool(forKey: "hold") }
  var autoMode: Bool { UserDefaults.standard.bool(forKey: "adaptiveHold") }
  var changed: () -> Void = {}
  var busy: Bool { [.loading, .preparing, .listening, .finishing].contains(phase) }
  private let model = SecondPass()
  private(set) var voiceWorker: ModelSpeech?

  func setVoiceWorker(_ next: ModelSpeech?) {
    guard next !== voiceWorker else { return }
    let previous = voiceWorker
    voiceWorker = next
    warmup?.cancel()
    warmup = nil
    idle?.cancel()
    prepared = next != nil || SecondPass.localModels != nil
    Task { [model] in
      if let previous { await previous.unload() }
      if next != nil { await model.unload() }
    }
    if prepared { warmModel() }
  }

  private var current: Capture?
  private var operation: Task<Void, Never>?
  private var warmup: Task<Void, Error>?
  private var previewWarmup: Task<LivePreview, Error>?
  private var reader: Task<String, Error>?
  private var idle: Task<Void, Never>?
  private var deadline: Task<Void, Never>?
  private var observer: NSObjectProtocol?
  private var generation = 0

  func key(down pressed: Bool, at time: TimeInterval) {
    let mode: GestureState.Mode = autoMode ? .auto : (holdMode ? .hold : .toggle)
    let action = gesture.handle(down: pressed, phase: phase, mode: mode, at: time)
    if queued != gesture.pending { queued = gesture.pending }
    switch action {
    case .start:
      begin()
    case .finish: complete()
    case .none: break
    }
  }

  func complete() {
    if phase == .listening { finish() } else if phase == .preparing { cancel() }
  }

  func toggle() {
    if phase == .listening { finish() } else if !busy { begin() }
  }

  func prepareModel() {
    guard !busy, !prepared, voiceWorker == nil else { return }
    cancel()
    idle?.cancel()
    diagnosticID = Diagnostics.shared.begin("Parakeet download")
    progress = 0
    let token = generation
    phase = .loading
    operation = Task {
      do {
        try await model.prepare(download: true) { [weak self = self] value in
          Task { @MainActor in
            guard let self, self.generation == token else { return }
            self.progress = Int(value.fractionCompleted * 100)
          }
        }
        try Task.checkCancellation()
        prepared = true
        endTrace("Downloaded")
        releaseWhenIdle()
        phase = .ready
      } catch { if !Task.isCancelled { fail(error) } }
    }
  }

  func warmModel() {
    guard prepared, warmup == nil else { return }
    warmup = Task { [model, voiceWorker] in
      if let voiceWorker { try await voiceWorker.prepare() }
      else { try await model.prepare(download: false) }
    }
    if !busy { releaseWhenIdle() }
  }

  private func releaseWhenIdle() {
    // One unused, single-session analyzer at most. This opens no audio
    // device and never downloads assets. Prepare again after a recording.
    if prepared, previewWarmup == nil, !UserDefaults.standard.bool(forKey: "compact"),
      AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    {
      previewWarmup = Task.detached(priority: .utility) { try await LivePreview(mode: .warmup) }
    }
    idle?.cancel()
    idle = Task {
      try? await Task.sleep(for: .seconds(300))
      if !Task.isCancelled {
        warmup = nil
        previewWarmup?.cancel()
        previewWarmup = nil
        if let voiceWorker { await voiceWorker.unload() }
        else { await model.unload() }
      }
    }
  }

  // Discarding a Live recording must end the listener as well as its current tap.
  func discardRecording() {
    if liveMode && (phase == .listening || phase == .preparing), let onEndLive {
      onEndLive()
    } else {
      cancel()
    }
  }

  func cancel(preservingPress: Bool = false) {
    endEditing()
    if diagnosticID != nil {
      if liveMode && !editingTurn && endpoint?.hasVoice == false {
        endTrace("Listening ended")
      } else {
        trace("Cancelled", String(describing: phase), suspected: busy)
        endTrace("Cancelled")
      }
    }
    Insertion.shared.reset()
    Insertion.shared.releaseEditorTree()
    generation += 1
    cancelShortCheck()
    for (id, work) in liveDecodes {
      work.cancel()
      Diagnostics.shared.finish(id, "Live handoff cancelled")
    }
    liveDecodes.removeAll()
    voiceReplies.removeAll()
    hearingVoice = false
    expandedLive = false
    lastDecode = nil
    releaseWhenIdle()
    operation?.cancel()
    reader?.cancel()
    deadline?.cancel()
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    current?.stop()
    current = nil
    reader = nil
    if !preservingPress { gesture.reset() }
    queued = false
    startedAt = nil
    recoveryAction = nil
    recover = nil
    retryTitle = "Retry"
    finalized = nil
    recordingPermit = nil
    stagedEntry = nil
    draft = DictationDraft()
    preview = ""
    notice = ""
    phase = .ready
  }

  private func fail(_ error: Error) {
    let detail = (error is VoiceError || error is NoSpeech)
      ? error.localizedDescription : "\(type(of: error)) (\((error as NSError).code))"
    trace("Error during \(phase)", detail, suspected: true)
    endTrace("Failed")
    let pauseWork = liveMode && (phase == .listening || phase == .preparing)
    cancel()
    if pauseWork { onPauseLive?() }
    if let voice = error as? VoiceError {
      switch voice {
      case .microphone, .device:
        recoveryAction = "Settings"
        let link =
          voice == .microphone
          ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
          : "x-apple.systempreferences:com.apple.Sound-Settings.extension?input"
        recover = { if let url = URL(string: link) { NSWorkspace.shared.open(url) } }
      case .missing:
        prepared = false
        recoveryAction = "Set up"
        recover = showSetup
      default: break
      }
    } else if !prepared {
      recoveryAction = "Set up"
      recover = showSetup
    }
    notice = error.localizedDescription
    phase = .error
  }

  private var lastAudioRestart: ContinuousClock.Instant?

  // An audio route change invalidates the converter and any partial speech.
  // Allow one restart per 10 s, with time for the new device to settle.
  private func audioInterrupted() {
    guard liveMode, !editingTurn, listeningAllowed?() == true,
      lastAudioRestart.map({ ContinuousClock.now - $0 >= .seconds(10) }) ?? true
    else { fail(VoiceError.audio); return }
    lastAudioRestart = .now
    trace("Restarting microphone", suspected: true)
    let interrupted = endpoint?.hasVoice == true || !liveDecodes.isEmpty
    cancel()
    if interrupted { onLiveNotice?("Microphone changed. Please repeat your request.") }
    let token = generation
    phase = .preparing
    operation = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
      guard let self, self.generation == token, self.phase == .preparing else { return }
      guard self.listeningAllowed?() == true else { self.onEndLive?(); return }
      self.operation = nil
      self.begin()
    }
  }

  private func begin() {
    stopUndoWatch()
    guard prepared else {
      let id = Diagnostics.shared.begin(liveMode ? "Live" : "Dictation")
      Diagnostics.shared.event("Speech model unavailable", id: id, suspected: true)
      Diagnostics.shared.finish(id, "Setup required")
      showSetup()
      return
    }
    if phase != .ready { cancel(preservingPress: true) }
    diagnosticID = Diagnostics.shared.begin(liveMode ? "Live" : "Dictation")
    guard !IsSecureEventInputEnabled() else {
      trace("Secure input enabled", suspected: true)
      endTrace("Blocked")
      if liveMode { onPauseLive?() }
      notice = "Secure input is on. Choose a regular text field."
      phase = .error
      return
    }
    idle?.cancel()
    let token = generation
    trace("Preparing speech", voiceWorker == nil ? "Parakeet" : "Local Live model")
    meter.reset()
    editingTurn = false
    endpoint = liveMode ? LiveEndpoint() : nil
    beginHistory()
    phase = .preparing
    operation = Task {
      do {
        try Task.checkCancellation()
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
          guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw VoiceError.microphone
          }
        }
        try Task.checkCancellation()
        if liveMode {
          let allowed = listeningAllowed?() == true && !IsSecureEventInputEnabled()
          guard token == generation, phase == .preparing, !Task.isCancelled else { return }
          guard allowed else { onEndLive?(); return }
        }
        let liveText = !UserDefaults.standard.bool(forKey: "compact")
        let capture = Capture(preview: liveText, live: liveMode)
        current = capture
        try capture.start { [weak self = self] value, duration in
          DispatchQueue.main.async {
            guard let self, token == self.generation, self.phase == .listening else { return }
            if value < 0 {
              self.audioInterrupted()
              return
            }
            self.meter.append(value)
            if self.liveMode && self.current?.consumeLiveWindow() != true { return }
            if self.liveMode && !self.editingTurn {
              let done = self.endpoint?.ingest(level: value, duration: duration) == true
              if value >= 0.12 {
                self.cancelShortCheck()
              } else if !done, self.endpoint?.takeOfflineControlCheck() == true, let capture = self.current {
                self.checkShortControl(capture)
              }
              let speaking = self.endpoint?.hasVoice == true
              if speaking != self.hearingVoice {
                if speaking {
                  self.onLiveVoiceOnset?()
                  self.voiceEpoch = self.liveActionEpoch
                  self.voiceOwner = self.liveFailureOwner?()
                }
                self.voiceReplies = speaking ? (self.liveReplySnapshot?() ?? []) : []
                self.hearingVoice = speaking
              }
              if done {
                self.complete()
              } else if self.endpoint?.hasVoice == false {
                self.current?.trimWaitingAudio(recentSound: self.endpoint?.recentSound == true)
                self.finishShortCheck()
              }
            }
          }
        }
        guard token == generation else {
          capture.stop()
          return
        }
        observer = NotificationCenter.default.addObserver(
          forName: .AVAudioEngineConfigurationChange,
          object: capture.engine, queue: .main
        ) { [weak self = self] _ in
          Task { @MainActor in
            if self?.generation == token && self?.phase == .listening {
              self?.audioInterrupted()
            }
          }
        }
        trace("Listening", liveText ? "Preview enabled" : "Compact")
        if !liveMode { Insertion.shared.requestEditorTree() }
        startedAt = Date()
        phase = .listening
        warmModel()
        if liveText {
          startPreview(capture)
        } else {
          previewWarmup?.cancel()
          previewWarmup = nil
        }
        if liveMode { scheduleLiveLimit(capture); return }
        deadline = Task {
          try? await Task.sleep(for: .seconds(Capture.maximumSeconds))
          guard !Task.isCancelled, token == generation, phase == .listening else { return }
          trace("Recording time limit reached", suspected: true)
          finish()
        }
      } catch { if token == generation { fail(error) } }
    }
  }

  // The microphone outlives individual requests. Keep final recognition serialized
  // so a fast second request cannot overtake a slower first one.
  @Published private var liveDecodes: [UUID: Task<Void, Never>] = [:]
  private var lastDecode: Task<Void, Never>?
  private(set) var liveTurnID: UUID?
  var liveFailureOwner: (() -> LiveEndpoint.LiveOwner?)?
  var onLiveVoiceOnset: (() -> Void)?
  var onLivePreview: ((String) -> Void)?
  // The decoder may finish well after playback. Keep only the process-local
  // reply fingerprints active at voice onset or at the end of this segment.
  var liveReplySnapshot: (() -> [[Int]])?
  private var voiceReplies = [[Int]]()
  private(set) var liveTurnReplies: [[Int]]?
  // An unsuccessful predecessor also invalidates speech already committed
  // to the serial decoder. Let final Stop and Pause controls through.
  private var liveActionEpoch = 0
  // A discarded false start will acquire a fresh epoch on the next voice onset.
  private var voiceEpoch = 0
  private var voiceOwner: LiveEndpoint.LiveOwner?
  private var negativePrefix = LiveEndpoint.NegativePrefix()
  private var liveTargets = LiveSpeechTargets()

  func destinationFailed(_ id: UUID) {
    liveTargets.failed(id, token: generation, part: segment)
  }

  // Successful keyboard work does not advance the speech segment counter.
  func completedManualTurn() { liveTargets.completedManualTurn() }

  func revokePendingLiveActions() { liveActionEpoch &+= 1 }
  var onLiveNotice: ((String) -> Void)?
  var listeningAllowed: (() -> Bool)?

  // No timely final preview. Inspect one recent tail without splitting the capture.
  // A probe cannot invoke the planner, enqueue work, replay or publish text.
  var onCancelLiveAction: (() -> Void)?
  private var shortProbe: Task<Void, Never>?
  private var probeAfter: ContinuousClock.Instant?

  // A short prefix like ‘stop’ can become ‘stop the music’. Only
  // buffered audio silence, never a wall-clock timer, completes a request.
  private var shortDecision: (control: LiveControl, token: Int, part: Int, until: ContinuousClock.Instant)?

  private var shortRevision = 0

  // A lost listener cannot clear a queued request to run.
  var pendingWaitSpeech: Bool? {
    guard liveMode, phase == .listening, listeningAllowed?() == true else { return nil }
    return hearingVoice || editingTurn || !liveDecodes.isEmpty || endpoint?.awaitingShortControl == true
      || shortProbe?.isCancelled == false || shortDecision != nil
  }

  private func cancelShortCheck() {
    shortRevision &+= 1
    shortProbe?.cancel()
    shortDecision = nil
  }

  private func finishShortCheck() {
    guard let decision = shortDecision, endpoint?.quietForControl == true else { return }
    let revision = shortRevision
    shortDecision = nil
    guard let capture = current, listeningAllowed?() == true, !IsSecureEventInputEnabled(),
      liveMode, phase == .listening, !editingTurn, current === capture,
      generation == decision.token, segment == decision.part, ContinuousClock.now <= decision.until,
      revision == shortRevision, endpoint?.quietForControl == true,
      endpoint?.permitsOfflineControl(decision.control) == true else { return }
    negativePrefix = .init()
    switch decision.control {
    case .stop, .stopListening: onEndLive?()
    case .pause: onPauseLive?()
    case .cancel: onCancelLiveAction?()
    default: break
    }
  }

  private func checkShortControl(_ capture: Capture) {
    let initialRevision = shortRevision
    let now = ContinuousClock.now
    guard voiceWorker == nil, shortProbe == nil, liveDecodes.isEmpty, probeAfter.map({ now >= $0 }) ?? true,
      listeningAllowed?() == true, !IsSecureEventInputEnabled(),
      liveMode, phase == .listening, !editingTurn, current === capture else { return }
    guard shortRevision == initialRevision else { return }
    let tail = capture.shortControlTail()
    guard !tail.isEmpty else { return }
    let token = generation, part = segment
    probeAfter = now + .seconds(3)
    shortProbe = Task { [weak self, weak capture, model, warmup] in
      // Never replace an in-flight probe, including a cancelled decoder that
      // has not yet returned. Only this task may release the slot.
      defer { self?.shortProbe = nil }
      do {
        try Task.checkCancellation()
        let samples = DictationAudio.controlInput(tail)
        guard !samples.isEmpty else { return }
        try await warmup?.value
        try Task.checkCancellation()
        guard ContinuousClock.now - now <= .milliseconds(1500) else { return }
        let words = try await model.decode(samples)
        guard !Task.isCancelled, !words.isEmpty, words.utf8.count <= 160,
          case .control(let control) = LiveRouter.route(FillerRemoval.clean(words)),
          LiveRouter.playerCommand(FillerRemoval.clean(words)) == nil,
          let self, let capture, self.listeningAllowed?() == true, !IsSecureEventInputEnabled(),
          !Task.isCancelled, self.generation == token, self.segment == part,
          self.liveMode, self.phase == .listening, self.current === capture, !self.editingTurn,
          self.endpoint?.permitsOfflineControl(control) == true,
          ContinuousClock.now - now <= .milliseconds(1500) else { return }
        self.shortDecision = (control, token, part, now + .milliseconds(1500))
        self.finishShortCheck()
      } catch { /* A rejected noise probe is silent. */ }
    }
  }

  private func resetLiveSegment(_ capture: Capture) {
    cancelShortCheck()
    reader?.cancel()
    reader = nil
    segment += 1
    draft = DictationDraft()
    preview = ""
    editingTurn = false
    voiceReplies.removeAll()
    hearingVoice = false
    expandedLive = false
    endpoint = LiveEndpoint()
    startedAt = Date()
    if !UserDefaults.standard.bool(forKey: "compact") { startPreview(capture) }
    scheduleLiveLimit(capture)
  }

  private func scheduleLiveLimit(_ capture: Capture, after seconds: TimeInterval = Double(Capture.maximumSeconds)) {
    deadline?.cancel()
    let token = generation
    deadline = Task { [weak self, weak capture] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard let self, let capture, !Task.isCancelled, self.generation == token,
            self.current === capture, self.phase == .listening else { return }
      if self.editingTurn {
        // Never infer permission to execute an edited draft from a timeout.
        self.draft.commitVisibleWords()
        self.segment += 1
        capture.continueAfterEdit()
        if !UserDefaults.standard.bool(forKey: "compact") { self.startPreview(capture) }
        self.startedAt = Date()
        self.scheduleLiveLimit(capture)
        self.onLiveNotice?("Review the visible words before sending this long request.")
        return
      }
      // Idle trimming already discarded most of the segment. Never split a
      // recent onset, a quiet leading syllable or a short control at rollover.
      let left = capture.remainingLiveSeconds
      if left == Double(Capture.maximumSeconds) || self.endpoint?.hasVoice == true ||
          self.endpoint?.recentSound == true || self.shortProbe?.isCancelled == false || self.shortDecision != nil {
        if left > 0 {
          self.scheduleLiveLimit(capture, after: left)
        } else {
          self.trace("Live turn limit", suspected: true)
          self.onPauseLive?()
          self.onLiveNotice?("That request was too long. Please repeat it in shorter parts.")
        }
        return
      }
      do {
        _ = try capture.nextTurn(throughMeter: true)
        self.resetLiveSegment(capture)
      } catch { self.fail(error) }
    }
  }

  private func finishLiveSegment(_ capture: Capture) {
    // A manual submission is new intent. An automatic turn owns its first voiced window.
    let actionEpoch = endpoint?.completed == true ? voiceEpoch : liveActionEpoch
    let owner = voiceOwner
    let part = segment
    let decision = endpoint
    endEditing()
    let audio: [Float]
    do { audio = try capture.nextTurn(throughMeter: decision?.completed == true) }
    catch { fail(error); return }
    let committed = draft
    let replies = decision?.completed == true ? liveReplySnapshot.map { voiceReplies + $0() } : nil
    let id = diagnosticID ?? Diagnostics.shared.begin("Live")
    let token = generation
    let log = Diagnostics.shared
    log.event("Finalizing speech", id: id)
    diagnosticID = log.begin("Live")
    if let diagnosticID { log.autoResumed(diagnosticID) }
    resetLiveSegment(capture)
    let nextPart = segment
    changed()
    guard liveDecodes.count < 6 else {
      log.event("Speech backlog", id: id, suspected: true)
      log.finish(id, "Not sent")
      // A dropped utterance could be a stop or the start of a refusal.
      onPauseLive?()
      onLiveNotice?("Live paused because speech recognition fell behind. Resume and repeat your request.")
      return
    }
    let previous = lastDecode ?? shortProbe
    let task = Task { [weak self, voiceWorker, model, warmup] in
      await previous?.value
      guard let self, token == self.generation, !Task.isCancelled else { return }
      defer {
        self.liveDecodes[id] = nil
        if self.liveDecodes.isEmpty { self.lastDecode = nil }
      }
      let decode = Task.detached(priority: .userInitiated) {
        let samples = DictationAudio.utterance(audio, live: true)
        if samples.isEmpty {
          guard committed.edited else { throw NoSpeech() }
          return ("", false)
        }
        var words = ""
        do {
          try await warmup?.value
          try Task.checkCancellation()
          if let voiceWorker { words = try await voiceWorker.decode(samples) }
          else { words = try await model.decode(samples) }
        } catch { try Task.checkCancellation() }
        try Task.checkCancellation()
        if words.isEmpty {
          await log.event("Replaying audio for recognition", id: id)
          words = try await LivePreview(mode: .replay).transcribe(samples)
        }
        guard !words.isEmpty else { throw NoSpeech() }
        if decision?.completed == true, !committed.edited, voiceWorker == nil,
           let range = DictationAudio.detachedLead(samples) {
          let normalized = committed.finalized(words)
          switch LiveRouter.route(normalized, finalSpeech: replies?.isEmpty == true) {
          case .control, .clarify: break
          case .actions, .lookup, .planner:
            if !LiveEndpoint.isHesitation(normalized) {
              try Task.checkCancellation()
              let fragment = try? await model.decode(Array(samples[range]))
              try Task.checkCancellation()
              if let fragment, LiveEndpoint.NegativePrefix.contradicts(normalized, replay: fragment) {
                return (words, true)
              }
            }
          }
        }
        return (words, false)
      }
      let timeout = Task {
        do { try await Task.sleep(for: .seconds(60)) } catch { return }
        decode.cancel()
      }
      defer { timeout.cancel() }
      @MainActor func missed(empty: Bool = false) {
        if decision?.completed == true, decision?.hasVoice == true, !committed.edited, self.liveFailureOwner != nil {
          // The missing turn could be a stop. Never interrupt a newer owner or a possible echo.
          guard let owner, let action = LiveEndpoint.missedAction(owner, current: self.liveFailureOwner?(),
              token: token, generation: self.generation, epoch: actionEpoch, currentEpoch: self.liveActionEpoch),
              !Task.isCancelled, self.liveMode, self.phase == .listening else { return }
          if action == .cancelWork { self.onCancelLiveAction?() }
          else { self.revokePendingLiveActions() }
        } else if empty { return }
        self.onLiveNotice?("I missed that. Please repeat your request.")
      }
      do {
        let (words, veto) = try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
        guard token == self.generation, !Task.isCancelled else { return }
        guard !decode.isCancelled else { throw NoSpeech() }
        let text = committed.finalized(words)
        log.event("Recognition complete", "\(text.count) characters", id: id)
        guard !text.isEmpty else { log.finish(id, "Empty request"); missed(empty: true); return }
        guard self.liveMode, self.phase == .listening, let handoff = self.onLiveTurn else {
          log.finish(id, "Live handoff cancelled")
          return
        }
        let allowed = !IsSecureEventInputEnabled() && self.listeningAllowed?() == true
        let secure = IsSecureEventInputEnabled()
        // A permission check can outlive this listener. Never affect its replacement.
        guard token == self.generation, !Task.isCancelled else { return }
        guard allowed && !secure else {
          // A skipped turn could itself be Stop. Discard the entire queue.
          log.finish(id, secure ? "Live paused for secure input" : "Live listening unavailable")
          self.onPauseLive?()
          return
        }
        if decision?.completed == true, !committed.edited, LiveEndpoint.isHesitation(text) {
          log.finish(id, "No spoken request")
          return
        }
        if let note = self.negativePrefix.notice(text, token: token, part: part, next: nextPart,
          automatic: decision?.completed == true && !committed.edited, onset: decision?.onset,
          trailingQuiet: decision?.quiet ?? 0) {
          log.finish(id, "Incomplete negative instruction")
          self.onLiveNotice?(note)
          return
        }
        guard decision?.permitsFinal(text) != false else {
          log.finish(id, "Early speech cue not confirmed")
          missed()
          return
        }
        let automatic = decision?.completed == true && !committed.edited
        switch self.liveTargets.review(LiveRouter.route(text, finalSpeech: replies?.isEmpty == true),
          token: token, part: part, next: nextPart, epoch: actionEpoch, current: self.liveActionEpoch,
          automatic: automatic, onset: decision?.onset) {
        case .stale:
          log.finish(id, "Previous turn stopped")
          return
        case .repeatTarget:
          self.revokePendingLiveActions()
          log.finish(id, "Previous target unavailable")
          self.onLiveNotice?("The previous request was cancelled. Please repeat the full instruction, including the target.")
          return
        case .admit: break
        }
        if veto {
          log.finish(id, "Possible negative prefix")
          self.onLiveNotice?("I heard a possible refusal. Please repeat the whole instruction.")
          return
        }
        if log.includeText, text.count <= 180, LiveObjectiveRequest.parse(text) == nil,
           !LiveFiles.safe(text).hasPrefix("Details withheld") { log.event("Spoken request", text, id: id) }
        // A destination can fail before the next word, leaving no stale epoch to catch.
        self.liveTargets.submitted(id, token: token, automatic: automatic,
          destinationLead: LiveRouter.destinationLead(text))
        self.liveTurnID = id
        self.liveDecodes[id] = nil
        self.liveTurnReplies = replies
        handoff(text)
        self.liveTurnReplies = nil
        self.liveTurnID = nil
      } catch {
        guard token == self.generation, !Task.isCancelled else { return }
        log.event("Live recognition failed", String(describing: type(of: error)), id: id, suspected: true)
        log.finish(id, "Not sent")
        missed()
      }
    }
    liveDecodes[id] = task
    lastDecode = task
  }

  private func startPreview(_ capture: Capture) {
    let token = generation
    segment += 1
    let part = segment
    let preparedPreview = previewWarmup
    previewWarmup = nil
    reader?.cancel()
    reader = Task.detached(priority: .userInitiated) {
      [weak self, stream = capture.pipe.stream] in
      let live: LivePreview
      if let ready = try? await preparedPreview?.value {
        live = ready
      } else {
        live = try await LivePreview()
      }
      try Task.checkCancellation()
      return try await live.transcribe(stream) { [weak self] text, final in
        Task { @MainActor in
          guard let self, token == self.generation, part == self.segment,
            self.phase == .listening
          else { return }
          if self.liveMode && !self.editingTurn {
            self.endpoint?.cue(text, final: final)
            if self.hearingVoice { self.onLivePreview?(text) }
          }
          self.receivePreview(text)
        }
      }
    }
  }

  func receivePreview(_ text: String) {
    guard phase == .listening, text != draft.speech else { return }
    draft.recognize(text)
    preview = draft.text
  }

  func editPreview(_ text: String, replacing range: NSRange? = nil) {
    guard phase == .listening, text != preview else { return }
    editingBegan()
    if !draft.edited { trace("Edited transcript", suspected: !draft.speech.isEmpty) }
    if draft.edit(text, replacing: range), let current {
      current.continueAfterEdit()
      startPreview(current)
    }
    preview = text
  }

  // InputMethodKit needs a synchronous answer for this particular key.
  // If final recognition is slow, consume the key and finish the same task
  // normally. Never send an interim preview or replay Return later.
  func finishWithReturn(_ insert: @escaping (String) -> Insertion.Outcome) -> Bool {
    guard !liveMode, returnArmed else { return false }
    return finish(submitting: insert)
  }

  // Called only for the exclusive Return hotkey. A shortcut, checkmark,
  // timeout or retry uses finish() without a submission target.
  func completeFromReturn() {
    guard !liveMode else { return }
    if let field = ReturnKey.shared.directTarget(for: self) {
      finish(direct: field)
    } else { complete() }
  }

  @discardableResult
  private func finish(
    submitting submit: ((String) -> Insertion.Outcome)? = nil,
    direct: DirectInsertion.Target? = nil
  ) -> Bool {
    guard let capture = current, phase == .listening else { return false }
    if liveMode { finishLiveSegment(capture); return false }
    endEditing()
    let reader = self.reader
    let token = generation
    trace("Finalizing speech", direct != nil ? "Direct Return requested" : submit != nil ? "Return requested" : "")
    if !liveMode { Insertion.shared.captureTarget() }
    phase = .finishing
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    deadline?.cancel()
    capture.stop()
    if !liveMode && submit == nil && direct == nil {
      Insertion.shared.chooseRoute()
      Insertion.shared.prepareForDelivery()
    }
    if UserDefaults.standard.bool(forKey: "sounds") { NSSound(named: "Pop")?.play() }
    deadline = Task {
      try? await Task.sleep(for: .seconds(60))
      if !Task.isCancelled && generation == token {
        trace("Speech timeout", suspected: true)
        fail(VoiceError.audio)
      }
    }
    let audio: [Float]
    do {
      audio = try capture.audio()
      guard !audio.isEmpty || draft.edited else { throw NoSpeech() }
    } catch {
      fail(error)
      return false
    }
    let ready = submit == nil ? nil : ReturnResult()
    let decode = Task.detached(priority: .userInitiated) { [model, warmup, voiceWorker] in
      do {
        var words = ""
        if !audio.isEmpty {
          try await warmup?.value
          try Task.checkCancellation()
          if let voiceWorker { words = try await voiceWorker.decode(audio) }
          else { words = try await model.decode(audio) }
        }
        ready?.publish(words)
        return words
      } catch {
        ready?.publish(nil)
        throw error
      }
    }
    if let submit, let words = ready?.take(), !words.isEmpty || audio.isEmpty,
      token == generation, phase == .finishing
    {
      reader?.cancel()
      let text = draft.finalized(words)
      recognized(text)
      if text.isEmpty {
        resumeOrDismiss()
        return false
      }
      stageFinal(text)
      let outcome = submit(text)
      guard token == generation, phase == .finishing else { return false }
      deadline?.cancel()
      current = nil
      self.reader = nil
      saveFinal()
      if outcome == .inserted { trace("Return accepted for submission") }
      completeInsertion(outcome, text: text)
      return outcome == .inserted
    }
    if submit != nil { trace("Return fell back to insert only", suspected: true) }
    operation = Task {
      do {
        var text = ""
        do {
          text = try await withTaskCancellationHandler {
            try await decode.value
          } onCancel: {
            decode.cancel()
          }
        } catch {
          guard token == generation else { return }
          trace("Recognition engine failed", String(describing: type(of: error)), suspected: true)
          warmup = nil
        }
        guard token == generation else { return }
        if text.isEmpty && !audio.isEmpty {
          trace("Using speech fallback", suspected: true)
          if let reader {
            // A late preview or dropped buffer must never become a partial result.
            text = (try? await reader.value) ?? ""
          }
          try Task.checkCancellation()
          if text.isEmpty {
            do {
              trace("Replaying audio for recognition")
              text = try await LivePreview(mode: .replay).transcribe(audio)
            } catch {
              if liveMode || !draft.edited { throw error }
            }
          }
        } else {
          reader?.cancel()
        }
        guard token == generation else { return }
        guard !text.isEmpty || (draft.edited && (!liveMode || audio.isEmpty)) else { throw NoSpeech() }
        text = draft.finalized(text)
        recognized(text)
        if text.isEmpty {
          resumeOrDismiss()
          return
        }
        deadline?.cancel()
        current = nil
        self.reader = nil
        stageFinal(text)
        if !UserDefaults.standard.bool(forKey: "compact") { preview = text }
        try await insert(text, token: token, direct: direct)
      } catch { if token == generation { fail(error) } }
    }
    return false
  }

  func copyTranscript(to board: NSPasteboard = .general) {
    guard phase == .retry, !preview.isEmpty else { return }
    board.prepareForNewContents(with: .currentHostOnly)
    guard board.setString(preview, forType: .string) else {
      trace("Copy failed", suspected: true)
      notice = "Couldn’t copy. Drag the text instead."
      return
    }
    endTrace("Copied manually")
    cancel()
  }

  func retryInsertion() {
    guard !liveMode, phase == .retry, !preview.isEmpty else { return }
    let token = generation
    let text = preview
    trace(retryTitle == "Retry" ? "Retry insertion" : "Insert staged text")
    Insertion.shared.captureTarget()
    Insertion.shared.chooseRoute()
    phase = .finishing
    notice = ""
    operation = Task {
      do {
        try await insert(text, token: token, manualRetry: retryTitle == "Retry")
      } catch { if token == generation { fail(error) } }
    }
  }

  private func insert(
    _ text: String, token: Int, manualRetry: Bool = false,
    direct: DirectInsertion.Target? = nil
  ) async throws {
    refreshInput()
    let app = NSWorkspace.shared.frontmostApplication
    let prefersDirect = direct != nil || Insertion.shared.preferDirect
    let route = nativeInputReady && !prefersDirect ? "Native" : inputReady ? "Direct" : "Permission required"
    trace("Typing route", "\(route) · \(app?.bundleIdentifier ?? "Unknown")")
    let outcome = try await Insertion.shared.deliver(text, manualRetry: manualRetry, submit: direct)
    guard token == generation else { return }
    saveFinal()
    completeInsertion(outcome, text: text)
  }

  func completeInsertion(_ outcome: Insertion.Outcome, text: String) {
    switch outcome {
    case .inserted:
      if let id = diagnosticID {
        trace("Text inserted", NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
        endTrace("Inserted")
        watchForUndo(id)
      }
      // The text in the editor is the confirmation. Dismiss in this turn.
      resumeOrDismiss()
      onInserted?()
    case .unavailable, .uncertain, .secure, .focusChanged, .noCaret, .composing, .noConnection:
      trace("Insertion needs attention", outcome.message, suspected: true)
      retryTitle = "Retry"
      gesture.reset()
      queued = false
      refreshInput()
      preview = text
      notice = outcome.message
      phase = .retry
      releaseWhenIdle()
    }
  }

  private func resumeOrDismiss() {
    endTrace("Empty result")
    let resume = gesture.resume(at: ProcessInfo.processInfo.systemUptime)
    cancel(preservingPress: resume)
    if resume { begin() }
  }
}

struct NoSpeech: LocalizedError {
  var errorDescription: String? { "No speech detected. Try speaking closer to your microphone." }
}

// Wait only during an opt-in physical Return callback. No nested run loop,
// retry or delayed key event. The normal finish path never waits on a lock.
private final class ReturnResult: Sendable {
  private let text = Mutex<String?>(nil)
  private let available = DispatchSemaphore(value: 0)

  func publish(_ result: String?) {
    text.withLock { $0 = result }
    available.signal()
  }

  func take() -> String? {
    guard available.wait(timeout: .now() + .milliseconds(180)) == .success else { return nil }
    return text.withLock { $0 }
  }
}
