import CryptoKit
import Darwin
import Foundation

/// Intent is persisted *before* a side effect. After interruption, a dispatched
/// step can only be observed or marked inconclusive. It is never replayed.
struct LiveLedger: Codable, Sendable {
  enum Status: String, Codable {
    case prepared, running, suspended, stopped, expired, finished, incomplete
    var terminal: Bool { self == .expired || self == .finished || self == .incomplete }
  }
  enum StepState: String, Codable {
    case pending, waiting, dispatched, verified, inconclusive, blocked
    var terminal: Bool { self == .verified || self == .inconclusive || self == .blocked }
  }
  struct Event: Codable, Sendable {
    let when: Date
    let kind: String
    let note: String
  }
  struct Progress: Codable, Sendable {
    var state: StepState = .pending
    var command = 0
    var due: Date?
    var reason: String?
    var attempts = 0
  }
  struct TargetState: Codable, Sendable {
    var thread: String?
    var previousTicket: String?
    /// Full revision corroborated by the last pass's test evidence.
    var verifiedHead: String?
    var passes = 0
    var lastStatus = ""
    var summary = ""
    var tests = ""
    var risks = ""
    var gap = false
    var closingReview: Int?
  }
  struct Delivery: Codable, Sendable {
    enum Status: String, Codable { case preparing, committing, submitted, observed }
    var target: LiveInteraction.Target
    var phaseIndex: Int
    var created: Date
    var due: Date
    var status: Status
    var promptHash: String
    var correction: Bool
    var lastObserved: Date?
    var terminalBlocked: Bool?
  }
  struct Visit: Codable, Sendable {
    var slot: LiveQueue.Slot
    var assignment: LiveQueue.Assignment?
    var started: Date
    var phaseIndex = 0
    var closingReview: Bool?
    var nextAction: String?
    var delivery: Delivery?
    var phaseEvidence: [String] = []
    var summaries: [String] = []
    var tests: [String] = []
    var risks: [String] = []
    var needsRetest = false
    var verified = false
    var verifiedHead: String?
    var corrected = Set<Int>()
    var failed: String?
    var finalizing: LiveQueue.Status?
  }

  let schema: Int
  let session: UUID
  let objective: LiveObjective
  let signature: String
  let created: Date
  var updated: Date
  var revision = 0
  var status: Status = .prepared
  var summary = ""
  var pendingUntil: Date?
  var nextCycle: Date?
  var currentStep: Int?
  var steps: [Progress]
  var cycle = 1
  var queuePlan: LiveQueue.Plan?
  var queueStarted: Date?
  var visit: Visit?
  var targets: [String: TargetState] = [:]
  var audits: [String: String]?
  var skipped: [String: String] = [:]
  var knownTickets: [String] = []
  var events: [Event] = []
  var incidents: [Event] = []
  var counts: [String: Int] = [:]
  var durations: [String: Double] = [:]
  var peakRSSMiB: Double = 0
  var peakMLXMiB = 0
  var remoteReport: URL?
  var observedEvidence = Set<String>()
  var strategy: String?

  init(_ objective: LiveObjective, now: Date) {
    schema = 1
    session = UUID()
    self.objective = objective
    signature = objective.signature
    created = now
    updated = now
    steps = Array(repeating: Progress(), count: objective.steps.count)
  }

  mutating func note(_ kind: String, _ note: String, now: Date) {
    let safe = LiveFiles.safe(note, max: 400)
    events.append(.init(when: now, kind: kind, note: safe))
    if ["Blocked","Inconclusive","Intervention","Suspended","Recovery","Retry","Missed receipt","Navigation","Insertion failure"].contains(kind), let event = events.last {
      incidents.append(event)
      if incidents.count > 48 { incidents.removeFirst() }
    }
    if events.count > 140 { events.removeFirst(events.count - 140) }
    counts[kind, default: 0] += 1
    summary = safe
  }

  /// Preview exactly the same dependency and priority decision that execution
  /// will commit. Dependencies must precede their consumers, so a single pass
  /// can propagate failures without modifying the checkpoint during review.
  func stepSelection() throws -> (blocked: [Int], next: Int?) {
    guard steps.count == objective.steps.count else { throw LiveFailure("Missing step progress.") }
    var states = steps.map(\.state)
    var blocked = [Int]()
    var next: Int?
    for index in states.indices where !states[index].terminal {
      let step = objective.steps[index]
      let deps = step.dependsOn ?? []
      guard deps.allSatisfy({ (0..<index).contains($0) }) else { throw LiveFailure("Invalid step dependency.") }
      if deps.contains(where: { states[$0].terminal && states[$0] != .verified }) {
        states[index] = .blocked
        blocked.append(index)
      } else if deps.allSatisfy({ states[$0] == .verified }) {
        if let current = next, (objective.steps[current].priority ?? 0) >= (step.priority ?? 0) { continue }
        next = index
      }
    }
    return (blocked, next)
  }

  func approvedCommands(at index: Int) throws -> [LiveAction] {
    guard steps.indices.contains(index), objective.steps.indices.contains(index) else {
      throw LiveFailure("Missing action progress.")
    }
    let step = objective.steps[index]
    guard step.kind == .action, steps[index].state == .pending || steps[index].state == .dispatched,
      step.app.map(objective.applications.contains) ?? objective.allowSystem,
      case .actions(let commands) = LiveRouter.route(step.text), !commands.isEmpty,
      commands.allSatisfy({ step.accepts($0, allowSystem: objective.allowSystem) }),
      (0...commands.count).contains(steps[index].command)
    else { throw LiveFailure("An approved action changed. Review the plan.") }
    return commands
  }

  /// Only an immediately executable action may require restoring a window.
  /// The last verified command might already have advanced the cursor to
  /// the end of a compound step, even if its final checkpoint is still due.
  func initialAction(at now: Date) throws -> (index: Int, app: String?, action: LiveAction)? {
    guard !status.terminal, objective.workflow == nil, now >= objective.startsAt, now < objective.endsAt,
      nextCycle == nil, pendingUntil.map({ $0 <= now }) ?? true else { return nil }
    var preview = self
    while let index = try preview.stepSelection().next {
      guard steps[index].state == .pending, objective.steps[index].kind == .action else { return nil }
      let commands = try approvedCommands(at: index)
      let cursor = steps[index].command
      if commands.indices.contains(cursor) { return (index, objective.steps[index].app, commands[cursor]) }
      // The cursor advances only after verification. Preview the following
      // dependency without writing progress or skipping an uncertain dispatch.
      preview.steps[index].state = .verified
    }
    return nil
  }

  func checked() throws -> Self {
    guard schema == 1, objective.signature == signature, steps.count == objective.steps.count,
          events.count <= 140, revision >= 0, cycle > 0,
          currentStep.map({ steps.indices.contains($0) }) ?? true,
          steps.allSatisfy({ $0.command >= 0 && $0.command <= 32 && $0.attempts >= 0 }),
          Set(knownTickets).count == knownTickets.count else { throw LiveFailure("Invalid progress checkpoint.") }
    if let flow = objective.workflow {
      let ids = Set(flow.routes.map(\.item))
      guard Set(targets.keys).isSubset(of: ids), Set(skipped.keys).isSubset(of: ids) else {
        throw LiveFailure("A destination is outside the approved objective.")
      }
      if let plan = queuePlan {
        guard plan.start >= objective.startsAt, plan.start < objective.cutoff, abs(plan.end.timeIntervalSince(objective.endsAt)) < 0.01, Set(plan.repos) == ids
        else { throw LiveFailure("The queue session changed.") }
      }
      if let visit {
        guard let plan = queuePlan, visit.slot.session == plan.session,
          let destination = flow.routes.first(where: { $0.item == visit.slot.repo }),
          visit.phaseIndex >= 0, visit.phaseIndex <= flow.phases.count,
          visit.closingReview != true || (flow.closingReview != nil && visit.slot.pass > 2 &&
            visit.phaseIndex >= flow.phases.count - 1),
          visit.slot.deadline <= plan.end, visit.slot.pass > 0 else { throw LiveFailure("Invalid active assignment.") }
        if let work = visit.assignment {
          guard work.repo == visit.slot.repo, work.session == plan.session, work.pass == visit.slot.pass,
            work.deadline <= plan.end else { throw LiveFailure("The current workspace changed.") }
        }
        if let delivery = visit.delivery {
          guard delivery.target.bundleID == flow.bundle, delivery.target.project == destination.project,
            delivery.target.marker == flow.marker, delivery.phaseIndex == visit.phaseIndex,
            flow.phases.indices.contains(delivery.phaseIndex), delivery.due <= plan.end,
            knownTickets.contains(delivery.target.ticket), visit.assignment != nil
          else { throw LiveFailure("Invalid pending delivery in checkpoint.") }
        }
      }
    } else if visit != nil || queuePlan != nil { throw LiveFailure("Unexpected queue in checkpoint.") }
    return self
  }
}

/// One process holds the lease. An authenticated envelope detects torn or edited
/// records. This is not a security boundary against other code running as the
/// owner. A checkpoint never constitutes renewed consent.
final class LiveCheckpoint {
  let root: URL
  private var file: URL { root.appending(path: "active.json") }
  private var keyFile: URL { root.appending(path: "integrity.key") }
  private var lockFD: Int32 = -1
  private var key: SymmetricKey?
  private var digest: String?
  private var eventsFlushed = 0
  private struct Envelope: Codable {
    var payload: Data
    var tag: Data
  }
  init(root: URL) { self.root = root }
  deinit { closeLease() }
  func closeLease() {
    if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    key = nil
  }
  func acquire() throws {
    guard lockFD == -1 else { return }
    try LiveFiles.prepare(root)
    let fd = open(root.appending(path: "operator.lock").path,
                  O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
    var info = stat()
    guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
          flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      if fd >= 0 { close(fd) }
      throw LiveFailure("Another Live objective owns this session.")
    }
    lockFD = fd
    do {
      if !FileManager.default.fileExists(atPath: keyFile.path) {
        guard !FileManager.default.fileExists(atPath: file.path) else { throw LiveFailure("Missing checkpoint integrity key.") }
        let key = SymmetricKey(size: .bits256)
        try LiveFiles.write(key.withUnsafeBytes { Data($0) }, to: keyFile)
      }
      key = try existingKey()
    } catch { closeLease(); throw error }
  }

  private func existingKey() throws -> SymmetricKey {
    let bytes = try LiveFiles.read(keyFile, limit: 32)
    guard bytes.count == 32 else { throw LiveFailure("Invalid checkpoint integrity key.") }
    return SymmetricKey(data: bytes)
  }

  func read() throws -> LiveLedger? {
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    let data = try LiveFiles.read(file, limit: 2_000_000)
    let envelope = try JSONDecoder().decode(Envelope.self, from: data)
    guard HMAC<SHA256>.isValidAuthenticationCode(envelope.tag, authenticating: envelope.payload,
        using: try existingKey()) else { throw LiveFailure("Progress is damaged or changed. No action taken.") }
    let state = try JSONDecoder().decode(LiveLedger.self, from: envelope.payload).checked()
    digest = LiveFiles.hash(data)
    return state
  }

  /// Preserve the exact authenticated envelope. Reading an arbitrary file or
  /// re-encoding a stale in-memory record cannot establish its identity.
  func authenticatedSnapshot() throws -> Data {
    guard let digest else { throw LiveFailure("No authenticated checkpoint.") }
    let bytes = try LiveFiles.read(file, limit: 2_000_000)
    guard LiveFiles.hash(bytes) == digest else { throw LiveFailure("Progress changed outside this session.") }
    return bytes
  }

  func write(_ record: inout LiveLedger, now: Date) throws {
    guard lockFD >= 0, let key else { throw LiveFailure("A checkpoint lock is required.") }
    if digest != nil {
      _ = try authenticatedSnapshot()
    } else if FileManager.default.fileExists(atPath: file.path) {
      throw LiveFailure("An existing objective needs review.")
    }
    record.revision += 1
    record.updated = now
    let payload = try LiveFiles.encode(record)
    let envelope = Envelope(payload: payload, tag: Data(HMAC<SHA256>.authenticationCode(for: payload, using: key)))
    let data = try LiveFiles.encode(envelope)
    guard data.count <= 2_000_000 else { throw LiveFailure("Checkpoint reached its storage limit. Progress preserved.") }
    try LiveFiles.write(data, to: file)
    digest = LiveFiles.hash(data)
  }

  func folder(_ session: UUID) -> URL { root.appending(path: session.uuidString, directoryHint: .isDirectory) }
  func report(_ session: UUID) -> URL { folder(session).appending(path: "Report.md") }
  func journal(_ event: LiveLedger.Event, session: UUID) throws {
    let directory = folder(session)
    if eventsFlushed == 0 { try LiveFiles.prepare(directory) }
    let url = directory.appending(path: "events.jsonl")
    let fd = open(url.path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_APPEND | O_NONBLOCK, 0o600)
    guard fd >= 0 else { throw LiveFailure("Could not record progress.") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
          info.st_mode & S_IFMT == S_IFREG else { throw LiveFailure("Unsafe log file.") }
    guard info.st_size < 16_000_000 else { return }
    try handle.write(contentsOf: LiveFiles.encode(event) + Data([10]))
    eventsFlushed += 1
  }
}
