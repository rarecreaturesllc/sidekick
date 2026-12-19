import AppKit
import AVFoundation
import Combine

extension App {
  private func startListening() {
    guard session.liveMode, !continuous, !session.busy, !live.checkingFromSettings else { return }
    guard session.prepared else {
      live.status = "Finish voice setup to start Live."
      if panel != nil { companion.reply(live.status) }
      return
    }
    guard live.canListen else {
      companion.reply(live.listeningIssue ?? "Check Live permissions in Settings.")
      return
    }
    guard live.ensureEmergencyStop() else {
      companion.reply(live.status)
      return
    }
    if !live.active { live.status = "Ready" }
    continuous = true
    companion.hideReply()
    session.toggle()
    resumeListening?.cancel()
    resumeListening = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        guard let self, self.session.liveMode, self.continuous else { return }
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if !self.live.canListen || mic == .denied || mic == .restricted {
          let reason = self.live.listeningIssue ?? "Check microphone permission."
          self.stopActivity()
          self.companion.reply(reason)
          return
        }
      }
    }
  }

  private func stopListening() {
    continuous = false
    resumeListening?.cancel()
    resumeListening = nil
    if session.liveMode && [.preparing, .listening, .finishing].contains(session.phase) {
      session.cancel()
    }
  }

  func connectCompanion() {
    companion.onSettings = { [weak self] in self?.settings() }
    session.requestDictation = { [weak self] in self?.selectMode(false) ?? false }
    session.onInserted = { [weak self] in self?.showSuccess() }
    session.listeningAllowed = { [weak self] in
      guard let self else { return false }
      return self.continuous && self.live.canListen && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
    session.onLiveNotice = { [weak self] message in self?.companion.reply(message) }
    live.onFailedTurn = { [weak self] id in
      guard let self, self.live.mode == .drive, !self.live.demo else { return }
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
      self.live.send(text, diagnosticID: self.session.liveTurnID, capturedReplies: self.session.liveTurnReplies)
    }
    live.prepareOperator()
    live.onPrepareDesktop = { [weak self] in self?.hideDashboard() }
    live.onResumeListening = { [weak self] in self?.startListening() }
    live.readyAtApproval = { [weak self] in
      guard let self else { return false }
      return self.session.liveMode && self.session.prepared && !self.session.busy &&
        !self.session.queued && self.session.phase != .retry && !self.continuous
    }
    live.onListeningReady = { [weak self] in self?.startListening() }
    live.onEndSession = { [weak self] in self?.stopListening() }
    live.idleForTypedCheck = { [weak self] in
      guard let self else { return false }
      return !self.continuous && !self.session.busy && !self.session.queued && self.session.phase != .retry
    }
    live.onRequestLive = { [weak self] in
      guard let self else { return false }
      // Switching modes already attempts to start the listener once.
      let alreadyLive = self.session.liveMode
      guard self.selectMode(true) else { return false }
      if alreadyLive && !self.continuous { self.startListening() }
      return true
    }
    live.onClick = { [weak self] in self?.companion.ping($0) }
    live.onFinished = { [weak self] success in
      guard let self, self.session.liveMode else { return }
      if !success { self.session.revokePendingLiveActions() }
      else if !self.live.currentRequestSpoken { self.session.completedManualTurn() }
      if self.live.actionHint.isEmpty {
        if !success && self.live.active { self.companion.reply(self.live.status) }
        if success && !self.live.answer.isEmpty { self.companion.reply(self.live.answer) }
      }
      if success { self.showSuccess() }
    }
    liveObservation = live.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
      guard let self, self.session.liveMode || self.panel?.standaloneLive == true ||
          self.companion.inlineLiveControls else { return }
      if self.session.liveMode && !self.live.active && self.live.actionHint.isEmpty && !self.live.suppressReplies {
        if self.live.status != "Ready" && self.live.status != "Stopped" &&
          self.lastNotice != self.live.status {
          self.lastNotice = self.live.status
          self.companion.reply(self.live.status)
        }
      } else { self.lastNotice = "" }
      self.refreshCompanion()
      if self.session.phase == .ready { self.refreshRecorder() }
    }
    companion.onToggleMode = { [weak self] in
      guard let self else { return }
      if !self.selectMode(!self.session.liveMode) { NSSound.beep() }
    }
    companion.onRecord = { [weak self] in
      guard let self, !self.session.busy, self.session.phase != .retry else { return }
      if self.session.liveMode {
        if !self.session.prepared { self.session.showSetup(); return }
        if !self.live.canListen { self.live.requestConsent() }
        self.startListening()
      } else { self.session.toggle() }
    }
    companion.onPause = { [weak self] in
      guard let self, self.session.liveMode else { return }
      self.companion.hideReply()
      self.completed = false
      self.stopListening()
      self.live.pause()
    }
    session.onCancelLiveAction = { [weak self] in
      guard let self, self.session.liveMode, self.continuous else { return }
      self.live.handleControl(.cancel)
    }
    session.onPauseLive = companion.onPause
    session.onEndLive = { [weak self] in self?.stopActivity() }
    companion.onStop = { [weak self] in self?.stopActivity() }
    companion.onMove = { [weak self] in
      if let self, self.panel?.isVisible == true {
        self.placeRecorder()
      }
    }
  }

  @discardableResult func selectMode(_ useLive: Bool) -> Bool {
    if live.checkingFromSettings { live.stop() }
    if useLive && session.liveMode { return true }
    let leavingLive = continuous && session.liveMode && !useLive
    guard (!session.busy || leavingLive), session.phase != .retry else { return false }
    guard useLive != session.liveMode else { return true }
    feedback?.cancel()
    completed = false
    companion.hideReply()
    if !useLive {
      stopListening()
      live.stop()
    }
    session.liveMode = useLive
    refreshCompanion()
    if useLive {
      if session.prepared && !live.canListen { live.requestConsent() }
      startListening()
    }
    return true
  }

  func stopActivity() {
    continuous = false
    resumeListening?.cancel()
    completed = false
    companion.hideReply()
    if session.phase != .retry && session.phase != .loading { session.cancel() }
    if session.liveMode || live.checkingFromSettings { live.stop() }
    refreshCompanion()
  }

  func showSuccess() {
    completed = true
    feedback?.cancel()
    feedback = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1.1))
      guard !Task.isCancelled else { return }
      self?.completed = false
      self?.refreshCompanion()
    }
  }

  func refreshCompanion() {
    // Session phase changes are synchronous, including global dictation
    // shortcuts. Revoke the settings check before the recorder takes over.
    if live.checkingFromSettings && (session.busy || session.phase == .retry) { live.stop() }
    if session.screenShared != live.sharing { session.screenShared = live.sharing }
    let standalone = panel?.standaloneLive == true
    let presentingLive = session.liveMode || standalone
    if presentingLive && live.streamingAnswer { companion.reply(live.answer) }
    else if presentingLive && (live.working || !live.actionHint.isEmpty) { companion.hideReply() }
    let state: String
    switch session.phase {
    case .preparing, .listening:
      if !session.liveMode { companion.hideReply() }
      if session.liveMode && live.working {
        state = live.status == "Thinking" ? "Thinking" : "Working"
      } else if completed && session.liveMode { state = "Done" }
      else { state = "Listening" }
    case .finishing: state = "Thinking"
    case .error, .retry:
      continuous = false
      state = "Error"
    default:
      if presentingLive && live.working {
        state = live.status == "Thinking" ? "Thinking" : "Working"
      } else if completed { state = "Done" }
      else if session.liveMode && live.status == "Paused" { state = "Paused" }
      else { state = "Idle" }
    }
    let detail = presentingLive ? (live.sharing ? "Screen on · " : "") +
      (live.actionHint.isEmpty ? live.status : live.actionHint) : "Dictation"
    menuAnimator?.set(state, recording: session.phase == .listening)
    companion.inlineLiveControls = session.inlineLiveControls || standalone
    companion.update(live: presentingLive, state: state, detail: detail)
  }

  func placeRecorder() {
    let anchor = companion.frame
    let defaults = UserDefaults.standard
    let top = defaults.bool(forKey: "top")
    let saved = defaults.array(forKey: "recorderPosition") as? [Double]
    panel.configure(edge: anchor.width)
    let attached = panel.compactLive || (top && !(saved?.count == 3 && saved?.last == 1))
    let point = attached ? CGPoint(x: anchor.midX, y: anchor.midY) : NSEvent.mouseLocation
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
    let area = RecorderPosition(visible: screen.visibleFrame, size: panel.frame.size)
    var origin = area.origin()
    if attached {
      let gap: CGFloat = panel.compactLive ? 6 : [.preparing, .listening].contains(session.phase) ? max(15, anchor.height * 0.2) : 54
      let below = anchor.minY - gap - panel.frame.height
      origin = area.clamp(CGPoint(x: anchor.midX - panel.frame.width / 2,
        y: below >= screen.visibleFrame.minY ? below : anchor.maxY + 18))
    }
    panel.setFrameOrigin(origin)
    companion.alignReply()
  }
}
