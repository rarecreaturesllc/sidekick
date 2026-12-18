import Foundation

/// No command, scheduler, external receipt, live account, or app is involved.
@main @MainActor enum LiveArchiveChecks {
  typealias Engine = LiveObjectiveEngine
  static let now = Date(timeIntervalSince1970: 1_800_000_000)
  static let end = now.addingTimeInterval(3600)
  static let plan = LiveObjective(title: "Test task", original: "Open Safari",
    startsAt: now, endsAt: end, restrictions: [], applications: ["com.apple.Safari"],
    allowSystem: false, steps: [.init(kind: .action, text: "Open Safari", app: "com.apple.Safari")])

  static func save(_ state: inout LiveLedger, at root: URL) throws {
    let store = LiveCheckpoint(root: root)
    try store.acquire()
    defer { store.closeLease() }
    _ = try store.read()
    try store.write(&state, now: now)
  }

  static func denied<T>(_ label: String, _ body: () throws -> T) {
    do { _ = try body() } catch { return }
    fatalError("Unexpectedly allowed \(label)")
  }

  static func replayDenied(_ record: LiveLedger, root: URL) async {
    let services = LiveWorkServices(now: { now + 10 }, sleep: { _ in fatalError() },
      authorized: { true }, takingInput: { precondition(!$0) }, progress: { _,_ in fatalError() },
      execute: { _,_ in fatalError() }, observe: { _ in fatalError() }, advise: { _,_ in fatalError() },
      preflight: { _,_ in fatalError() }, dispatch: { _,_,_,_ in fatalError() },
      thread: { _ in fatalError() }, receipt: { _ in fatalError() })
    let engine = Engine(record: record, services: services, root: root)
    do { _ = try await engine.run() }
    catch let error as LiveFailure {
      precondition(error.message.contains("during review"))
      precondition(!engine.recoverable && engine.report != nil)
      return
    } catch { fatalError("Unexpected error \(error)") }
    fatalError("A stale review ran a task")
  }

  static func native(_ root: URL, status: LiveLedger.Status) async throws {
    let store = LiveCheckpoint(root: root)
    var record = LiveLedger(plan, now: now)
    record.status = status
    record.steps[0].state = .dispatched
    try save(&record, at: root)
    let resumed = try Engine.recovery(at: root, now: now)
    let expected = try Engine.savedTask(at: root, now: now)
    precondition(expected.session == resumed.session && expected.revision == resumed.revision)
    try store.acquire()
    _ = try store.read()
    let original = try store.authenticatedSnapshot()
    let dir = store.folder(record.session)
    try store.journal(.init(when: now, kind: "Earlier", note: "Prior activity"), session: record.session)
    let oldReport = Data("# Prior report\n".utf8)
    try LiveFiles.write(oldReport, to: store.report(record.session))
    denied("competing writer") { try Engine.endSavedTask(expected, at: root, now: now) }
    store.closeLease()

    let result = try Engine.endSavedTask(expected, at: root, now: now + 5)
    precondition(result.historyUpdated)
    let bytes = try LiveFiles.read(dir.appending(path: "Checkpoint-1.json"))
    let report = try LiveFiles.read(result.report)
    let journal = try String(contentsOf: dir.appending(path: "events.jsonl"), encoding: .utf8)
    precondition(bytes == original && report.suffix(oldReport.count) == oldReport)
    precondition(String(decoding: report, as: UTF8.self).contains("step 1"))
    precondition(journal.contains("Earlier") && journal.contains("Ended by user"))
    let terminal = try store.read()!
    precondition(terminal.session == record.session && terminal.revision == resumed.revision + 1)
    precondition(terminal.status == .incomplete && terminal.steps[0].state == .dispatched)
    precondition(terminal.events.last?.kind == "Ended by user")
    denied("resume after ending") { try Engine.recovery(at: root, now: now + 10) }
    denied("repeated ending") { try Engine.endSavedTask(expected, at: root, now: now + 10) }
    await replayDenied(resumed, root: root)
    await replayDenied(LiveLedger(plan, now: now), root: root)
  }

  static func stale(_ root: URL) throws {
    var record = LiveLedger(plan, now: now)
    record.status = .stopped
    try save(&record, at: root)
    let expected = try Engine.savedTask(at: root, now: now)
    let first = record
    try save(&record, at: root)
    denied("newer revision") { try Engine.endSavedTask(expected, at: root, now: now) }
    record = first
    record.revision = 0
    record.steps[0].attempts += 1
    try save(&record, at: root)
    denied("different bytes with same ID and revision") { try Engine.endSavedTask(expected, at: root, now: now) }
    record = LiveLedger(plan, now: now)
    record.status = .stopped
    try save(&record, at: root)
    denied("replaced session") { try Engine.endSavedTask(expected, at: root, now: now) }
    let updated = try Engine.savedTask(at: root, now: now)
    denied("expired task") { try Engine.endSavedTask(updated, at: root, now: end) }
    let dir = LiveCheckpoint(root: root).folder(record.session)
    try LiveFiles.prepare(dir)
    try LiveFiles.write(Data([1]), to: dir.appending(path: "Checkpoint-1.json"))
    denied("overwrite another archive") { try Engine.endSavedTask(updated, at: root, now: now) }
    let preserved = try Engine.recovery(at: root, now: now)
    precondition(preserved.session == record.session && preserved.revision == 1)
    for status in [LiveLedger.Status.running, .prepared, .finished, .expired, .incomplete] {
      record.status = status
      try save(&record, at: root)
      denied(status.rawValue) { try Engine.savedTask(at: root, now: now) }
    }
    record.status = .suspended
    try save(&record, at: root)
    let latest = try Engine.savedTask(at: root, now: now)
    try LiveFiles.write(Data(#"{"tag":"AA==","payload":"AA=="}"#.utf8), to: root.appending(path: "active.json"))
    denied("bad envelope") { try Engine.endSavedTask(latest, at: root, now: now) }
  }

  static func failures(_ root: URL) throws {
    var record = LiveLedger(plan, now: now)
    record.status = .suspended
    try save(&record, at: root)
    let expected = try Engine.savedTask(at: root, now: now)
    let fm = FileManager.default
    let store = LiveCheckpoint(root: root)
    let dir = store.folder(record.session)
    try LiveFiles.prepare(dir)
    let sentinel = root.appending(path: "sentinel")
    let report = store.report(record.session)
    let original = Data("Do not modify".utf8)
    try LiveFiles.write(original, to: sentinel)
    try fm.createSymbolicLink(at: report, withDestinationURL: sentinel)
    denied("symlinked report") { try Engine.endSavedTask(expected, at: root, now: now) }
    precondition(Engine.canRecover(at: root, now: now))
    try fm.removeItem(at: report)
    // A timeline error after commit must never offer replay or prompt a retry.
    try fm.createSymbolicLink(at: dir.appending(path: "events.jsonl"), withDestinationURL: sentinel)
    let result = try Engine.endSavedTask(expected, at: root, now: now + 1)
    precondition(!result.historyUpdated && !Engine.canRecover(at: root, now: now + 1))
    let preserved = try LiveFiles.read(sentinel)
    precondition(preserved == original)
    denied("retry after terminal commit") { try Engine.endSavedTask(expected, at: root, now: now + 1) }
  }

  static func delivery(_ root: URL) throws {
    let bundle = "org.example.local", repo = "fixture/notes", ticket = "Test-12345"
    var task = plan
    task.applications = [bundle]
    task.steps = []
    task.workflow = .init(script: root.appending(path: "nonexistent.py").path, scriptHash: "x",
      inventoryHash: "x", instructions: root.appending(path: "unused").path, instructionsHash: "x",
      bundle: bundle, routes: [.init(item: repo, project: "Demo", label: "One")],
      phases: [.init(name: "test", task: "Check", weight: 1)], reportingSeconds: 5,
      template: "Unused", account: "other-\(NSUserName())", marker: "TEST")
    var foreign = LiveLedger(task, now: now)
    foreign.status = .suspended
    try save(&foreign, at: root)
    denied("different account") { try Engine.savedTask(at: root, now: now) }

    task.workflow?.account = NSUserName()
    var record = LiveLedger(task, now: now)
    record.status = .suspended
    record.queuePlan = .init(session: "fixture", start: now, end: end, repos: [repo])
    let slot = LiveQueue.Slot(session: "fixture", repo: repo, pass: 1, focus: "test", deadline: now + 100)
    var visit = LiveLedger.Visit(slot: slot, started: now)
    visit.assignment = .init(session: slot.session, repo: repo, pass: 1, focus: slot.focus,
      deadline: slot.deadline, checkout: root.appending(path: "nonexistent"), branch: "test", base: "abc", head: "abc")
    visit.delivery = .init(target: .init(bundleID: bundle, project: "Demo", ticket: ticket, marker: "TEST"),
      phaseIndex: 0, created: now, due: slot.deadline, status: .committing, promptHash: "x", correction: false)
    record.visit = visit
    record.knownTickets = [ticket]
    try save(&record, at: root)
    let expected = try Engine.savedTask(at: root, now: now)
    let result = try Engine.endSavedTask(expected, at: root, now: now + 1)
    let terminal = try LiveCheckpoint(root: root).read()!
    let report = try String(contentsOf: result.report, encoding: .utf8)
    precondition(report.contains(ticket) && report.contains("committing"))
    precondition(terminal.status == .incomplete && terminal.knownTickets == [ticket])
    precondition(terminal.visit?.delivery?.target.ticket == ticket && terminal.visit?.delivery?.status == .committing)
  }

  static func main() async throws {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: "Sidekick-Archive-\(UUID())")
    try fm.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: temp) }
    for status in [LiveLedger.Status.stopped, .suspended] {
      try await native(temp.appending(path: status.rawValue), status: status)
    }
    try stale(temp.appending(path: "stale"))
    try failures(temp.appending(path: "failures"))
    try delivery(temp.appending(path: "delivery"))
    print("Saved-task checks passed. Ownership, authenticated revisions, leases, replay, history and pending tickets verified.")
  }
}
