import Darwin
import Foundation

/// The production runtime supplies real, capability-checked adapters. Endurance
/// tests can substitute a virtual clock and an isolated conversation surface.
@MainActor struct LiveWorkServices {
  var now: () -> Date = Date.init
  var sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
  var authorized: () -> Bool
  var takingInput: (Bool) -> Void
  var progress: (String, String) -> Void
  var execute: (LiveAction, @escaping @MainActor (String?) -> Bool) async -> LiveNativeResult
  var observe: (LiveObjective.Step) async throws -> Bool
  var advise: (String, String) async throws -> (String, Int)
  var preflight: (String, [String]) async -> [String: String]
  var dispatch: (String, LiveInteraction.Target, @escaping () -> Bool, @escaping () throws -> Void) async throws -> Void
  var thread: (LiveInteraction.Target) async -> String?
  var receipt: (LiveInteraction.Target) async -> LiveInteraction.Observation
}

@MainActor final class LiveObjectiveEngine {
  let services: LiveWorkServices
  let store: LiveCheckpoint
  var record: LiveLedger
  var plan: LiveObjective { record.objective }
  var now: Date { services.now() }
  // A stale review or a competing lease may leave this instance's record
  // unrelated to the session that actually owns recovery and its report.
  var recoveryInfo: (report: URL?, recoverable: Bool) { Self.recoveryInfo(at: store.root, now: now) }
  var report: URL? { Self.lastReport(at: store.root) }
  var recoverable: Bool { Self.canRecover(at: store.root, now: now) }
  var stopped = false
  private var started = false
  private var checkpointActive = false
  private var waitingSince: Date?
  private var sampleStarted: Date?
  private var cpuStarted: Double = 0
  private var lastWall: Date?
  private var lastTick: TimeInterval?
  private var deadline: Task<Void, Never>?
  private let wake = LiveWakeLease()
  private let realTime: Bool
  private let halt: () -> Void
  private var lastReport: Date?
  private var authEnds: TimeInterval = 0

  nonisolated static var storage: URL { LiveFiles.root.appending(path: "Sessions", directoryHint: .isDirectory) }

  init(record: LiveLedger, services: LiveWorkServices, root: URL? = nil, timeout: @escaping () -> Void = {}) {
    self.record = record
    self.services = services
    store = LiveCheckpoint(root: root ?? Self.storage)
    realTime = root == nil
    halt = timeout
  }

  nonisolated static func recovery(at root: URL? = nil, now: Date = Date()) throws -> LiveLedger {
    let store = LiveCheckpoint(root: root ?? storage)
    guard let record = try store.read(), !record.status.terminal, now < record.objective.endsAt else {
      throw LiveFailure("No unexpired objective is waiting for review.")
    }
    _ = try record.objective.validated(now: now, restoring: true)
    return record
  }

  // Presentation only. Resume and End authenticate the current revision independently.
  static func recoveryInfo(at root: URL? = nil, now: @autoclosure () -> Date = Date()) -> (report: URL?, recoverable: Bool) {
    let store = LiveCheckpoint(root: root ?? storage)
    guard let saved = try? store.read() else { return (nil, false) }
    let url = store.report(saved.session)
    return (FileManager.default.fileExists(atPath: url.path) ? url : nil, !saved.status.terminal && now() < saved.objective.endsAt)
  }

  static func canRecover(at root: URL? = nil, now: Date = Date()) -> Bool { recoveryInfo(at: root, now: now).recoverable }
  static func lastReport(at root: URL? = nil) -> URL? { recoveryInfo(at: root).report }

  private static let endedByUser = "Ended by user"

  /// A button refers to one authenticated revision, never "whatever is current".
  /// Ending a task only needs its private checkpoint. It must not run a queue,
  /// inspect a checkout or depend on the continued availability of a remote app.
  struct SavedTask: Equatable {
    let session: UUID
    let revision: Int
    let title: String
    let updated: Date
    let warning: String
    private let digest: String

    fileprivate init(_ state: LiveLedger, bytes: Data, now: Date) throws {
      guard (state.status == .suspended || state.status == .stopped),
        now < state.objective.endsAt, (1..<Int.max).contains(state.revision),
        state.objective.workflow.map({ $0.account == NSUserName() }) ?? true
      else { throw LiveFailure("No paused or stopped task is available to end.") }
      session = state.session
      revision = state.revision
      title = LiveFiles.safe(state.objective.title, max: 80)
      updated = state.updated
      digest = LiveFiles.hash(bytes)
      if let delivery = state.visit?.delivery {
        warning = "Check ticket \(delivery.target.ticket) (\(delivery.status.rawValue)) before repeating any work. An external task or draft may remain."
      } else if state.visit != nil || state.queueStarted != nil || state.queuePlan != nil {
        warning = "External work may continue. Check the existing queue and checkout before starting another run."
      } else {
        let uncertain = state.steps.indices.filter {
          state.steps[$0].state == .dispatched || state.steps[$0].state == .inconclusive
        }
        warning = uncertain.isEmpty ? "Completed actions will stay in place." :
          "Check the result of step \(uncertain[0] + 1) and any other unverified steps before repeating them."
      }
    }
  }

  static func savedTask(at root: URL? = nil, now: Date = Date()) throws -> SavedTask {
    let store = LiveCheckpoint(root: root ?? storage)
    guard let state = try store.read() else { throw LiveFailure("No saved task.") }
    return try SavedTask(state, bytes: store.authenticatedSnapshot(), now: now)
  }

  /// Call synchronously after confirmation. The terminal write is the commit
  /// point. A report failure after it must never lead to a second end attempt.
  static func endSavedTask(_ expected: SavedTask, at root: URL? = nil, now: Date = Date()) throws
    -> (report: URL, historyUpdated: Bool) {
    let store = LiveCheckpoint(root: root ?? storage)
    try store.acquire()
    defer { store.closeLease() }
    guard var state = try store.read() else { throw LiveFailure("No saved task.") }
    let bytes = try store.authenticatedSnapshot()
    guard try SavedTask(state, bytes: bytes, now: now) == expected else {
      throw LiveFailure("The saved task changed. Review it again.")
    }
    let folder = store.folder(state.session)
    let archive = folder.appending(path: "Checkpoint-\(state.revision).json")
    let report = store.report(state.session)
    try LiveFiles.prepare(folder)
    let prior = FileManager.default.fileExists(atPath: report.path)
      ? try LiveFiles.read(report, limit: 2_000_000) : Data()
    if FileManager.default.fileExists(atPath: archive.path) {
      guard try LiveFiles.read(archive, limit: 2_000_000) == bytes else {
        throw LiveFailure("An archive already exists for another checkpoint.")
      }
    } else { try LiveFiles.write(bytes, to: archive) }

    // Keep every ticket, outstanding delivery and dispatched step in the ledger.
    state.status = .incomplete
    state.note(endedByUser, "Local recovery ended. " + expected.warning, now: now)
    try store.write(&state, now: now)
    let heading = "# Saved task ended\n\n\(now.formatted()) · Local recovery ended by user.\n\n" +
      expected.warning + "\n\nSaved checkpoint · \(archive.lastPathComponent)\n\n---\n\n"
    var updated = true
    do { try LiveFiles.write(Data(heading.utf8) + prior, to: report) } catch { updated = false }
    do {
      if let event = state.events.last { try store.journal(event, session: state.session) }
    } catch { updated = false }
    return (report, updated)
  }

  func run() async throws -> String {
    guard !started, services.authorized(), now < plan.endsAt else { throw LiveFailure("Approval is no longer active.") }
    started = true
    try store.acquire()
    defer { release() }
    if let prior = try store.read() {
      if prior.session == record.session {
        guard !prior.status.terminal, prior.revision == record.revision, prior.signature == record.signature else {
          throw LiveFailure("The checkpoint changed during review.")
        }
        record = prior
      } else if !prior.status.terminal && now < prior.objective.endsAt {
        throw LiveFailure("Resume or finish the other objective first.")
      } else if prior.counts[Self.endedByUser] != nil && record.created <= prior.updated {
        throw LiveFailure("A saved task ended during review. Request and approve a new task.")
      } else if record.revision != 0 {
        throw LiveFailure("The reviewed session is no longer current.")
      }
    } else if record.revision != 0 { throw LiveFailure("Missing progress. No action taken.") }
    _ = try record.checked()
    _ = try plan.validated(now: now, restoring: true)
    let seconds = plan.endsAt.timeIntervalSince(now)
    authEnds = ProcessInfo.processInfo.systemUptime + seconds
    if realTime {
      deadline = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        guard let self, !self.stopped else { return }
        self.interrupt("Time limit reached")
        self.halt()
      }
    }
    checkpointActive = true
    let recovering = record.revision > 0
    record.status = .running
    sampleStarted = now
    cpuStarted = Self.cpuSeconds
    do {
      try checkpoint(recovering ? "Recovery" : "Authorized",
                     recovering ? "Reviewed existing progress without replaying actions." : "Approved bounded objective.")
      if now < plan.startsAt {
        show("Scheduled", "Waiting for the approved start")
        try await wait(until: plan.startsAt)
      }
      try require()
      if realTime && !wake.acquire(until: plan.endsAt) { try checkpoint("Power", "Could not prevent automatic idle sleep.") }
      if let flow = plan.workflow { try await coordinate(flow) }
      else { try await runSteps() }
      guard !stopped && !Task.isCancelled else { throw CancellationError() }
      let blocked = record.counts["Blocked", default: 0]
      let unverified = record.counts["Inconclusive", default: 0]
      let unfinished = record.visit != nil || record.steps.contains { !$0.state.terminal }
      let unstarted = plan.workflow?.routes.filter { (record.targets[$0.item]?.passes ?? 0) == 0 }.count ?? 0
      if unstarted > 0 { record.counts["Unstarted"] = unstarted }
      let partial = blocked > 0 || unverified > 0 || unfinished || unstarted > 0
      record.status = now >= plan.endsAt ? .expired : partial ? .incomplete : .finished
      // Name the first step that was not verified. Later ones usually depend on it.
      let issue = record.steps.firstIndex { $0.state != .verified }.map {
        " Step \($0 + 1) · \(record.steps[$0].reason ?? "Not finished.")"
      } ?? ""
      let done = partial ? "Finished with issues.\(issue) See the Live report." : "Objective complete. Live report saved."
      try checkpoint("End", done)
      try writeReport()
      return done
    } catch {
      guard !stopped else { throw CancellationError() }
      let explanation = Self.explain(error)
      if let flow = plan.workflow, let pinned = record.queuePlan, now >= plan.cutoff,
         now.addingTimeInterval(5) < plan.endsAt, permitted, let queue = try? flow.queue?.bound(to: pinned) {
        record.remoteReport = try? await queue.report()
      }
      guard !stopped else { throw CancellationError() }
      record.status = now >= plan.endsAt ? .expired : .suspended
      try? checkpoint("Suspended", explanation)
      try? writeReport()
      throw LiveFailure(explanation)
    }
  }

  private func release() {
    deadline?.cancel()
    deadline = nil
    wake.release()
    services.takingInput(false)
    checkpointActive = false
    store.closeLease()
    stopped = true
  }

  func interrupt(_ reason: String) {
    guard !stopped else { return }
    stopped = true
    deadline?.cancel()
    wake.release()
    services.takingInput(false)
    guard checkpointActive else { return }
    record.status = now >= plan.endsAt ? .expired : reason == "Stopped" ? .stopped : .suspended
    try? checkpoint("Intervention", reason)
    try? writeReport()
    // Keep the process lease until the cancelled command has actually unwound.
  }

  func deferWork(seconds: Int) {
    guard !stopped, seconds > 0 else { return }
    record.pendingUntil = min(plan.endsAt, now.addingTimeInterval(Double(seconds)))
    do { try checkpoint("Wait", "Paused before the next action for \(seconds) seconds.") }
    catch { interrupt("Checkpoint unavailable"); halt() }
  }

  var permitted: Bool {
    !stopped && !Task.isCancelled && services.authorized() && now < plan.endsAt &&
      (!realTime || ProcessInfo.processInfo.systemUptime < authEnds)
  }

  func require() throws {
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    let wall = now
    let tick = ProcessInfo.processInfo.systemUptime
    guard wall < plan.endsAt && (!realTime || tick < authEnds) else { throw LiveFailure("The objective deadline was reached.") }
    if realTime, let lastWall, let lastTick, abs(wall.timeIntervalSince(lastWall) - (tick - lastTick)) > 10 {
      throw LiveFailure("Clock or sleep state changed. Review the remaining window.")
    }
    lastWall = wall
    lastTick = tick
    guard services.authorized() else { throw LiveFailure("Control paused. Check the approved app, macOS access and screen lock.") }
  }

  func beforeAction() async throws {
    try require()
    while let until = record.pendingUntil, now < until {
      show("Waiting", "Next action paused")
      try await wait(until: until)
    }
    record.pendingUntil = nil
    try require()
    guard now >= plan.startsAt else { throw LiveFailure("The approved start time has not arrived.") }
  }

  func wait(until target: Date) async throws {
    let deadline = min(target, plan.endsAt)
    let from = now
    guard deadline > from else { return }
    waitingSince = from
    defer {
      if let start = waitingSince { record.durations["Waiting", default: 0] += max(0, now.timeIntervalSince(start)) }
      waitingSince = nil
    }
    while now < deadline {
      try require()
      try await services.sleep(min(60, deadline.timeIntervalSince(now)))
      // A pause can win the race with the final wake, even if sleep returned normally.
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      if now < deadline && now.timeIntervalSince(lastReport ?? record.created) >= 300 { try writeReport() }
    }
  }

  func checkpoint(_ category: String, _ text: String) throws {
    guard checkpointActive else { throw LiveFailure("No active progress slot.") }
    record.note(category, text, now: now)
    try store.write(&record, now: now)
    if let event = record.events.last { try store.journal(event, session: record.session) }
    if lastReport == nil || now.timeIntervalSince(lastReport!) >= 180 { try writeReport() }
  }

  func show(_ status: String, _ details: String) {
    guard !stopped else { return }
    let seconds = max(0, Int(plan.endsAt.timeIntervalSince(now)))
    let remaining = seconds < 60 ? "\(seconds)s" : "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    services.progress(status, details + " · " + remaining + " left")
  }

  func reasoning(_ system: String, _ input: String) async throws -> String {
    try require()
    let time = now
    record.counts["Local reasoning", default: 0] += 1
    defer { record.durations["Inference", default: 0] += max(0, now.timeIntervalSince(time)) }
    let (value, peak) = try await services.advise(system, input)
    record.peakMLXMiB = max(record.peakMLXMiB, peak)
    try require()
    return value
  }

  static func explain(_ error: Error) -> String {
    if error is CancellationError { return "Live was interrupted. Review progress before resuming." }
    if let failure = error as? LiveInteractionFailure { return failure.rawValue }
    if let reason = (error as? LocalizedError)?.errorDescription { return LiveFiles.safe(reason, max: 300) }
    return "A required step could not be verified. Check the Live report before resuming."
  }

  private static var cpuSeconds: Double {
    var r = rusage()
    getrusage(RUSAGE_SELF, &r)
    return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) +
      Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1_000_000
  }

  func writeReport() throws {
    lastReport = now
    var r = rusage()
    getrusage(RUSAGE_SELF, &r)
    record.peakRSSMiB = max(record.peakRSSMiB, Double(r.ru_maxrss) / 1_048_576)
    if let start = sampleStarted {
      record.durations["Session", default: 0] += max(0, now.timeIntervalSince(start))
      sampleStarted = now
      let cpu = Self.cpuSeconds
      record.durations["Host CPU", default: 0] += max(0, cpu - cpuStarted)
      cpuStarted = cpu
    }
    let url = store.report(record.session)
    let report = LiveHandoff(record: record, now: now, waitingSince: waitingSince, report: url)
    try LiveFiles.write(Data(report.markdown().utf8), to: url)
  }
}
