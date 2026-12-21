import AppKit

// End-to-end objective exercise. Only the clock, desktop, local inference and
// responses are simulated. The scheduler, checkout state, message driver,
// receipt matching, artifact verification, ledger and report are production code.
private struct CheckFailure: Error { let reason: String }
private func check(_ ok: Bool, _ reason: String) throws {
  if !ok { throw CheckFailure(reason: reason) }
}
@MainActor private func reject(_ reason: String, _ body: () async throws -> Void) async throws {
  do { try await body() } catch { return }
  throw CheckFailure(reason: "Expected rejection: " + reason)
}

@MainActor private final class Trial: LiveConversationPort {
  typealias Scene = LiveConversationScene
  typealias Target = LiveInteraction.Target
  let queue: LiveQueue
  let origin: Date
  var now: Date
  let root: URL
  let projects: [String]
  let bundle = "local.fixture.chat"
  var permitted = true
  var controlling = false
  var sends = [String]()
  var committed = Set<String>()
  var failures = [String]()
  var failedTicket: String?
  var correctedTicket: String?
  var wrongArtifact: String?
  var replacedArtifact: String?
  var missedTicket: String?
  var awaitingReconciliation = false
  var missingThreadTicket: String?
  var interruptedTicket: String?
  var confirmedBeforeRestart: String?
  var completed = Set<String>()
  var receiptSeconds: TimeInterval = 0
  var sleeps = 0
  var inputEvents = 0
  var nativeCalls = 0
  var nativeTimes = [Int]()
  var stopDuringWait = false
  var interruptNative = false
  var exerciseFaults = false
  var statuses = Set<String>()
  weak var engine: LiveObjectiveEngine?

  init(_ folder: URL) throws {
    let here = folder.resolvingSymlinksInPath()
    let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    try check(here.path.hasPrefix(temp.path + "/") &&
      FileManager.default.fileExists(atPath: here.appending(path: "synthetic").path), "Isolated fixture required")
    queue = try LiveQueue(script: here.appending(path: "fixture.py"))
    root = here.appending(path: "state")
    guard let start = Double(try String(contentsOf: here.appending(path: "clock"), encoding: .utf8)),
      queue.root.standardizedFileURL.path == here.path, queue.repos.count == 9 else { throw CheckFailure(reason: "Invalid fixture") }
    origin = Date(timeIntervalSince1970: start)
    now = origin
    projects = queue.repos.indices.map { "Fixture project \($0 + 1)" }
  }

  func plan() throws -> LiveObjective {
    let brief = queue.root.standardizedFileURL.appending(path: "instructions.md")
    let contents = Data("Review only the assigned synthetic checkout. Remain offline.".utf8)
    try contents.write(to: brief, options: .atomic)
    let phases = zip(["Inspect","Plan","Implement","Test","Review"], [15,15,45,20,5]).map {
      LiveObjective.Phase(name: $0, task: $0 + " the synthetic fixture.", weight: $1)
    }
    let routes = zip(queue.repos, projects).map {
      LiveObjective.Destination(item: $0, project: $1, label: "Trial for " + $1)
    }
    let flow = LiveObjective.Workflow(script: queue.script.path, scriptHash: queue.scriptSHA256,
      inventoryHash: queue.inventorySHA256, instructions: brief.path, instructionsHash: LiveFiles.hash(contents),
      bundle: bundle, routes: routes, phases: phases,
      priorities: ["Correctness and data integrity", "Integration and regression testing", "Performance and resource use",
                   "Customer journeys and accessibility", "Independent review and remaining opportunities"],
      closingReview: "Independently inspect earlier changes. No editing or new commits.", reportingSeconds: 600,
      template: "Ticket {ticket} for {item} in {checkout}. Phase {phase}. Stop before {deadline}. {task}",
      account: NSUserName(), marker: "SM")
    return try LiveObjective(title: "Fixture", original: "Exercise the local test queue only.",
      startsAt: origin, endsAt: origin.addingTimeInterval(46800), restrictions: ["No external work."],
      applications: [bundle], allowSystem: false, steps: [], workflow: flow).validated(now: now)
  }

  func advance(_ interval: TimeInterval) throws {
    try check(interval > 0 && interval.isFinite, "Non-positive virtual wait")
    now.addTimeInterval(interval)
    try Data(String(now.timeIntervalSince1970).utf8).write(to: queue.root.appending(path: "clock"), options: .atomic)
  }

  func makeEngine(_ ledger: LiveLedger) -> LiveObjectiveEngine {
    // New process equivalent. No driver state, authorization history or previous
    // in-memory receipt confirmation survives restoration of a reviewed ledger.
    let driver = LiveInteraction(port: self)
    let services = LiveWorkServices(now: { self.now }, sleep: { delay in
      self.sleeps += 1
      try check(self.sleeps < 25000, "Unbounded polling")
      try self.advance(delay)
      if self.stopDuringWait {
        self.stopDuringWait = false
        self.engine?.interrupt("Stopped")
      } else if self.exerciseFaults && self.sends.count == 3 && self.interruptedTicket == nil {
        self.interruptedTicket = self.sends.last
        self.engine?.interrupt("Interrupted before receipt")
      }
    }, authorized: { self.permitted }, takingInput: { self.controlling = $0 },
    progress: { status, _ in
      self.statuses.insert(status)
      if self.exerciseFaults && status == "Verifying" && self.sends.count == 3 &&
          self.confirmedBeforeRestart == nil && self.engine?.record.visit?.delivery?.status == .observed {
        self.confirmedBeforeRestart = self.sends.last
        self.engine?.interrupt("Interrupted after receipt")
      }
    }, execute: { action, allows in
      self.nativeCalls += 1
      self.nativeTimes.append(Int(self.now.timeIntervalSince(self.origin)))
      let approved = action == .openApp("Safari") && allows("com.apple.Safari") && !allows("com.apple.Music")
      if self.interruptNative {
        self.interruptNative = false
        self.engine?.interrupt("Input interrupted")
      }
      return LiveNativeResult(status: approved ? .verified : .denied, message: "Fixture result",
        bundleID: "com.apple.Safari", contextMS: 0, dispatchMS: 0, verifyMS: 0)
    }, observe: { _ in true }, advise: { _, _ in (#"{"choice":"continue"}"#, 0) },
    preflight: { await driver.preflight(bundleID: $0, projects: $1) },
    dispatch: { prompt, target, authorize, commit in
      self.destination = target
      do {
        try await driver.dispatch(prompt, to: target, authorized: authorize, beforeSend: commit)
      } catch {
        self.failures.append("dispatch: " + error.localizedDescription)
        throw error
      }
      // Model a transport error *after* the action landed but before the
      // caller learned whether it succeeded. Only observe the original ticket.
      if self.exerciseFaults && self.sends.count == 2 { throw LiveInteractionFailure.delivery }
    }, thread: { target in
      if self.exerciseFaults, self.missingThreadTicket == nil {
        self.missingThreadTicket = target.ticket
        return nil
      }
      return await driver.currentThread(target)
    }, receipt: { target in
      if self.confirmedBeforeRestart == target.ticket {
        self.failures.append("Polled a confirmed receipt again")
        return .blocked("Confirmed ticket is no longer visible")
      }
      do { try self.respond(to: target) }
      catch {
        self.failures.append("evidence: " + String(describing: error))
        return .blocked("Fixture error")
      }
      let result = await driver.observe(target)
      if case .completed = result, (!self.exerciseFaults || self.missingThreadTicket != nil),
         let delivery = self.engine?.record.visit?.delivery {
        self.receiptSeconds += self.now.timeIntervalSince(delivery.created)
      }
      return result
    })
    let instance = LiveObjectiveEngine(record: ledger, services: services, root: root)
    engine = instance
    return instance
  }

  // Synthetic AX nodes retain stable identities between composition and Send.
  private let window = NSObject(), editor = NSObject(), send = NSObject()
  private var selected = 0
  private var draft = ""
  private var focused = false
  private var messages = [Int: [(String, String)]]()
  private var buttons = [Int: Int]()
  private var destination: Target?
  private var pending: (assignment: LiveQueue.Assignment, delivery: LiveLedger.Delivery, phase: String, ready: Date)?

  func requestTree(_ bundleID: String) throws {
    try check(bundleID == bundle, "Read outside grant")
  }
  func activate(_ bundleID: String) async throws {
    try check(bundleID == bundle && permitted, "Activation outside grant")
  }

  func read(_ bundleID: String, foreground: Bool) async throws -> Scene {
    try check(bundleID == bundle, "Read outside grant")
    var nodes = [Scene.Node]()
    @discardableResult func add(_ parent: Int?, _ role: String, _ name: String = "",
                                raw: NSObject = NSObject(), value: String? = nil, active: Bool = false) -> Int {
      var node = Scene.Node(ref: LiveControlRef(raw: raw), parent: parent, role: role)
      node.name = name
      node.value = value
      node.selected = active
      nodes.append(node)
      return nodes.count - 1
    }
    let root = add(add(nil, "AXWindow", raw: window), "AXGroup", "ChatGPT")
    let nav = add(root, "AXGroup", "Sidebar")
    buttons.removeAll()
    for (index, project) in projects.enumerated() {
      let group = add(nav, "AXGroup")
      let header = add(group, "AXButton", project, active: index == selected)
      nodes[header].expanded = true
      buttons[add(group, "AXButton", "New chat")] = index
      if messages[index] != nil {
        buttons[add(group, "AXButton", "Trial for " + project, active: index == selected)] = index
      }
    }
    if messages[selected] == nil { add(root, "AXHeading", "New chat") }
    for (role, message) in messages[selected, default: []].suffix(4) {
      add(add(root, "AXGroup", role), "AXStaticText", value: message)
    }
    add(root, "AXTextArea", "Message", raw: editor, value: draft)
    if !draft.isEmpty { add(root, "AXButton", "Send", raw: send) }
    if pending != nil && !awaitingReconciliation { add(root, "AXButton", "Stop generating") }
    return Scene(pid: 7, window: LiveControlRef(raw: window), nodes: nodes,
                 focused: focused ? LiveControlRef(raw: editor) : nil)
  }

  func press(_ index: Int, in scene: Scene) throws {
    guard let project = buttons[index] else { throw LiveInteractionFailure.action }
    if scene.nodes[index].name == "New chat" {
      try check(messages[project] == nil, "Duplicate conversation")
    }
    selected = project
    focused = false
  }
  func focus(_ index: Int, in scene: Scene) throws {
    try check(scene.nodes[index].ref == LiveControlRef(raw: editor), "Wrong field")
    focused = true
  }
  func type(_ text: String, at index: Int, in scene: Scene, authorized: @escaping () -> Bool) async throws {
    try check(authorized() && draft.isEmpty && focused, "Overwrite or unauthorized composition")
    inputEvents += 1
    draft = text
  }
  func clearProbe(field: Int, in scene: Scene, exact: String) throws {
    throw CheckFailure(reason: "Probe not expected")
  }

  func submit(_ button: Int, field: Int, in scene: Scene, exact: String, authorized: () -> Bool) throws {
    // Re-open the actual authenticated checkpoint independently of the engine.
    guard let ledger = try LiveCheckpoint(root: root).read(), let visit = ledger.visit,
          let assignment = visit.assignment, let delivery = visit.delivery,
          let phase = ledger.objective.workflow?.phases[delivery.phaseIndex].name else {
      throw CheckFailure(reason: "No durable send intent")
    }
    let target = delivery.target
    try check(authorized() && permitted && now < ledger.objective.cutoff && now >= ledger.objective.startsAt,
      "Unauthorized or out-of-window send")
    try check(delivery.status == .committing && target == destination && pending == nil,
      "Overlapping work or missing pre-send checkpoint")
    try check(exact == draft && projects[selected] == target.project && assignment.repo == queue.repos[selected]
      && exact.contains(assignment.checkout.path) && exact.contains(assignment.repo) && exact.contains(target.ticket),
      "Incorrect project, text or checkout")
    try check(exact.contains("RESULT \(target.ticket) <HEAD> PASS 0"), "Missing evidence format in the approved prompt")
    try check(!sends.contains(target.ticket), "Duplicate send")
    sends.append(target.ticket)
    if delivery.correction && assignment.repo == queue.repos[0] && failedTicket != nil {
      correctedTicket = target.ticket
    }
    if delivery.correction && assignment.repo == queue.repos[1] && wrongArtifact != nil {
      replacedArtifact = target.ticket
    }
    messages[selected, default: []].append(("User", draft))
    draft = ""
    let duration = delivery.due.timeIntervalSince(now)
    try check(duration > 0, "Send after phase budget")
    pending = (assignment, delivery, phase, now.addingTimeInterval(duration * 0.75))
  }

  private func respond(to target: Target) throws {
    guard let job = pending, now >= job.ready, !awaitingReconciliation else { return }
    let ticket = target.ticket
    let item = job.assignment.repo
    let pass = job.assignment.pass
    let checkout = job.assignment.checkout
    try check(target == job.delivery.target && projects[selected] == target.project,
      "Receipt mixed up with another conversation")
    if exerciseFaults && item == queue.repos.last && pass == 2 && missedTicket == nil {
      missedTicket = ticket
      awaitingReconciliation = true
      // Other tickets never satisfy a pending receipt.
      messages[selected, default: []].append(("Assistant", "SM unrelated-ticket DONE"))
      return
    }
    pending = nil
    let file = checkout.appending(path: "sample.txt")
    if job.phase == "Implement" && pass == 1 && !committed.contains(item) {
      let old = try String(contentsOf: file, encoding: .utf8)
      try Data((old + "Synthetic local change for \(ticket)\n").utf8).write(to: file)
      try git(checkout, "add", "sample.txt")
      try git(checkout, "commit", "-qm", "Synthetic fixture candidate")
      committed.insert(item)
    }
    let head = try git(checkout, "rev-parse", "HEAD")
    let sample = try String(contentsOf: file, encoding: .utf8)
    try check(sample.hasPrefix("Synthetic project \(selected)\n"), "Wrong project under test")
    let fail = exerciseFaults && item == queue.repos.first && job.phase == "Test" && failedTicket == nil
    if fail { failedTicket = ticket }
    let tests = fail ? "Synthetic fixture check failed" : "Synthetic fixture check passed"
    let artifact = "Result-\(ticket).txt"
    let payload: [String: Any] = [
      "ticket": ticket, "item": item, "pass": pass, "phase": job.phase, "head": head,
      "summary": "Synthetic \(job.phase) finished", "tests": tests, "risks": "Fixture only",
      "verified": !fail, "exitCode": fail ? 1 : 0, "artifacts": [artifact]
    ]
    let parent = checkout.deletingLastPathComponent()
    func publish(_ name: String, _ data: Data) throws {
      let url = parent.appending(path: name)
      try data.write(to: url, options: .withoutOverwriting)
      try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
    }
    let spoof = exerciseFaults && selected == 1 && job.phase == "Plan" && wrongArtifact == nil
    if spoof { wrongArtifact = ticket }
    let artifactID = spoof ? ticket + "x" : ticket
    let footer = fail ? "" : "RESULT \(artifactID) \(head) PASS 0\n"
    try publish(artifact, Data("Ticket \(artifactID) · \(job.phase) · \(tests)\n\(footer)".utf8))
    try publish("Evidence-\(ticket).json", JSONSerialization.data(withJSONObject: payload))
    messages[selected, default: []].append(("Assistant", "Fixture completed.\n\(target.marker) \(ticket) DONE"))
    completed.insert(ticket)
  }

  @discardableResult private func git(_ folder: URL, _ args: String...) throws -> String {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", folder.path, "-c", "core.hooksPath=/dev/null"] + args
    process.environment = ["PATH":"/usr/bin:/bin", "GIT_CONFIG_GLOBAL":"/dev/null", "GIT_CONFIG_NOSYSTEM":"1",
                           "GIT_ALLOW_PROTOCOL":"file", "GIT_TERMINAL_PROMPT":"0"]
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try check(process.terminationStatus == 0, "Fixture checkout operation failed")
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

@main @MainActor private enum LiveEngineChecks {
  static func main() async {
    do {
      try evidenceChecks()
      if CommandLine.arguments.dropFirst().first == "--evidence-only" { return }
      try await resumeFocus()
      try recoveryPresentation()
      // Span both observation intervals and the engine's one-minute sleep cap.
      for duration in [1, 2, 14, 15, 16, 20, 59, 60, 61] {
        try await waitBoundaries(duration)
      }
      try workflowFields()
      if CommandLine.arguments.dropFirst().first == "--focus-only" { return }
      let start = ContinuousClock.now
      let trial = try Trial(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
      func clone(_ name: String) throws -> Trial {
        let folder = trial.queue.root.deletingLastPathComponent().appending(path: name)
        try FileManager.default.copyItem(at: trial.queue.root, to: folder)
        return try Trial(folder)
      }
      let short = try clone("short"), closed = try clone("closed")
      try await lifecycle(clone("stop"))
      try await nativeRecovery(clone("uncertain"))
      try await late(short, closed)
      try await cadence(clone("cadence"))
      try await endurance(trial)
      print("Actual elapsed \(start.duration(to: .now)). No live desktops, external messages or production queues used.")
    } catch {
      print("Engine checks failed:", error)
      exit(1)
    }
  }

  static func evidenceChecks() throws {
    typealias Engine = LiveObjectiveEngine
    let ticket = "fixture-014235"
    let head = String(repeating: "a", count: 40)
    let replacement = String(head.prefix(39)) + "b"
    let footer = "RESULT \(ticket) \(head) PASS 0"
    let log = "swift test\n12 passed, 0 failures, 0 errors\n" + footer
    func outcome(_ logs: [String], tests: String = "passed", verified: Bool = true,
                 exit: Int? = 0) -> Engine.CheckResult {
      let proof = Engine.Proof(ticket: ticket, item: "fixture/test", phase: "test", pass: 1,
        summary: "synthetic", tests: tests, risks: "", verified: verified, exitCode: exit,
        head: head, artifacts: ["test.log"])
      return Engine.checkEvidence(proof, logs: logs)
    }
    try check(outcome([log]) == .passed, "Valid independent test output rejected")
    for gap in ["\n", "\r\n", "\n\t"] {
      for marker in ["FAILED", "ERROR", "SKIPPED"] {
        let mixed = "12 passed\nfirst suite exit status 0\(gap)\(marker): second suite"
        let expected: Engine.CheckResult = marker == "SKIPPED" ? .inconclusive : .failed
        try check(outcome([mixed + "\n" + footer]) == expected && outcome([log], tests: mixed) == expected,
                  "A zero on the preceding line hid \(marker)")
      }
    }
    let artifacts = [log, "\(ticket) pending review", "\(ticket) FAILED"]
    for i in artifacts.indices {
      for j in artifacts.indices where i != j {
        try check(outcome([artifacts[i], artifacts[j], artifacts[3-i-j]], verified: false) == .failed,
                  "Artifact order hid a failed suite")
      }
    }
    for logs in [[], ["\(ticket) FAILED"], ["\(ticket) passed"], [footer],
                 ["tests failed\n" + footer], ["not passed\n" + footer],
                 ["Ticket \(ticket) pass 2\n" + footer], ["0 passed\n" + footer], [log, "tests skipped"],
                 ["passed\n\u{1b}[31mFAILED\u{1b}[0m\n" + footer],
                 ["1 failed and 4 passed\n" + footer], ["skipped, other tests passed\n" + footer],
                 ["exit code 12, passed\n" + footer], [log, "\(ticket) FAILED"],
                 [log.replacingOccurrences(of: head, with: replacement)],
                 [log.replacingOccurrences(of: ticket, with: ticket + "x")], [log + "\n" + footer]] {
      try check(outcome(logs) != .passed, "Conflicting, incomplete or unrelated output accepted")
    }
    try check(outcome([log], exit: nil) != .passed && outcome([log], exit: 1) != .passed &&
              outcome([log], verified: false) != .passed && outcome([log], tests: "failed") != .passed,
              "Log overrode JSON evidence")
    func audit(_ revision: String, status: LiveQueue.Status = .ready) -> LiveQueue.Audit {
      .init(status: status, lastStatus: .unchanged, visits: 2, changedFiles: 1, branch: "synthetic", head: revision,
            hasCheckout: true, clean: true, baseMatches: true, headMatches: true, branchMatches: true,
            noRemotes: true, ancestry: true, changed: true, bundleValid: true, diffClean: true)
    }
    var target = LiveLedger.TargetState()
    target.passes = 2
    target.lastStatus = "ready"
    try check(Engine.auditSummary(audit(head), target: target).hasPrefix("Review"), "A missing pin passed")
    target.verifiedHead = head
    let restored = try JSONDecoder().decode(LiveLedger.TargetState.self, from: LiveFiles.encode(target))
    try check(restored.verifiedHead == head && Engine.auditSummary(audit(head), target: restored).hasPrefix("Verified"),
              "Full tested revision did not survive restoration")
    try check(Engine.auditSummary(audit(replacement), target: restored).hasPrefix("Review") &&
      Engine.auditSummary(audit(head, status: .review), target: restored).hasPrefix("Review"),
      "A different revision with the same short hash or a changed queue outcome passed")
    print("Independent output, exit code, exact revision and restored audit checks passed")
  }

  static func isolatedServices(_ now: Date) -> LiveWorkServices {
    LiveWorkServices(now: { now }, sleep: { _ in throw CheckFailure(reason: "Unexpected wait") },
      authorized: { true }, takingInput: { _ in }, progress: { _, _ in }, execute: { _, _ in fatalError() },
      observe: { _ in false }, advise: { _, _ in fatalError() }, preflight: { _, _ in fatalError() },
      dispatch: { _, _, _, _ in fatalError() }, thread: { _ in fatalError() }, receipt: { _ in fatalError() })
  }

  /// No desktop, queue, or routing shortcuts. Compare the focus preview to
  /// the actual first callback after restoring an authenticated checkpoint.
  static func resumeFocus() async throws {
    let now = Date()
    let chrome = "com.google.Chrome", safari = "com.apple.Safari"
    typealias Step = LiveObjective.Step
    let first = Step(kind: .action, text: "Go to the URL bar", app: chrome)
    let second = Step(kind: .action, text: "Open Safari and then go to the address bar.", app: safari,
                      dependsOn: [0], priority: 20)
    func ledger(_ steps: [Step]) throws -> LiveLedger {
      let plan = try LiveObjective(title: "Resume fixture", original: "Verify the next action",
        startsAt: now, endsAt: now.addingTimeInterval(300), restrictions: [],
        applications: [chrome, safari], allowSystem: false, steps: steps).validated(now: now)
      return LiveLedger(plan, now: now)
    }
    let later = now.addingTimeInterval(30)
    var waiting = try ledger([first, .init(kind: .wait, text: "", seconds: 30, dependsOn: [0])])
    waiting.steps[0].state = .verified
    waiting.steps[1] = .init(state: .waiting, due: later)
    try check(try waiting.initialAction(at: now) == nil, "Refocused a completed app while waiting")
    waiting.steps[1].state = .verified
    try check(try waiting.initialAction(at: later) == nil, "Refocused a finished plan")
    var priority = try ledger([first, .init(kind: .action, text: "Go to the URL bar", app: safari, priority: 5)])
    try check(try priority.initialAction(at: now)?.app == safari, "Initial priority ignored")
    priority.pendingUntil = later
    try check(try priority.initialAction(at: now) == nil, "Refocused before a requested delay")
    priority.pendingUntil = nil
    priority.nextCycle = later
    try check(try priority.initialAction(at: now) == nil, "Refocused between cycles")
    var blocked = try ledger([first, second, .init(kind: .action, text: "Go to the URL bar", app: chrome, dependsOn: [1]),
      .init(kind: .action, text: "Go to the URL bar", app: safari)])
    blocked.steps[0].state = .inconclusive
    let selection = try blocked.stepSelection()
    try check(selection.blocked == [1, 2] && selection.next == 3, "Failed dependency selected")
    try check(try blocked.initialAction(at: now)?.index == 3, "Independent work was not selected")

    var partial = try ledger([first, second])
    partial.status = .suspended
    partial.currentStep = 0 // stale step pointer must never override progress
    try check(try partial.initialAction(at: now)?.app == chrome, "Dependency priority inversion")
    partial.steps[0].state = .verified
    try check(try partial.initialAction(at: now)?.action == .openApp("Safari"), "Wrong compound action")
    partial.steps[1].command = 1
    let ready = try partial.initialAction(at: now)
    try check(ready?.index == 1 && ready?.app == safari && ready?.action == .browser(.address),
      "Resume ignored the command offset or selected the completed app")
    var done = partial
    done.steps[1].command = 2
    try check(try done.initialAction(at: now) == nil, "Refocused an exhausted command list")
    var between = try ledger([first, second])
    between.steps[0].command = 1
    try check(try between.initialAction(at: now)?.app == safari && between.steps[0].state == .pending,
      "An exhausted command held focus or preview changed the checkpoint")
    done.steps[1].command = 3
    try await reject("invalid command progress") { _ = try done.initialAction(at: now) }
    var revoked = partial.objective
    revoked.applications = [chrome]
    var invalid = LiveLedger(revoked, now: now)
    invalid.steps = partial.steps
    try await reject("unapproved resume target") { _ = try invalid.initialAction(at: now) }

    for uncertain in [false, true] {
      let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: folder) }
      var saved = partial
      if uncertain { saved.steps[1].state = .dispatched }
      let store = LiveCheckpoint(root: folder)
      try store.acquire()
      try store.write(&saved, now: now)
      store.closeLease()
      let restored = try LiveObjectiveEngine.recovery(at: folder, now: now)
      try check(try (restored.initialAction(at: now) == nil) == uncertain, "Uncertain dispatch selected for focus")
      var executed = [LiveAction]()
      var services = isolatedServices(now)
      services.execute = { action, allowed in
        executed.append(action)
        let scoped = allowed(safari) && !allowed(chrome) && !allowed(nil)
        return LiveNativeResult(status: scoped ? .verified : .denied, message: "Fixture",
          bundleID: safari, contextMS: 0, dispatchMS: 0, verifyMS: 0)
      }
      let engine = LiveObjectiveEngine(record: restored, services: services, root: folder)
      _ = try await engine.run()
      try check(executed == (uncertain ? [] : [.browser(.address)]) &&
        engine.record.steps[1].state == (uncertain ? .inconclusive : .verified), "Unexpected replay or grant mismatch")
    }
    // The message names the step that failed, not only that something did.
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let gated = try LiveObjective(title: "Gated", original: "Check, then act", startsAt: now,
      endsAt: now.addingTimeInterval(300), restrictions: [], applications: [safari], allowSystem: false,
      steps: [.init(kind: .observeApp, text: "running", app: safari, seconds: 5),
              .init(kind: .observeWindow, text: "Projects", app: safari, seconds: 5, dependsOn: [0]),
              .init(kind: .action, text: "scroll down", app: safari, dependsOn: [1])]).validated(now: now)
    var clock = now, acted = false
    var services = isolatedServices(now)
    services.now = { clock }
    services.sleep = { clock.addTimeInterval($0) }
    services.observe = { $0.kind == .observeApp }
    services.execute = { _, _ in
      acted = true
      return LiveNativeResult(status: .verified, message: "", bundleID: safari, contextMS: 0, dispatchMS: 0, verifyMS: 0)
    }
    let engine = LiveObjectiveEngine(record: LiveLedger(gated, now: now), services: services, root: folder)
    let message = try await engine.run()
    try check(!acted && engine.record.steps.map(\.state) == [.verified, .blocked, .blocked] &&
      engine.record.status == .incomplete && clock == now.addingTimeInterval(5) &&
      message.contains("Step 2 · Condition has not been verified."), "Unclear partial result: " + message)
    print("Resume focus, waiting, priority, dependencies, exact app grants, compound progress and no replay passed.")
  }

  /// A report and its recovery button must describe one authenticated snapshot.
  static func recoveryPresentation() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let store = LiveCheckpoint(root: root)
    defer { store.closeLease(); try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_800_000_000), end = now.addingTimeInterval(300)
    let plan = try LiveObjective(title: "Snapshot", original: "Wait for one second",
      startsAt: now, endsAt: end, restrictions: [], applications: ["com.apple.Safari"],
      allowSystem: false, steps: [.init(kind: .wait, text: "Wait", seconds: 1)]).validated(now: now)
    try store.acquire()
    for status in [LiveLedger.Status.prepared, .running, .suspended, .stopped, .expired, .finished, .incomplete] {
      var state = LiveLedger(plan, now: now)
      state.status = status
      try store.write(&state, now: now)
      let report = store.report(state.session)
      for exists in [false, true] {
        if exists { try LiveFiles.write(Data("Test report".utf8), to: report) }
        for offset in [-300.0, -1, -0.001, 0, 0.001, 1] {
          let info = LiveObjectiveEngine.recoveryInfo(at: root, now: end.addingTimeInterval(offset))
          let open = [.prepared, .running, .suspended, .stopped].contains(status)
          try check(info.report == (exists ? report : nil) && info.recoverable == (open && offset < 0),
                    "Wrong recovery view at \(status) + \(offset)")
        }
      }
    }
    var active = LiveLedger(plan, now: now), closed = LiveLedger(plan, now: now)
    closed.status = .finished
    try store.write(&active, now: now)
    let report = store.report(active.session)
    try LiveFiles.write(Data("First session".utf8), to: report)
    // Replace the progress file at the clock read between snapshot and return.
    var updateError: Error?
    func swapAtClockRead() -> Date {
      do { try store.write(&closed, now: now) }
      catch { updateError = error }
      return now
    }
    let before = LiveObjectiveEngine.recoveryInfo(at: root, now: swapAtClockRead())
    if let updateError { throw updateError }
    let after = LiveObjectiveEngine.recoveryInfo(at: root, now: now)
    try check(before.report == report && before.recoverable && after.report == nil && !after.recoverable,
              "Mixed report and authorization from distinct sessions")
    print("84 status/report/deadline combinations and one competing update passed")
  }

  /// The final virtual sleep may return normally even when a pause wins the race.
  static func waitBoundaries(_ duration: Int) async throws {
    typealias Engine = LiveObjectiveEngine
    let start = Date(timeIntervalSince1970: 1_800_000_000), app = "com.apple.Safari"
    let due = start.addingTimeInterval(Double(duration))
    for kind in [LiveObjective.Step.Kind.wait, .observeApp, .observeWindow, .visual] {
      let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: folder) }
      let plan = try LiveObjective(title: "Wait boundary", original: "Open Safari, wait, then select the URL bar",
        startsAt: start, endsAt: start.addingTimeInterval(90), restrictions: [], applications: [app],
        allowSystem: false, steps: [.init(kind: .action, text: "Open Safari", app: app),
          .init(kind: kind, text: "Wait", app: kind == .wait ? nil : app, seconds: duration, dependsOn: [0]),
          .init(kind: .action, text: "Go to the URL bar", app: app, dependsOn: [1])]).validated(now: start)
      var time = start, services = isolatedServices(start)
      var calls = [LiveAction](), observations = [Date](), frozen = 0
      weak var running: Engine?
      services.now = { time }
      services.execute = { action, _ in
        calls.append(action)
        return LiveNativeResult(status: .verified, message: "Fixture", bundleID: app,
                                contextMS: 0, dispatchMS: 0, verifyMS: 0)
      }
      services.observe = { _ in observations.append(time); return false }
      services.sleep = { seconds in
        time.addTimeInterval(seconds)
        // One interruption, even if resuming requires another sleep.
        guard let engine = running else { return }
        running = nil
        if kind == .wait {
          engine.interrupt("Paused")
          frozen = engine.record.revision
        } else if time < due { engine.deferWork(seconds: duration + 10) }
      }
      let first = Engine(record: LiveLedger(plan, now: start), services: services, root: folder)
      running = first
      if kind == .wait {
        try await reject("pause at wait boundary") { _ = try await first.run() }
        let saved = try Engine.recovery(at: folder, now: time)
        try check(try saved.revision == frozen && saved.status == .suspended &&
          saved.steps[1].state == .waiting && saved.initialAction(at: time) == nil, "Progress changed after pause")
        let resumed = Engine(record: saved, services: services, root: folder)
        _ = try await resumed.run()
        try check(calls == [.openApp("Safari"), .browser(.address)] && time == due
          && resumed.record.status == .finished, "Resume replayed an action or restarted the wait")
      } else {
        _ = try await first.run()
        try check(observations == [start] && calls == [.openApp("Safari")] &&
          first.record.steps[2].state == .blocked, "Observation or dependent action ran after timeout")
      }
    }
  }

  /// Read only synthetic queue files. No scheduler, checkout or message submission.
  static func workflowFields() throws {
    typealias Engine = LiveObjectiveEngine
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let item = "fixture/demo", session = "20270115-080000", app = "local.fixture.chat"
    let folder = root.appending(path: "inbox/\(session)/\(item)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let script = root.appending(path: "fixture.py")
    try Data("# inert\n".utf8).write(to: script)
    try Data(#"[{"repo":"fixture/demo","branch":"main","eligible":true}]"#.utf8)
      .write(to: root.appending(path: "inventory.json"))
    let queue = try LiveQueue(script: script)
    let route = LiveObjective.Destination(item: item, project: "Local", label: "Literal {instructions}")
    // Match the queue's realpath spelling, including /var -> /private/var.
    let flow = LiveObjective.Workflow(script: queue.script.path, scriptHash: queue.scriptSHA256,
      inventoryHash: queue.inventorySHA256, instructions: root.appending(path: "{destination}.md").path,
      instructionsHash: "", bundle: app, routes: [route], phases: [.init(name: "test", task: "Review", weight: 1)],
      reportingSeconds: 10, template: "{destination} | {instructions} | {task} {ticket} {item} {phase} {checkout} {deadline}",
      account: "fixture", marker: "QA", queue: queue)
    let now = Date(), end = now.addingTimeInterval(180)
    let plan = LiveObjective(title: "Local", original: "Synthetic", startsAt: now, endsAt: end, restrictions: [],
      applications: [app], allowSystem: false, steps: [], workflow: flow)
    var record = LiveLedger(plan, now: now)
    let head = String(repeating: "a", count: 40), base = String(repeating: "b", count: 40)
    let work = LiveQueue.Assignment(session: session, repo: item, pass: 2, focus: "", deadline: end,
      checkout: folder, branch: "main", base: base, head: head)
    let delivery = LiveLedger.Delivery(target: .init(bundleID: app, project: route.project, ticket: "fixture-1"),
      phaseIndex: 0, created: now, due: end, status: .preparing, promptHash: "", correction: false)
    let engine = Engine(record: record, services: isolatedServices(now), root: root)
    let message = try engine.prompt(flow, work, route, delivery)
    try check(message.hasPrefix("\(route.label) | \(flow.instructions) | Review fixture-1 "), "Expanded a field twice")

    for label in ["verification code", "SSH key", "backup code", "card pin", "recovery phrase"] {
      for sep in [" ", "_", "-"] {
        let text = label.replacingOccurrences(of: " ", with: sep) + " ZX719X"
        record.note("Blocked", text, now: now)
        try check(!record.incidents.last!.note.contains("ZX719X") &&
          !Engine.summary([text], fallback: "").contains("ZX719X"), "Private details retained")
      }
    }
    try check(Engine.summary(["Ticket ZX719X"], fallback: "") == "Ticket ZX719X", "Ordinary details lost")
    record.queuePlan = .init(session: session, start: now, end: end, repos: [item])
    record.targets[item] = .init(verifiedHead: head, passes: 2, lastStatus: "ready")
    record.audits = [item: "Verified · \(head.prefix(12)) · clean"]
    for (status, prior, ready) in [("unchanged", head, true), ("blocked", head, false),
      ("review", head, false), ("unchanged", String(repeating: "c", count: 40), false)] {
      let row: [String: Any] = ["session": session, "repo": item, "status": "ready", "base": base,
        "head": head, "summary": "Fixture", "minutes": 1, "passes": [
          ["status": "ready", "head": prior], ["status": status, "head": head]]]
      try JSONSerialization.data(withJSONObject: row).write(to: folder.appending(path: "report.json"))
      let report = LiveHandoff(record: record, now: now, waitingSince: nil, report: root.appending(path: "Report.md"))
      let markdown = report.markdown()
      try check(markdown.contains("Project folders"), "Missing canonical queue session")
      try check(markdown.contains(ready ? "· 1 ready ·" : "· 0 ready ·"),
        "Inconsistent final pass \(status), same head \(prior == head), expected ready \(ready)")
    }
  }

  static func lifecycle(_ trial: Trial) async throws {
    let objective = try LiveObjective(title: "Stop and restore", original: "Check the virtual browser",
      startsAt: trial.origin.addingTimeInterval(120), endsAt: trial.origin.addingTimeInterval(600),
      restrictions: ["Fixture only."], applications: ["com.apple.Safari"], allowSystem: false,
      steps: [.init(kind: .action, text: "Open Safari", app: "com.apple.Safari")]).validated(now: trial.now)
    let initial = LiveLedger(objective, now: trial.now)
    let first = trial.makeEngine(initial)
    trial.stopDuringWait = true
    try await reject("manual stop") { _ = try await first.run() }
    try check(first.record.status == .stopped && trial.nativeCalls == 0 && !trial.controlling, "Work continued after stop")
    let stopped = try LiveObjectiveEngine.recovery(at: trial.root, now: trial.now)
    trial.permitted = false
    try await reject("no renewed grant") { _ = try await trial.makeEngine(stopped).run() }
    try check(trial.nativeCalls == 0, "Restored without explicit approval")
    trial.permitted = true

    // Edit the authenticated payload but leave its envelope and tag in place.
    let file = trial.root.appending(path: "active.json")
    let good = try Data(contentsOf: file)
    var envelope = try JSONDecoder().decode([String: Data].self, from: good)
    envelope["payload"]?.append(32)
    try JSONEncoder().encode(envelope).write(to: file, options: .atomic)
    try await reject("tampered HMAC") { _ = try LiveObjectiveEngine.recovery(at: trial.root, now: trial.now) }
    try good.write(to: file, options: .atomic)
    let lock = LiveCheckpoint(root: trial.root)
    try lock.acquire()
    try await reject("second controller") { _ = try await trial.makeEngine(stopped).run() }
    lock.closeLease()
    try await reject("stale review") { _ = try await trial.makeEngine(initial).run() }
    let resumed = trial.makeEngine(stopped)
    _ = try await resumed.run()
    try check(trial.nativeCalls == 1 && resumed.record.status == .finished && trial.now >= objective.startsAt,
      "Approved restart did not execute exactly once")
    try await reject("replay completed session") { _ = try await trial.makeEngine(stopped).run() }
    try check(trial.nativeCalls == 1, "Completed step replayed")
    print("Manual stop, renewed approval, exclusive lease, tampering and stale replay checks passed.")
  }

  static func nativeRecovery(_ trial: Trial) async throws {
    let objective = try LiveObjective(title: "Partial action", original: "Ambiguous completion",
      startsAt: trial.origin, endsAt: trial.origin.addingTimeInterval(120),
      restrictions: [], applications: ["com.apple.Safari"], allowSystem: false,
      steps: [.init(kind: .action, text: "Open Safari", app: "com.apple.Safari", priority: 10),
              .init(kind: .action, text: "Open Safari", app: "com.apple.Safari", dependsOn: [0]),
              .init(kind: .wait, text: "", seconds: 5)], repeatInterval: 30).validated(now: trial.now)
    let first = trial.makeEngine(LiveLedger(objective, now: trial.now))
    trial.interruptNative = true
    try await reject("interruption after native dispatch") { _ = try await first.run() }
    let paused = try LiveObjectiveEngine.recovery(at: trial.root, now: trial.now)
    try check(paused.steps[0].state == .dispatched && !trial.controlling, "Missing native dispatch intent")
    let restored = trial.makeEngine(paused)
    _ = try await restored.run()
    try check(trial.nativeCalls == 1 && restored.record.steps.map(\.state) == [.inconclusive, .blocked, .verified]
      && restored.record.counts["Loop prevented"] == 1, "Uncertain action repeated or dependency violated")
    print("Uncertain native actions were not retried. Dependent work blocked and independent work completed.")
  }

  static func cadence(_ trial: Trial) async throws {
    let objective = try LiveObjective(title: "Recurring", original: "Preserve the approved interval",
      startsAt: trial.origin, endsAt: trial.origin.addingTimeInterval(310),
      restrictions: [], applications: ["com.apple.Safari"], allowSystem: false,
      steps: [.init(kind: .action, text: "Open Safari", app: "com.apple.Safari")],
      repeatInterval: 120).validated(now: trial.now)
    let first = trial.makeEngine(LiveLedger(objective, now: trial.now))
    trial.stopDuringWait = true
    try await reject("interruption during a repeat interval") { _ = try await first.run() }
    let paused = try LiveObjectiveEngine.recovery(at: trial.root, now: trial.now)
    let restored = trial.makeEngine(paused)
    _ = try await restored.run()
    try check(trial.nativeTimes == [0,120,240] && trial.now == objective.endsAt,
      "Repeat drift across restore: \(trial.nativeTimes)")
    print("Resumed repeat preserved its due time and stopped at the original deadline.")
  }

  static func late(_ short: Trial, _ closed: Trial) async throws {
    let plan = try short.plan()
    try short.advance(plan.cutoff.timeIntervalSince(short.now) - 300)
    let late = short.makeEngine(LiveLedger(plan, now: short.now))
    _ = try await late.run()
    try check(late.record.queuePlan?.start == short.now && late.record.queuePlan?.end == plan.endsAt &&
      late.record.counts["Intake closed"] == 1 && short.sends.isEmpty, "Shortened window allowed unsafe assignment")
    let full = try closed.plan()
    let fresh = LiveLedger(full, now: closed.now)
    try closed.advance(full.cutoff.timeIntervalSince(closed.now))
    try await reject("closed intake") { _ = try await closed.makeEngine(fresh).run() }
    try closed.advance(full.endsAt.timeIntervalSince(closed.now))
    try await reject("expired grant") { _ = try await closed.makeEngine(fresh).run() }
    try await reject("expired recovery") { _ = try LiveObjectiveEngine.recovery(at: closed.root, now: closed.now) }
    try check(try closed.queue.existingPlan() == nil && closed.inputEvents == 0, "Started an expired queue")
    print("Late arrival preserved the deadline. Closed intake and expired review produced no session.")
  }

  static func endurance(_ trial: Trial) async throws {
    let plan = try trial.plan()
    trial.exerciseFaults = true
    let unidentified = trial.makeEngine(LiveLedger(plan, now: trial.now))
    try await reject("missing conversation row") { _ = try await unidentified.run() }
    let retained = try LiveObjectiveEngine.recovery(at: trial.root, now: trial.now)
    try check(trial.sends.count == 1 && retained.status == .suspended && !trial.controlling
      && retained.visit?.delivery?.target.ticket == trial.missingThreadTicket
      && trial.missingThreadTicket == trial.sends.first, "Unidentifiable conversation lost its original ticket")
    let first = trial.makeEngine(retained)
    try await reject("interruption during third delivery") { _ = try await first.run() }
    try check(first.record.status == .suspended && first.record.visit?.delivery?.target.ticket == trial.interruptedTicket
      && trial.sends.count == 3 && !trial.controlling, "Failed interruption trial: \(first.record.summary) \(trial.failures)")
    let saved = try LiveObjectiveEngine.recovery(at: trial.root, now: trial.now)
    let received = trial.makeEngine(saved)
    try await reject("interruption after receipt") { _ = try await received.run() }
    let observed = try LiveObjectiveEngine.recovery(at: trial.root, now: trial.now)
    try check(observed.visit?.delivery?.status == .observed && trial.confirmedBeforeRestart == trial.interruptedTicket
      && trial.sends.count == 3 && !trial.controlling, "Terminal receipt did not survive an interruption")
    let resumed = trial.makeEngine(observed)
    try await reject("unrelated receipt") { _ = try await resumed.run() }
    try check(trial.awaitingReconciliation && trial.missedTicket != nil && resumed.record.status == .suspended
      && resumed.record.visit?.delivery?.target.ticket == trial.missedTicket && !trial.controlling,
      "Unconfirmed delivery not suspended: \(resumed.record.summary) \(trial.failures)")
    trial.awaitingReconciliation = false
    let final = trial.makeEngine(try LiveObjectiveEngine.recovery(at: trial.root, now: trial.now))
    do { _ = try await final.run() }
    catch {
      print("Before suspension:", final.record.events.suffix(5).map { $0.kind + " · " + $0.note }, trial.failures)
      throw error
    }
    let result = final.record
    try check(trial.failures.isEmpty, "Synthetic conversation errors: \(trial.failures)")
    let measured = result.durations.filter { $0.key.hasPrefix("Phase ") }.values.reduce(0, +)
    try check(abs(measured - trial.receiptSeconds) < 0.01, "Double-counted phase time after receipt recovery")
    try check(result.visit == nil && result.targets.count == 9 && trial.committed.count == 9,
      "Missing targets or synthetic checkouts")
    try check(result.targets.values.allSatisfy { $0.passes >= 2 }, "Second pass missing")
    try check(trial.failedTicket != nil && trial.correctedTicket != nil && trial.failedTicket != trial.correctedTicket,
      "No independent correction for failed check")
    try check(trial.wrongArtifact != nil && trial.replacedArtifact != nil && trial.replacedArtifact != trial.wrongArtifact,
      "An artifact containing only a longer ticket identifier was accepted")
    try check(trial.missedTicket != nil && result.counts["Missed receipt"] != nil, "Unrelated receipt was credited")
    try check(result.counts["Uncertain"] == 1 && result.counts["Recovery"] == 4,
      "Uncertain submission or restart not accounted for")
    try check(Set(trial.sends).count == trial.sends.count && trial.sends.count == trial.inputEvents &&
      Set(trial.sends) == Set(result.knownTickets), "Repeated submission or ticket mismatch")
    try check(trial.completed.count == trial.sends.count &&
      trial.interruptedTicket.map(trial.completed.contains) == true, "Lost delivery on restart")
    guard let report = final.report else { throw CheckFailure(reason: "No final report") }
    let text = try String(contentsOf: report, encoding: .utf8)
    try check(text.contains("9/9 reviewed"), "Missing scheduler summary in Live report")
    try check(text.contains("Missed receipt") && text.contains("Retry"), "Missing recovery counts in Live report")
    try check(!text.contains("unrelated-ticket"), "Leaked transcript")
    try check(result.status.terminal && trial.now <= plan.endsAt && !trial.controlling, "Control still active")
    try check(["Waiting", "Working", "Reporting"].allSatisfy(trial.statuses.contains), "Missing progress updates")
    let visits = result.targets.values.map(\.passes).reduce(0, +)
    let brief = result.targets.values.compactMap(\.closingReview).count
    try check(brief > 0 && result.counts["Final review"] == brief, "No independent closing reviews")
    try check(result.counts["Pass report"] == visits && result.audits?.count == 9 &&
      result.audits?.values.allSatisfy { $0.hasPrefix("Verified · ") } == true &&
      result.targets.values.allSatisfy { $0.verifiedHead != nil && !$0.gap },
      "Unverified or missing handoff")
    try check(trial.now == plan.cutoff, "Late-change checks stopped before the work cutoff")
    try check(result.status == .finished && visits == result.counts["Completed", default: 0] &&
      result.counts["Evidence"] == (visits - brief) * 5 + brief && result.counts["Retry"] == 2,
      "Incomplete final assignments: \(result.counts)")
    let elapsed = Int(trial.now.timeIntervalSince(trial.origin))
    try trial.advance(plan.endsAt.timeIntervalSince(trial.now))
    try await reject("no next window") { _ = try await trial.makeEngine(saved).run() }
    try check(try trial.queue.existingPlan()?.session == result.queuePlan?.session, "Session rollover")
    print("13h virtual window, engine ended at \(elapsed)s. 9/9 projects, \(visits) visits, \(trial.sends.count) unique simulated sends, 9 local synthetic commits.")
    print("Verified receipts \(result.counts["Receipt", default: 0]), successful phases \(result.counts["Evidence", default: 0]), polls \(result.counts["Receipt checks", default: 0]), corrections \(result.counts["Retry", default: 0]), waits \(trial.sleeps).")
    print("Independent closing reviews \(brief), pass reports \(result.counts["Pass report", default: 0]), handoff checks \(result.counts["Audit", default: 0]).")
    print("Completed visits \(result.counts["Completed", default: 0]), blocked \(result.counts["Blocked", default: 0]), inconclusive \(result.counts["Inconclusive", default: 0]), session status \(result.status.rawValue).")
    print("Interrupted receipt recovery, failed test, wrong artifact, missed receipt, report and no rollover passed.")
  }
}
