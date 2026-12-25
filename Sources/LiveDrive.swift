import AppKit
import FreefallClient
import FreefallCore

extension LiveController {
  func prepareOperator() {
    // Populate the immutable phrase tables before the first spoken request.
    Task.detached(priority: .utility) { _ = LiveRouter.route("open safari") }
    Diagnostics.liveMetrics = { [weak self] in self?.performance.summary ?? "" }
    LiveInteraction.prepareAccessibility()
    native.onPing = { [weak self] point in
      guard let self, self.consent, !self.demo, self.mode == .drive, self.working,
            let screen = NSScreen.screens.first else { return }
      self.onClick?(CGPoint(x: point.x, y: screen.frame.maxY - point.y))
    }
    interaction.onPing = native.onPing
    interaction.onAction = { [weak self] action in
      guard let self, self.working, self.consent, self.mode == .drive else { return }
      self.showAction(action.rawValue)
    }
    (reportURL, recoveryAvailable) = LiveObjectiveEngine.recoveryInfo()
    guardrail.canStop = { [weak self] in
      guard let self else { return false }
      return self.active || self.listening
    }
    guardrail.onEmergency = { [weak self] in
      guard let self, self.active || self.listening else { return }
      self.stop()
    }
    guardrail.takesInput = { [weak self] in
      guard let self else { return false }
      return self.driveInProgress && self.approval == nil && NSApp.modalWindow == nil
    }
    wireUserActivity()
    // A bare "pause" is Live's own while anything of Live is running, and
    // "resume" is while Live is not listening or has work to resume.
    LiveRouter.playerTakes = { [weak self] op in
      guard let self, self.consent, self.mode == .drive, !self.demo, !self.working, self.objective == nil,
            self.approval == nil, !self.guardrail.interruptionPending, !self.guardrail.emergencyPending,
            op != .play || (self.listening && !self.recoveryAvailable) else { return false }
      return LiveNative.playerTakes(op)
    }
    // Local questions go to the brain that already holds the model; the
    // worker answers only after that brain has stopped.
    reason.brain = { [weak self] question in
      guard let self else { throw LiveReason.Failure.unavailable }
      return try await self.askBrain(question)
    }
    reason.releaseBrain = { [weak self] in self?.stopBrain() }
    guardrail.onInterruption = { [weak self] why in
      guard let self else { return }
      if self.active || self.consent {
        self.trace("Control suspended", why)
        self.pause()
      }
      self.reason.stop()
    }
    guardrail.onMemoryPressure = { [weak self] in
      guard let self else { return }
      self.reason.stop()
      if !self.working { self.stopBrain() }
    }
    guardrail.watch()
  }

  func handleControl(_ command: LiveControl) {
    if guardrail.emergencyPending { stop(); return }
    let start = LivePerformance.now()
    defer { performance.measure("control", LivePerformance.ms(start)) }
    switch command {
    case .stop, .stopListening:
      stop()
    case .pause, .wait(nil):
      pause()
    case .cancel:
      end("Cancelled")
    case .resume:
      if working && status == "Waiting" { end("Cancelled") }
      if !working && recoveryAvailable && consent { send("Resume objective"); return }
      guard consent, canListen else { status = "Start Live to resume."; return }
      onResumeListening?()
      if !working { status = "Ready" }
    case .wait(.some(let seconds)):
      guard consent, mode == .drive else { return }
      if objective != nil {
        objective?.deferWork(seconds: seconds)
        return
      }
      if active { end("Cancelled") }
      guard ensureEmergencyStop() else { pause(); return }
      beginWait(seconds)
    }
  }

  func beginWait(_ seconds: Int) {
    let id = UUID()
    operationID = id
    working = true
    status = "Waiting"
    showAction("Waiting")
    let startedListening = listening
    execution = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard let self else { return }
      // A spoken Stop can finish before the timer and reach us after it.
      // Only delay queued actions. A discarded burst must not cancel a wait.
      let deadline = ContinuousClock.now + .seconds(3)
      while true {
        guard self.operationID == id, !self.guardrail.interruptionPending, !Task.isCancelled else { return }
        let pending = self.waitSpeech(id, startedListening: startedListening)
        guard self.operationID == id, !self.guardrail.interruptionPending, !Task.isCancelled else { return }
        guard let pending, ContinuousClock.now < deadline else {
          self.end("Wait interrupted. Please repeat the request.")
          return
        }
        if !pending { break }
        do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
      }
      self.execution = nil
      self.status = "Ready"
      self.showAction("")
      self.working = false
      if !self.listening { self.guardrail.stop() }
      self.nextRequest()
    }
  }

  /// A native action stops before its next event while the user is active.
  func wireUserActivity() {
    native.userActive = { [weak self] in self?.guardrail.userActive ?? false }
  }

  /// Never post while the user is using the mouse or keyboard: wait until
  /// they pause for `LiveGuard.pauseIdle`, until `deadline` (by default
  /// `LiveGuard.pauseLimit` from now). After `LiveGuard.pauseNotice`
  /// "Waiting for you to pause" shows, until the step goes ahead. False when
  /// the wait ran out (it still shows), the operation changed or was cancelled.
  func waitForUserPause(_ id: UUID, until deadline: ContinuousClock.Instant? = nil) async -> Bool {
    let deadline = deadline ?? ContinuousClock.now + .seconds(LiveGuard.pauseLimit)
    let notice = ContinuousClock.now + .seconds(LiveGuard.pauseNotice)
    var shown: (status: String, action: String)?
    while operationID == id, !Task.isCancelled {
      let idle = guardrail.userIdle
      if idle >= LiveGuard.pauseIdle {
        if let shown {
          if status == LiveGuard.waitingForPause { status = shown.status }
          if actionHint == LiveGuard.waitingForPause { showAction(shown.action) }
        }
        return true
      }
      let now = ContinuousClock.now
      if shown == nil, now >= notice || now >= deadline {
        shown = (status, actionHint)
        status = LiveGuard.waitingForPause
        showAction(LiveGuard.waitingForPause)
      }
      guard now < deadline else { return false }
      do { try await Task.sleep(for: .seconds(max(0.02, LiveGuard.pauseIdle - idle))) } catch { return false }
    }
    return false
  }

  /// A request with a sensitive action that acts on the app in front was
  /// said with another app in front (`heardIn`; nil: unknown, or Sidekick).
  /// Actions after one that brings an app forward act on that app instead.
  nonisolated static func heardElsewhere(_ actions: [LiveAction], heardIn: pid_t?, front: pid_t?) -> Bool {
    guard let heardIn else { return false }
    for action in actions {
      guard action.needsForeground else { return false }
      if action.descriptor.risk == .sensitive { return heardIn != front }
    }
    return false
  }

  /// A native result that posted nothing because the user was active: the
  /// action may run in the next pause.
  static func stoppedForUser(_ result: LiveNativeResult) -> Bool {
    result.status == .denied && result.message == LiveGuard.stoppedForUser
  }

  func cancelExecution(_ why: String) {
    guardrail.cancelPendingInterruption()
    operationID = UUID()
    typedCheckID = nil
    localDraft = nil
    visualDecision = nil
    execution?.cancel()
    execution = nil
    driveInProgress = false
    if let objective {
      objective.interrupt(why)
      (reportURL, recoveryAvailable) = objective.recoveryInfo
      self.objective = nil
    }
    objectiveProgress = ""
    reason.stop()
    showAction("")
    guardrail.stop()
    LiveInteraction.restoreAccessibility()
  }

  func validDrive(_ id: UUID) -> Bool {
    if let typedCheckID {
      guard typedCheckID == id, builtIn, !usesAudio, !listening, !sharing, !connected,
        idleForTypedCheck?() == true else { return false }
    }
    return operationID == id && consent && mode == .drive && !demo && !Task.isCancelled
      && guardrail.desktopAvailable && AXIsProcessTrusted() && CGPreflightListenEventAccess()
      && CGPreflightScreenCaptureAccess()
  }

  func beginObjective(_ request: LiveObjectiveRequest, id: UUID, routeMS: Double) {
    performance.routed(.objective, ms: routeMS)
    guard mode == .drive, builtIn, !usesAudio else {
      completeTurn(id, outcome: "Objective unavailable", message: "Choose On this Mac and Drive, with app audio off, for an objective.")
      return
    }
    // The brain answers the objective's local steps with the model it holds.
    if connected { closePlanner() }
    status = "Preparing plan"
    execution = Task { [weak self] in await self?.runObjective(request, id: id) }
  }

  /// An explicit Run locally request never joins the planner or voice session.
  func beginLocalAction(_ action: LiveAction, id: UUID, routeMS: Double) {
    guard typedCheckID == id, validDrive(id), guardrail.start() else {
      completeTurn(id, outcome: "Controls unavailable", message: "Check macOS input access and secure fields.")
      return
    }
    let initial = NSWorkspace.shared.frontmostApplication
    let editor = initial == .current ? native.mostRecent : initial
    driveInProgress = true
    performance.routed(action.needsForeground ? .contextual : .native, ms: routeMS)
    status = "Working"
    execution = Task { [weak self] in
      guard let self else { return }
      guard validDrive(id) else {
        completeTurn(id, outcome: "Suspended", message: "Control permission changed.")
        return
      }
      switch action {
      #if SIDEKICK_QA
      case .click(let step):
        let result = await native.yappySample(step) { [weak self] bundle in
          guard let self else { return false }
          return self.validDrive(id) && self.typedCheckID == id && self.targetName.lowercased() == "yappy"
            && bundle == "com.rarecreaturesllc.inputmethod.yap"
        }
        completeTurn(id, outcome: result.status.rawValue, message: result.message, success: result.status == .verified)
      #endif
      case .openApp("Safari"), .openApp("TextEdit"):
        await drive([action], id: id, initial: initial)
      case .focusField("empty editor"):
        guard let editor, let bundle = editor.bundleIdentifier, !targetName.isEmpty,
              ["com.apple.TextEdit", "com.apple.Safari"].contains(bundle),
              let approved = await native.apps.application(targetName), approved.id == bundle,
              approved.url.path == editor.bundleURL?.resolvingSymlinksInPath().path,
              NSWorkspace.shared.frontmostApplication == initial, validDrive(id) else {
          completeTurn(id, outcome: "Scope mismatch", message: "Select the current editor app in Live settings first.")
          return
        }
        await drive([action], id: id, initial: initial, requiredApp: bundle)
      case _ where action.localEditor(editor?.bundleIdentifier, scope: targetName):
        if !targetName.isEmpty {
          guard let scoped = await native.apps.application(targetName), scoped.id == editor?.bundleIdentifier else {
            completeTurn(id, outcome: "Scope mismatch", message: "Choose the editor app in Live settings.")
            return
          }
        }
        guard let editor, let bundle = editor.bundleIdentifier,
              ["com.apple.Safari", "com.apple.TextEdit"].contains(bundle),
              let resolved = await native.apps.application(bundle == "com.apple.Safari" ? "Safari" : "TextEdit"),
              resolved.id == bundle,
              editor.bundleURL?.resolvingSymlinksInPath().path == resolved.url.path,
              validDrive(id), NSWorkspace.shared.frontmostApplication == initial,
              let binding = await native.bindEditor(editor), validDrive(id),
              NSWorkspace.shared.frontmostApplication == initial else {
          completeTurn(id, outcome: "No stable editor", message: "Focus a Safari page editor or TextEdit document with no text selected.")
          return
        }
        await drive([action], id: id, initial: initial, requiredApp: bundle, editor: binding)
      default:
        completeTurn(id, outcome: "Unsupported", message: "Choose a supported local command.")
      }
    }
  }

  /// Returns true if an inert response, a native execution or a bounded
  /// objective owns the request. A planner handoff happens only before input.
  func routeLive(_ value: String, route: LiveRoute, request selected: LiveObjectiveRequest?,
                 routeMS: Double, heardIn: pid_t? = nil, allowChatChoice: Bool = false) -> Bool {
    // Only Drive with the built-in model and no app audio can run a detected plan.
    let request = selected
      ?? (mode == .drive && builtIn && !usesAudio ? LivePlanBuilder.detect(value, route: route) : nil)
    let id = UUID()
    operationID = id
    if let request {
      beginObjective(request, id: id, routeMS: routeMS)
      return true
    }
    var route = route
    var choiceOwner: NSRunningApplication?
    // The current foreground app says nothing about a queued request's owner.
    if route == .planner, mode == .drive {
      let message = LiveRouter.messageControl(value)
      if let choice = message ?? (allowChatChoice ? LiveRouter.chatChoice(value) : nil) {
        if let app = NSWorkspace.shared.frontmostApplication, app != .current, app.isActive {
          if allowChatChoice, let bundle = app.bundleIdentifier, ["com.openai.chat", "com.openai.codex"].contains(bundle) {
            choiceOwner = app
            route = choice
          } else if message != nil {
            route = .clarify("Repeat the voice command with ChatGPT or Codex in front.")
          }
        } else {
          route = .clarify("Switch to the intended app and repeat the name.")
        }
      }
    }
    switch route {
    case .control: return true  // Immediate controls have already been handled.
    case .clarify(let note):
      if builtIn && LivePlanBuilder.localQuestion(value) {
        performance.routed(.localAnswer, ms: routeMS)
        // The brain answers with the model it holds (LiveReason.brain).
        if connected { closePlanner() }
        status = "Thinking"
        execution = Task { [weak self] in await self?.answerQuestion(value, id: id) }
      } else {
        performance.routed(.clarification, ms: routeMS)
        completeTurn(id, outcome: "Clarification", message: note, suspected: false)
      }
      return true
    case .actions(let actions) where mode == .drive:
      let contextual = actions.contains { $0.descriptor.isContextual }
      performance.routed(contextual ? .contextual : .native, ms: routeMS)
      if connected { closePlanner() }
      guard actions.allSatisfy(\.isValid), !actions.isEmpty else {
        completeTurn(id, outcome: "Unclear", message: "Please specify the target and action.")
        return true
      }
      // A queued "close this tab" belongs to the app that was in front when it was said.
      if heardIn == nil, actions.contains(where: { $0.needsForeground && $0.descriptor.risk == .sensitive }) {
        trace("Arrival app", "Unknown (Sidekick was in front) · sensitive action checked against the app in front now")
      }
      if Self.heardElsewhere(actions, heardIn: heardIn, front: NSWorkspace.shared.frontmostApplication?.processIdentifier) {
        completeTurn(id, outcome: "Target changed", message: "The app in front changed while that waited. Say it again.")
        return true
      }
      guard validDrive(id), guardrail.start() else {
        completeTurn(id, outcome: "Controls unavailable", message: "Check macOS input access and secure fields.")
        return true
      }
      trace("Native route", actions.map { $0.descriptor.id }.joined(separator: " · "))
      status = "Working"
      showAction(actions[0].feedback)
      let initial = choiceOwner ?? NSWorkspace.shared.frontmostApplication
      execution = Task { [weak self, choiceOwner] in
        await self?.drive(actions, id: id, initial: initial, choiceOwner: choiceOwner)
      }
      return true
    case .lookup(let name, let following, let explicit) where mode == .drive:
      let initial = NSWorkspace.shared.frontmostApplication
      let start = LivePerformance.now()
      execution = Task { [weak self] in
        guard let self else { return }
        let match = await native.apps.exactApplication(name)
        guard operationID == id else { return }
        let elapsed = routeMS + LivePerformance.ms(start)
        guard validDrive(id), NSWorkspace.shared.frontmostApplication == initial else {
          completeTurn(id, outcome: "App changed", message: "Focus changed while locating the app.")
          return
        }
        switch match {
        case .missing where !explicit:
          execution = nil
          performance.routed(.planner, ms: elapsed)
          performance.fallbacks += 1
          trace("Screen planner", "No installed match. No native action dispatched")
          beginPlanner(value)
        case .ambiguous, .missing:
          performance.routed(.clarification, ms: elapsed)
          completeTurn(id, outcome: "Ambiguous application", message: "Select the intended app first.", suspected: false)
        case .found(let app):
          let actions = [LiveAction.openApp(name)] + following
          guard actions.allSatisfy(\.isValid), guardrail.start() else {
            completeTurn(id, outcome: "Controls unavailable", message: "Verify the app name and Mac input access.")
            return
          }
          if connected { closePlanner() }
          performance.routed(following.isEmpty ? .native : .contextual, ms: elapsed)
          trace("Native route", actions.map { $0.descriptor.id }.joined(separator: " · "))
          status = "Working"
          await drive(actions, id: id, initial: initial, requiredApp: app.id)
        }
      }
      return true
    case .planner where mode == .drive && LiveRouter.directLead(value) != nil:
      // The direct part first, then the planner with the whole request.
      let lead = LiveRouter.directLead(value) ?? []
      performance.routed(.planner, ms: routeMS)
      if connected { closePlanner() }
      guard validDrive(id), guardrail.start() else {
        completeTurn(id, outcome: "Controls unavailable", message: "Check macOS input access and secure fields.")
        return true
      }
      trace("Native route", lead.map { $0.descriptor.id }.joined(separator: " · ") + " · then planner")
      status = "Working"
      let initial = NSWorkspace.shared.frontmostApplication
      execution = Task { [weak self] in await self?.drive(lead, id: id, initial: initial, handOff: value) }
      return true
    case .planner where builtIn && LivePlanBuilder.localQuestion(value):
      // A read-only request gets the same screenshot answer as a question,
      // without starting the planner and its pointer controls.
      performance.routed(.localAnswer, ms: routeMS)
      if connected { closePlanner() }
      status = "Thinking"
      execution = Task { [weak self] in await self?.answerQuestion(value, id: id) }
      return true
    default:
      performance.routed(.planner, ms: routeMS)
      performance.fallbacks += 1
      trace("Screen planner", "No native action dispatched")
      return false
    }
  }

  /// Closing an accessory window asynchronously returns focus to the previous
  /// application. Let that handoff finish before requesting another app, so a
  /// late deactivation cannot undo a just-approved switch. No input is sent.
  /// Focus moves only in a pause of the user's (they may be typing in
  /// Sidekick's own field): false when that wait ran out or `id` ended.
  @discardableResult
  func prepareDesktop(transitionLimitMS: Int = 350, id: UUID) async -> Bool {
    if NSApp.isActive || NSWorkspace.shared.frontmostApplication == .current {
      guard await afterUserPause(id, { true }) != nil else { return false }
    }
    let leavingDashboard = NSApp.isActive || NSWorkspace.shared.frontmostApplication == .current
    // Leave the local command result accessible behind the target.
    if localDraft != nil {
      if NSApp.isActive { NSApp.deactivate() }
    } else { onPrepareDesktop?() }
    guard leavingDashboard else { return true }
    _ = try? await LiveNative.until(transitionLimitMS) {
      guard let foreground = NSWorkspace.shared.frontmostApplication else { return false }
      return !NSApp.isActive && foreground != .current && foreground.isActive
    }
    return true
  }

  /// Wait for the user's pause (`waitForUserPause`), then run `activation`
  /// with no suspension between the last idle check and the call, so an app
  /// switch never lands between the user's keystrokes. Nil when the wait ran
  /// out ("Waiting for you to pause" shows) or `id` ended.
  func afterUserPause<T>(_ id: UUID, until deadline: ContinuousClock.Instant? = nil,
                         _ activation: () -> T) async -> T? {
    guard await waitForUserPause(id, until: deadline), operationID == id, !guardrail.userActive else { return nil }
    return activation()
  }

  static func canRestore(front: pid_t?, previous: pid_t, sidekick: pid_t) -> Bool {
    previous > 0 && previous != sidekick && (front == previous || front == sidekick)
  }

  /// Restore the application seen before switching to the Live text field.
  /// Never guess a target from a previous model response or a title substring.
  func restoreDesktop(initial: NSRunningApplication?) async -> NSRunningApplication? {
    let id = operationID
    if initial != .current {
      // An accessory window can still cover a target in the active app.
      guard await prepareDesktop(transitionLimitMS: 100, id: id) else { return nil }
      guard !Task.isCancelled, initial?.isActive == true, NSWorkspace.shared.frontmostApplication == initial else { return nil }
      return initial
    }
    guard let last = native.mostRecent, last != .current, !last.isTerminated,
          !LiveNative.protectedApps.contains(last.bundleIdentifier ?? "") else { return nil }
    let activations = native.activationCount
    func stillExpected() -> Bool {
      validDrive(id) && !last.isTerminated && native.activationCount == activations && native.mostRecent == last &&
        Self.canRestore(front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                        previous: last.processIdentifier, sidekick: getpid())
    }
    guard stillExpected() else { return nil }
    let deadline = ContinuousClock.now + .seconds(LiveGuard.pauseLimit)
    guard await prepareDesktop(transitionLimitMS: 100, id: id), stillExpected(),
          await afterUserPause(id, until: deadline, { last.isActive || LiveWindowActivation.request(last) }) == true
    else { return nil }
    let ok = try? await LiveNative.until(750) {
      guard stillExpected() else { throw CancellationError() }
      return last.isActive && NSWorkspace.shared.frontmostApplication == last
    }
    return ok == true ? last : nil
  }

  func drive(_ actions: [LiveAction], id: UUID, initial: NSRunningApplication?, requiredApp: String? = nil,
             editor: LiveNative.Binding? = nil, choiceOwner: NSRunningApplication? = nil, handOff: String? = nil) async {
    guard !actions.isEmpty, validDrive(id) else {
      completeTurn(id, outcome: "Suspended", message: "Control permission changed.")
      return
    }
    var scope = requiredApp ?? choiceOwner?.bundleIdentifier
    if !targetName.isEmpty {
      guard let target = await native.apps.application(targetName) else {
        completeTurn(id, outcome: "Scope unavailable", message: "Choose the exact installed app name.")
        return
      }
      if let scope, target.id != scope {
        completeTurn(id, outcome: "Scope mismatch", message: "Choose the requested app in Live settings.")
        return
      }
      scope = target.id
    }
    let pinned = scope
    let allowed: LiveNative.Permission = { [weak self] bundle in
      guard let self, self.validDrive(id) else { return false }
      if let choiceOwner {
        guard !choiceOwner.isTerminated, choiceOwner.isActive, NSWorkspace.shared.frontmostApplication == choiceOwner,
              bundle == choiceOwner.bundleIdentifier else { return false }
      }
      return pinned == nil || (bundle != nil && pinned == bundle)
    }
    var priorApp: NSRunningApplication?
    var verified = true
    var unproved: String?  // what to check for the first step without proof
    var sentNote: String?
    if !actions[0].needsForeground && actions.dropFirst().contains(where: \.needsForeground) {
      guard await prepareDesktop(transitionLimitMS: 100, id: id) else {
        if operationID == id && !Task.isCancelled {
          completeTurn(id, outcome: "User active", message: LiveGuard.unfinishedWhileActive)
        }
        return
      }
    }
    for (index, action) in actions.enumerated() {
      guard validDrive(id) else { completeTurn(id, outcome: "Suspended", message: "Control permission changed."); return }
      showAction(action.feedback)
      var target: NSRunningApplication?
      if let editor {
        let original = initial == .current ? native.mostRecent : initial
        guard NSWorkspace.shared.frontmostApplication == initial, original?.processIdentifier == editor.pid,
              actions.count == 1, action.localEditor(editor.bundleID, scope: targetName), typedCheckID == id else {
          completeTurn(id, outcome: "Target changed", message: "The editor changed. No text inserted.")
          return
        }
      }
      if action.needsForeground {
        if case .insertDraft = action {
          // Never reactivate a background app for a focused-only draft.
          target = actions.count == 1 && initial?.bundleIdentifier == "com.openai.chat" ? initial : nil
        } else if index == 0 { target = await restoreDesktop(initial: initial) }
        else { target = priorApp }
        guard let target, target.isActive, target != .current,
              NSWorkspace.shared.frontmostApplication == target, allowed(target.bundleIdentifier),
              !LiveNative.protectedApps.contains(target.bundleIdentifier ?? "") else {
          // Switching apps waits for the user's pause (restoreDesktop).
          if status == LiveGuard.waitingForPause && operationID == id {
            completeTurn(id, outcome: "User active", message: LiveGuard.unfinishedWhileActive)
          } else {
            completeTurn(id, outcome: "Target unavailable", message: "Keep the intended app and window in front.")
          }
          return
        }
      }
      // A search or visit that was only sent: nothing that changes the app in front may build on it.
      if sentNote != nil && action.needsForeground && action.descriptor.risk != .navigation {
        completeTurn(id, outcome: "Unverified dependency", message: "Check the previous step before changing anything.")
        return
      }
      // A verified navigation cannot prove an earlier dispatch reached its target.
      if !verified && action.descriptor.risk != .navigation {
        completeTurn(id, outcome: "Unverified dependency", message: "Check the previous step before changing anything.")
        return
      }
      // A paste request applies to one clipboard generation. Never load the contents.
      let approvedPaste = action == .edit(.paste) ? NSPasteboard.general.changeCount : nil
      if case .runRecipe(let label) = action {
        guard actions.count == 1, pinned == nil, validDrive(id) else {
          completeTurn(id, outcome: "Scope mismatch", message: "Request a single approved build or test.")
          return
        }
        await runRecipe(label, id: id)
        return
      }
      // No prompt: the owner asked for it. An action with no spoken undo first
      // shows what it is about to do for a moment; "stop" or Esc cancels it.
      // It acts on the window in front now, not one he moves to meanwhile.
      var window: LiveNative.Binding?
      if action.descriptor.risk == .sensitive, action.needsForeground, action.notice != nil || guardrail.userActive {
        window = await native.bindFront()
        guard operationID == id, !Task.isCancelled else { return }
        guard action.notice == nil || window?.pid == target?.processIdentifier else {
          completeTurn(id, outcome: "No stable target", message: "Focus the exact item or text field first.")
          return
        }
      }
      var noticeShown: Double?
      if let notice = action.notice, LiveGuard.noticeSeconds > 0 {
        showAction(notice)
        let shown = guardrail.clock.now()
        noticeShown = shown
        try? await Task.sleep(for: .seconds(LiveGuard.noticeSeconds))
        guard operationID == id, !Task.isCancelled else { return }
        if guardrail.escapedSince(shown) {
          completeTurn(id, outcome: "Cancelled", message: "Cancelled", suspected: false)
          return
        }
      }
      // The user may be typing or pointing elsewhere. Act only in a pause,
      // then check the target app and bind its focus again. The action
      // stops before its next event if they start again (LiveNative.Run);
      // one that posted nothing waits for the next pause.
      let deadline = ContinuousClock.now + .seconds(LiveGuard.pauseLimit)
      var result: LiveNativeResult
      var began: Double
      repeat {
        guard await waitForUserPause(id, until: deadline) else {
          if operationID == id && !Task.isCancelled {
            completeTurn(id, outcome: "User active", message: LiveGuard.unfinishedWhileActive)
          }
          return
        }
        if let target, !(target.isActive && NSWorkspace.shared.frontmostApplication == target) {
          completeTurn(id, outcome: "Target changed", message: "Keep the intended app and window in front.")
          return
        }
        var binding: LiveNative.Binding?
        let sensitive = action.descriptor.risk == .sensitive
        if action.needsForeground && (editor != nil || action.descriptor.risk == .localChange || sensitive) {
          if let editor, !sensitive { binding = editor } else { binding = await native.bindFront() }
          guard binding != nil && binding?.pid == target?.processIdentifier else {
            completeTurn(id, outcome: sensitive ? "No stable target" : "Target changed",
                         message: sensitive ? "Focus the exact item or text field first." : "Check the focused window or selection.")
            return
          }
          if sensitive, let binding {
            if let window, !window.sameWindow(as: binding) {
              completeTurn(id, outcome: "Window changed", message: "A different window is in front now, so nothing was done. Say it again.")
              return
            }
            window = binding
          }
        }
        guard validDrive(id) else { completeTurn(id, outcome: "Suspended", message: "Live paused."); return }
        // Read again right before dispatch: an Esc in the notice's last moment.
        if let noticeShown, guardrail.escapedSince(noticeShown) {
          completeTurn(id, outcome: "Cancelled", message: "Cancelled", suspected: false)
          return
        }
        if status == LiveGuard.waitingForPause { status = "Working" }
        driveInProgress = true
        began = LivePerformance.now()
        if index == 0 { performance.measure("toExecutor", LivePerformance.ms(turnStarted)) }
        switch action {
        case .project, .conversation, .newConversation:
          result = await navigate(action, target: target, allowed: allowed)
        default:
          native.requestWaiting = { [weak self] in self?.requestIsWaiting == true }
          native.moreSteps = index + 1 < actions.count || handOff != nil
          result = await native.execute(action, binding: binding, pasteGeneration: approvedPaste, allowed: allowed)
          native.moreSteps = false
        }
        guard operationID == id else { return }
        driveInProgress = false
      } while Self.stoppedForUser(result)
      performance.completed(action, result: result)
      if index == 0 {
        performance.measure("toDispatch", max(0, (began - turnStarted) * 1000) + result.contextMS)
      }
      let failed = ![.verified, .dispatched].contains(result.status)
      let detail = failed || (result.status == .dispatched && result.message != "Sent to app")
        ? " · " + LiveFiles.safe(result.message, max: 140) : ""
      let timing = [result.contextMS, result.dispatchMS, result.verifyMS]
        .map { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), $0) }.joined(separator: "/")
      trace("Native result", "Step \(index + 1)/\(actions.count) · \(action.descriptor.id) · \(result.status.rawValue) · \(Int(LivePerformance.ms(began))) ms · stages \(timing)" + detail,
            suspected: failed)
      switch result.status {
      case .verified: break
      case .dispatched: verified = verified && action.sentReport(result.message) != nil
      case .unsupported, .uncertain, .denied:
        let warning = typedCheckID == id && result.status == .uncertain
          ? "Local result uncertain. Check the app before trying again." : result.message
        completeTurn(id, outcome: result.status.rawValue, message: warning)
        return
      }
      priorApp = NSWorkspace.shared.frontmostApplication
      if result.status == .dispatched { sentNote = action.sentReport(result.message) ?? sentNote }
      if result.status == .dispatched, action.sentReport(result.message) == nil { unproved = unproved ?? action.toCheck }
      if index + 1 < actions.count, actions[index + 1].needsForeground,
         let expected = result.bundleID, expected != priorApp?.bundleIdentifier {
        completeTurn(id, outcome: "Target changed", message: "The active app changed. Check the destination.")
        return
      }
    }
    if let handOff {
      execution = nil
      performance.fallbacks += 1
      trace("Screen planner", "After the direct part")
      beginPlanner(handOff)
      return
    }
    let local = typedCheckID == id
    // A sent search or visit is not a failure: requests waiting behind it still run.
    let sent = verified ? sentNote : nil
    let note = sent ?? (verified ? "Local action verified." : LiveProof.unsure(unproved ?? "the app"))
    completeTurn(id, outcome: verified && sent == nil ? "Native verified" : "Dispatched without proof",
                 message: local || !verified || sent != nil ? note : "", success: verified, suspected: false,
                 quiet: !local && verified && sent == nil)
  }

  private func navigate(_ action: LiveAction, target: NSRunningApplication?,
                        allowed: @escaping LiveNative.Permission) async -> LiveNativeResult {
    let start = LivePerformance.now()
    func result(_ status: LiveNativeResult.Status, _ text: String) -> LiveNativeResult {
      LiveNativeResult(status: status, message: text, bundleID: target?.bundleIdentifier,
                       contextMS: 0, dispatchMS: LivePerformance.ms(start), verifyMS: 0)
    }
    guard let target, let bundle = target.bundleIdentifier, allowed(bundle) else {
      return result(.denied, "Focus the approved app first.")
    }
    var project = "", thread: String?, create = false
    switch action {
    case .project(let name): project = name
    case .conversation(let name): thread = name
    case .newConversation: create = true
    default: return result(.unsupported, "Choose a project or conversation.")
    }
    do {
      try await interaction.navigate(bundleID: bundle, project: project, thread: thread, newConversation: create) {
        allowed(bundle) && !target.isTerminated && !self.guardrail.userActive
      }
      return result(.verified, "Verified")
    } catch {
      // It may have clicked before the user's input stopped it: never repeated.
      if allowed(bundle) && guardrail.userActive { return result(.uncertain, LiveGuard.partlyForUser) }
      return result(.uncertain, (error as? LiveInteractionFailure)?.localizedDescription ?? "Check the selected project.")
    }
  }

  func completeTurn(_ id: UUID, outcome: String, message: String, success: Bool = false,
                    suspected: Bool? = nil, quiet: Bool = false) {
    guard operationID == id, !guardrail.interruptionPending else { return }
    let wasCheck = typedCheckID == id
    if wasCheck {
      // Late callbacks must not inherit ordinary Drive authorization after
      // the stricter, one-check recorder and screen guards are removed.
      LiveInteraction.restoreAccessibility()
      if success, let localDraft, draft.utf8.elementsEqual(localDraft.utf8) { draft = "" }
      localDraft = nil
      operationID = UUID()
      typedCheckID = nil
    }
    driveInProgress = false
    execution = nil
    if let objective {
      (reportURL, recoveryAvailable) = objective.recoveryInfo
      self.objective = nil
    }
    objectiveProgress = ""
    performance.measure("endToEnd", LivePerformance.ms(turnStarted))
    if !success { markFailedTurn() }
    finishTrace(outcome, suspected: suspected ?? !success)
    let hasCallout = !actionHint.isEmpty
    streamingAnswer = false
    suppressReplies = quiet || success || hasCallout || wasCheck
    working = false
    if !listening { guardrail.stop() }
    status = quiet ? "Ready" : message
    answer = success && !quiet ? message : ""
    if wasCheck {
      finishAction(success ? "Check complete" : "Check Live settings")
    } else if hasCallout {
      finishAction(success || quiet ? nil : "Check the result")
    }
    onFinished?(success)
    // The next spoken request may depend on a selection or target that never changed.
    if success { nextRequest() } else { discardQueue("Previous turn stopped") }
  }
}

extension LiveAction {
  #if SIDEKICK_QA
  var textEditProbe: Bool {
    switch self {
    case .edit(.selectAll), .edit(.beginning), .edit(.end), .scroll: return true
    default: return false
    }
  }
  #endif

  func localEditor(_ id: String?, scope: String) -> Bool {
    if case .insert = self { return true }
    #if SIDEKICK_QA
    return textEditProbe && id == "com.apple.TextEdit" && scope.lowercased() == "textedit"
    #else
    return false
    #endif
  }

  var needsForeground: Bool {
    switch self {
    case .runRecipe, .window(.previousApp), .window(.desktop), .window(.showAllWindows): return false
    default: return descriptor.isContextual
    }
  }
  var feedback: String {
    switch self {
    case .openApp(let name):
      // Explicit display vocabulary only. App targets can contain paths,
      // confidential project names, and arbitrary user-provided text.
      let apps = ["Safari", "Spotify", "ChatGPT", "Codex", "Finder", "Notes", "Chrome",
                  "Mail", "Calendar", "Music", "Messages", "Maps", "Preview", "Photos"]
      guard let app = apps.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
        else { return "Opening app" }
      return "Opening " + app
    case .quitApp: return "Quitting app"
    case .openFolder, .revealFile: return "Opening folder"
    case .settings: return "Opening settings"
    case .browser(.address): return "Focusing URL bar"
    case .browser(.back): return "Going back"
    case .browser(.forward): return "Going forward"
    case .browser(.nextTab), .browser(.previousTab): return "Switching tabs"
    case .browser(.newTab), .browser(.reopenTab): return "Opening tab"
    case .browser(.closeTab): return "Closing tab"
    case .browser(.reload): return "Refreshing page"
    case .browser(.top), .browser(.bottom): return "Scrolling"
    case .browser(.find): return "Finding text"
    case .browser: return "Adjusting zoom"
    case .click(let label), .messageButton(let label):
      guard isValid else { return "Clicking…" }
      switch label.lowercased() {
      case "next", "next page", "go to next page": return "Clicking Next"
      case "back", "go back": return "Clicking Back"
      case "show details", "hide details", "details": return "Clicking Details"
      default: return label.count <= 12 ? "Clicking " + label.capitalized : "Clicking…"
      }
    case .focusField(let name): return name.lowercased().contains("search") ? "Focusing Search" : "Focusing field"
    case .insert, .insertDraft, .replaceSelection: return "Typing…"
    case .edit(.copy): return "Copying"
    case .edit(.paste): return "Pasting"
    case .edit(.save): return "Saving"
    case .edit(.cut): return "Cutting"
    case .edit: return "Editing"
    case .findFile, .findOnPage, .webSearch: return "Searching"
    case .url: return "Opening page"
    case .window(.previousApp): return "Switching apps"
    case .window(.nextWindow), .window(.previousWindow): return "Switching windows"
    case .window(.closeWindow): return "Closing window"
    case .window: return "Arranging windows"
    case .scroll: return "Scrolling"
    case .media(.brighter), .media(.dimmer): return "Adjusting display"
    case .media(.play), .media(.next), .media(.previous): return "Changing playback"
    case .media(.pause): return "Pausing playback"
    case .media, .volume: return "Adjusting volume"
    case .screenshot: return "Taking screenshot"
    case .finder(.preview): return "Previewing file"
    case .finder(.openSelected): return "Opening selection"
    case .finder(.newFolder), .newFolder: return "Creating folder"
    case .finder(.rename), .rename: return "Renaming item"
    case .finder: return "Using Finder"
    case .project, .openProject: return "Opening project"
    case .conversation, .newConversation: return "Opening chat"
    case .runRecipe: return "Running task"
    }
  }

  /// The non-modal notice shown for `LiveGuard.noticeSeconds` before a
  /// sensitive action with no spoken undo; nil runs it at once.
  var notice: String? {
    switch self {
    case .window(.closeWindow): return "Closing window · say stop or press Esc"
    case .edit(.save): return "Saving · say stop or press Esc"
    case .rename: return "Renaming item · say stop or press Esc"
    case .newFolder: return "Creating folder · say stop or press Esc"
    default: return nil
    }
  }
}

extension LiveController {
  func runMCP(_ request: LiveMCP, id: UUID) async {
    func ready() -> Bool { validDrive(id) && builtIn && !listening && !sharing && !usesAudio && !connected }
    let config = URL.applicationSupportDirectory.appending(path: "Sidekick/mcp.json")
    do {
      guard ready(), guardrail.start(), let resources = Bundle.main.resourceURL else {
        throw LiveFailure("Check Live permissions and stop sharing first.")
      }
      let inspection = try await request.invoke(resources: resources, config: config)
      guard ready(), let command = inspection.command, let tool = inspection.tool,
        let binding = inspection.configID, LiveFiles.reviewable(command), LiveFiles.reviewable(tool)
      else { throw LiveFailure("Could not verify the configured tool.") }
      let detail = """
        Run trusted local software as your user. Only approve a server you trust.
        Server  \(command)
        Tool  \(tool)
        Alias  \(request.alias)
        Query  \(request.query)
        """
      guard await review(title: "Allow this MCP lookup?", detail: detail, accept: "Run once", id: id),
            ready() else {
        completeTurn(id, outcome: "MCP declined", message: "Cancelled", suspected: false)
        return
      }
      status = "Looking up"
      let reply = try await request.invoke(configID: binding, resources: resources, config: config)
      guard ready(), let text = reply.text, LiveFiles.reviewable(text, multiline: true) else {
        throw LiveFailure("No usable result from the tool.")
      }
      // Result is display-only. No speech, follow-up context, diagnostic text or planner.
      completeTurn(id, outcome: "MCP lookup", message: "", success: true, quiet: true)
      if !working { status = "MCP · " + text }
    } catch {
      guard operationID == id else { return }
      completeTurn(id, outcome: "MCP stopped",
        message: (error as? LiveFailure)?.localizedDescription ?? "Check your MCP configuration.")
    }
  }
}
