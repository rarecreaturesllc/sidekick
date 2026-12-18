import Foundation
import CryptoKit
import Darwin
import Synchronization

struct LiveFailure: LocalizedError, Equatable, Sendable {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

/// A macOS privacy prompt can suspend even an O_NONBLOCK open. Keep one
/// read-only job on a dedicated serial executor, outside both the main actor
/// and Swift's cooperative pool. Never queue another read behind a stuck one.
/// No review, command or other effect belongs inside an inspection.
enum LiveFileInspection {
  static let timeout = LiveFailure("File access timed out. Respond to the macOS prompt. " + LiveFiles.access)
  static let busy = LiveFailure("A file read is still waiting for macOS. " + LiveFiles.access)
  private static let occupied = Mutex(false)
  private static let reader = Reader()

  private actor Reader {
    private let queue = DispatchSerialQueue(label: "Sidekick.Live.FileInspection", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func inspect<Value: Sendable>(_ body: @Sendable () throws -> Value) throws -> Value {
      try Task.checkCancellation()
      let value = try body()
      try Task.checkCancellation()
      return value
    }
  }

  static func read<Value: Sendable>(limit: Duration = .seconds(10),
    _ body: @escaping @Sendable () throws -> Value) async throws -> Value {
    try Task.checkCancellation()
    guard limit > .zero else { throw timeout }
    guard occupied.withLock({ active in
      guard !active else { return false }
      active = true
      return true
    }) else { throw busy }
    let request = Request<Value>()
    let deadline = ContinuousClock.now + limit
    let value = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        request.start(continuation, until: deadline, body)
      }
    } onCancel: { request.finish(.failure(CancellationError())) }
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw timeout }
    return value
  }

  /// Cancellation, the watchdog and a late kernel return can race. Exactly
  /// one takes the continuation. Only the actual reader releases the slot.
  private final class Request<Value: Sendable>: Sendable {
    private struct State: Sendable {
      var done = false
      var continuation: CheckedContinuation<Value, Error>?
      var task: Task<Void, Never>?
      var watchdog: Task<Void, Never>?
    }
    private let state = Mutex(State())

    func start(_ continuation: CheckedContinuation<Value, Error>, until deadline: ContinuousClock.Instant,
      _ body: @escaping @Sendable () throws -> Value) {
      let started = state.withLock { state in
        guard !state.done else { return false }
        state.continuation = continuation
        state.watchdog = Task.detached {
          do { try await Task.sleep(until: deadline, tolerance: .milliseconds(10), clock: .continuous) }
          catch { return }
          self.finish(.failure(timeout))
        }
        state.task = Task.detached(priority: .userInitiated) {
          let result: Result<Value, Error>
          do { result = .success(try await reader.inspect(body)) }
          catch { result = .failure(error) }
          occupied.withLock { $0 = false }
          self.finish(ContinuousClock.now < deadline ? result : .failure(timeout))
        }
        return true
      }
      if !started {
        occupied.withLock { $0 = false }
        continuation.resume(throwing: CancellationError())
      }
    }

    func finish(_ result: Result<Value, Error>) {
      let old = state.withLock { value in
        defer { value = State(done: true) }
        return value
      }
      old.watchdog?.cancel()
      old.task?.cancel()
      old.continuation?.resume(with: result)
    }
  }
}

/// Private local storage, separate from the short-lived diagnostic export.
/// Never use an objective's text as a filename or follow an artifact symlink.
enum LiveFiles {
  static let access = "Allow Sidekick in System Settings → Privacy & Security → Files and Folders, then retry."
  static let root = URL.applicationSupportDirectory.appending(path: "Sidekick/Live", directoryHint: .isDirectory)
  static let plans = root.appending(path: "Plans", directoryHint: .isDirectory)
  static func hash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  static func read(_ url: URL, limit: Int = 256_000) throws -> Data {
    guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else {
      throw LiveFailure("A local file moved or is a symbolic link.")
    }
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
      if errno == EACCES || errno == EPERM { throw LiveFailure(access) }
      throw LiveFailure("A required local file is unavailable.")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
      info.st_size <= limit, info.st_uid == getuid(),
      let data = try handle.read(upToCount: limit+1), data.count == info.st_size
    else { throw LiveFailure("A local file is empty, too large, changed, or has the wrong owner.") }
    return data
  }
  static func prepare(_ directory: URL) throws {
    let fm = FileManager.default
    if !fm.fileExists(atPath: directory.path) {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    }
    var info = stat()
    guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path,
      lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
      chmod(directory.path, 0o700) == 0 else { throw LiveFailure("Unsafe checkpoint directory.") }
    var target = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? target.setResourceValues(values)
  }
  static func write(_ data: Data, to url: URL) throws {
    let folder = url.deletingLastPathComponent()
    try prepare(folder)
    let temporary = folder.appending(path: ".\(UUID().uuidString).tmp")
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw LiveFailure("Could not create a private checkpoint.") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close(); unlink(temporary.path) }
    try file.write(contentsOf: data)
    try file.synchronize()
    guard rename(temporary.path, url.path) == 0 else { throw LiveFailure("Could not save progress.") }
  }
  static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }
  static func oneLine(_ text: String, max: Int = 180) -> String {
    String(text.prefix(max * 2).split(whereSeparator: { $0.isWhitespace || $0.isNewline })
      .joined(separator: " ").filter { !$0.isNewline && !$0.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
      }) }.prefix(max))
  }
  /// Reject hidden controls instead of changing text between review and dispatch.
  static func reviewable(_ text: String, multiline: Bool = false) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
      text.unicodeScalars.allSatisfy { scalar in
        if multiline && [9, 10, 13].contains(scalar.value) { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return false
        default: return true
        }
      }
  }
  static func safe(_ text: String, max: Int = 280) -> String {
    let line = oneLine(text, max: max)
    if line.range(of: LiveRouter.credentialNames, options: [.regularExpression, .caseInsensitive]) != nil ||
       line.range(of: #"(?i)(password|passcode|passphrase|credential|(?:token|secret|otp|pin)\s*(?:[:=]|is\b)|(?:access|auth|refresh)[_ -]?token|api[_ -]?key|bearer\s|sk-[a-z0-9_-]{12}|-----begin|private key|seed phrase|recovery code|https?://|[a-z0-9._%+-]+@[a-z0-9.-]+\.|/Users/|[A-Za-z0-9+/=_-]{48,})"#, options: .regularExpression) != nil {
      return "Details withheld. Review local evidence."
    }
    return line
  }
}

/// User data defines resource bindings, destination aliases, dates and phases.
/// There are no portfolio names, project mappings, schedules or chat providers
/// baked into the runner. A file can propose work. Only a reviewed grant runs it.
struct LiveObjective: Codable, Sendable {
  struct Step: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case action, wait, observeApp, observeFile, observeWindow, visual }
    var kind: Kind
    var text: String
    var app: String? = nil
    var seconds: Int? = nil
    var dependsOn: [Int]? = nil
    var priority: Int? = nil

    /// Recheck at each native permission callback, even after binding a window.
    /// System permission never substitutes for an exact app identity.
    func allows(_ id: String?, allowSystem: Bool) -> Bool {
      guard kind == .action else { return false }
      if let app { return id == app }
      return id == nil && allowSystem
    }

    /// A compound step has one scope. Switching apps needs a separate step.
    func accepts(_ command: LiveAction, allowSystem: Bool) -> Bool {
      guard kind == .action, command.isValid, command.descriptor.risk != .sensitive else { return false }
      switch command {
      case .project, .conversation, .newConversation, .runRecipe:
        return false // Conversation destinations require a reviewed workflow.
      case .volume, .media(.louder), .media(.quieter), .media(.mute), .media(.unmute),
        .media(.brighter), .media(.dimmer), .window(.desktop), .window(.showAllWindows):
        return allows(nil, allowSystem: allowSystem)
      default: break
      }
      guard let app, !LiveAppCatalog.protectedApps.contains(app) else { return false }
      switch command {
      case .openApp(let name):
        // Uncatalogued installed applications still need an exact ID at dispatch.
        return LiveAppCatalog.identifiers[name.lowercased()]?.contains(app) ?? true
      case .openFolder, .finder, .findFile, .revealFile:
        return app == LiveAppCatalog.finderID
      case .browser, .url, .findOnPage:
        return LiveAppCatalog.browsers.contains(app)
      case .webSearch(let query):
        return LiveAppCatalog.browsers.contains(app)
          && !LiveFiles.safe(query, max: query.count).hasPrefix("Details withheld")
      case .media:
        return allowSystem && ["music", "spotify"].contains { LiveAppCatalog.identifiers[$0]?.contains(app) == true }
      case .insert(let value):
        return !LiveFiles.safe(value, max: value.count).hasPrefix("Details withheld")
      case .window, .scroll, .edit, .focusField, .click: return true
      default: return false
      }
    }
  }
  struct Destination: Codable, Sendable {
    var item: String
    var project: String
    var label: String
  }
  struct Phase: Codable, Sendable {
    var name: String
    var task: String
    var weight: Int
  }
  struct Workflow: Codable, Sendable {
    var script: String
    var scriptHash: String
    var inventoryHash: String
    var instructions: String
    var instructionsHash: String
    var bundle: String
    var routes: [Destination]
    var phases: [Phase]
    var priorities: [String]? = nil
    /// A single independent final-phase review may fit where a full new pass cannot.
    var closingReview: String? = nil
    var reportingSeconds: Int
    var maxPasses: Int? = nil
    var template: String
    var account: String
    var marker: String
    var queue: LiveQueue? = nil

    func checkedQueue() throws -> LiveQueue {
      let fresh = try LiveQueue(script: URL(fileURLWithPath: script))
      try Task.checkCancellation()
      guard account == NSUserName(), script == fresh.script.path, fresh.scriptSHA256 == scriptHash,
        fresh.inventorySHA256 == inventoryHash, Set(fresh.repos) == Set(routes.map(\.item)),
        routes.count == fresh.repos.count,
        instructions.hasPrefix("/"), instructions == URL(fileURLWithPath: instructions).standardizedFileURL.path,
        LiveFiles.hash(try LiveFiles.read(URL(fileURLWithPath: instructions))) == instructionsHash
      else { throw LiveFailure("Queue, instructions, destinations or account changed. Review the plan again.") }
      return fresh
    }
  }
  var title: String
  var original: String
  var startsAt: Date
  var endsAt: Date
  var restrictions: [String]
  var applications: [String]
  var allowSystem: Bool
  var steps: [Step]
  var workflow: Workflow? = nil
  var repeatInterval: Int? = nil
  var userSource: String? = nil

  var cutoff: Date { endsAt.addingTimeInterval(-Double(workflow?.reportingSeconds ?? 0)) }
  var signature: String { LiveFiles.hash((try? LiveFiles.encode(self)) ?? Data()) }

  func validated(now: Date, restoring: Bool = false) throws -> Self {
    var plan = self
    guard startsAt.timeIntervalSince1970.isFinite, endsAt.timeIntervalSince1970.isFinite,
      endsAt > startsAt, endsAt > now, cutoff > startsAt, endsAt.timeIntervalSince(now) <= 366 * 86400,
      title.count <= 100, LiveFiles.reviewable(title), original.utf8.count <= 32_000,
      LiveFiles.reviewable(original, multiline: true),
      applications.count <= 64, Set(applications).count == applications.count,
      applications.allSatisfy({ $0.wholeMatch(of: #/[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+/#) != nil }),
      restrictions.count <= 32, restrictions.allSatisfy({ $0.count <= 1000 && LiveFiles.reviewable($0) })
    else { throw LiveFailure("Check the objective, application IDs, start time and deadline.") }
    if var flow = workflow {
      guard applications == [flow.bundle], !allowSystem, steps.isEmpty, repeatInterval == nil,
        !flow.phases.isEmpty, flow.phases.count <= 20, flow.phases.allSatisfy({ (1...100).contains($0.weight)
          && LiveFiles.reviewable($0.task) && $0.task.count <= 1200
          && $0.name.wholeMatch(of: #/[A-Za-z0-9_-]{1,32}/#) != nil }),
        Set(flow.phases.map(\.name)).count == flow.phases.count,
        flow.priorities.map({ (1...64).contains($0.count) && $0.allSatisfy {
          !$0.isEmpty && $0.utf8.count <= 200 && LiveFiles.reviewable($0)
        } }) ?? true,
        flow.closingReview.map({ !$0.isEmpty && $0.utf8.count <= 900 && LiveFiles.reviewable($0)
          && flow.phases.count > 1 }) ?? true,
        flow.routes.allSatisfy({ !$0.project.isEmpty && !$0.label.isEmpty &&
          $0.project == LiveFiles.oneLine($0.project, max: 120) && $0.label == LiveFiles.oneLine($0.label, max: 120) }),
        Set(flow.routes.map { ($0.project + "\u{1F}" + $0.label).lowercased() }).count == flow.routes.count,
        flow.marker.wholeMatch(of: #/[A-Z][A-Z0-9_-]{0,15}/#) != nil, (0...86_400).contains(flow.reportingSeconds),
        flow.maxPasses.map({ (1...31_622_400).contains($0) }) ?? true,
        LiveFiles.reviewable(flow.script), LiveFiles.reviewable(flow.instructions),
        !LiveAppCatalog.protectedApps.contains(flow.bundle),
        flow.template.utf16.count <= 2300, ["{ticket}", "{item}", "{checkout}", "{phase}", "{deadline}", "{task}"].allSatisfy(flow.template.contains),
        flow.template == LiveFiles.oneLine(flow.template, max: 2500),
        !LiveFiles.safe(flow.template, max: 2500).hasPrefix("Details withheld")
      else { throw LiveFailure("The workflow has invalid phases, scope or template.") }
      // No embedded script configuration may silently replace the approved paths.
      let queue = try flow.checkedQueue()
      if !restoring { flow.queue = queue }
      else {
        guard let saved = flow.queue, saved.script == queue.script, saved.repos == queue.repos,
          saved.root == queue.root, saved.inventorySHA256 == queue.inventorySHA256,
          saved.scriptSHA256 == queue.scriptSHA256 else { throw LiveFailure("The saved scope no longer matches.") }
      }
      plan.workflow = flow
    } else {
      guard (1...256).contains(steps.count), repeatInterval.map({ (5...604800).contains($0) }) ?? true
      else { throw LiveFailure("An objective needs a bounded list of steps and a valid interval.") }
      for (index, step) in steps.enumerated() {
        let dependencies = step.dependsOn ?? []
        guard step.text.count <= 3500, step.text.isEmpty && step.kind == .wait || LiveFiles.reviewable(step.text),
          step.seconds.map({ step.kind != .action && (1...31_622_400).contains($0) }) ?? true,
          dependencies.count <= index, Set(dependencies).count == dependencies.count,
          dependencies.allSatisfy({ (0..<index).contains($0) }),
          step.priority.map({ (-1000...1000).contains($0) }) ?? true,
          step.app.map({ applications.contains($0) && !LiveAppCatalog.protectedApps.contains($0) }) ?? true
        else { throw LiveFailure("Invalid step, target or dependency.") }
        switch step.kind {
        case .action:
          guard case .actions(let commands) = LiveRouter.route(step.text), !commands.isEmpty,
            commands.allSatisfy({ step.accepts($0, allowSystem: allowSystem) }) else {
            throw LiveFailure("A step needs a single approved target or individual confirmation. Edit the plan.")
          }
        case .wait:
          guard let seconds = step.seconds, (1...31_622_400).contains(seconds) else { throw LiveFailure("Invalid wait duration.") }
        case .observeFile:
          guard step.text.hasPrefix("/"), step.text.count > 1, !step.text.contains("//"),
            !step.text.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
          else { throw LiveFailure("Monitoring requires an absolute file path.") }
        case .observeApp, .observeWindow, .visual:
          guard step.app != nil, !step.text.isEmpty else { throw LiveFailure("Name the application to observe.") }
        }
      }
    }
    guard plan.review.utf8.count <= 64_000 else { throw LiveFailure("The review is too long. Split this objective.") }
    return plan
  }

  static func load(_ url: URL, now: Date) throws -> Self {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var plan = try decoder.decode(Self.self, from: LiveFiles.read(url))
    try Task.checkCancellation()
    plan.userSource = url.path
    return try plan.validated(now: now)
  }

  static func named(_ name: String) throws -> URL {
    let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard key.wholeMatch(of: #/[\p{L}0-9][\p{L}0-9 _-]{0,79}/#) != nil else {
      throw LiveFailure("Use a local objective name without paths.")
    }
    return LiveFiles.plans.appending(path: key + ".json")
  }

  var review: String {
    let fmt = DateFormatter()
    fmt.setLocalizedDateFormatFromTemplate("yMMMdjmmssz")
    var lines = [title, original,
      "\(fmt.string(from: startsAt)) → \(fmt.string(from: endsAt))",
      "Allowed apps: " + applications.joined(separator: ", ")]
    if allowSystem { lines.append("Includes the system controls listed below.") }
    if let cadence = repeatInterval { lines.append("Repeat after each pass, at least \(cadence)s apart.") }
    if let flow = workflow {
      lines += ["Stop new assignments by \(fmt.string(from: cutoff)).",
        "Run local queue commands with /usr/bin/python3 -I: check, start, context, next, begin, finish and report.",
        flow.script, "Pinned SHA-256: \(flow.scriptHash)", "Inventory SHA-256: \(flow.inventoryHash)",
        "Read \(flow.instructions).", "Instructions SHA-256: \(flow.instructionsHash)",
        "Send bounded instructions to these destinations using the external app. Work stays local. Prompts go to the selected service."]
      lines += flow.routes.map { "\($0.item) → \($0.project) · \($0.label)" }
      if let priorities = flow.priorities {
        lines.append("Pass priorities in order, retaining the last one for later passes.")
        lines += priorities.enumerated().map { "\($0.offset + 1). \($0.element)" }
      }
      if let task = flow.closingReview {
        lines += ["For short slots after two passes, one final read-only review per item.", task,
                  "Watch completed checkpoints for late changes through the work cutoff and verify the local handoff."]
      }
      if let limit = flow.maxPasses { lines.append("At most \(limit) passes.") }
      lines += flow.phases.map { "\($0.name) · weight \($0.weight) · \($0.task)" }
      lines += ["Message template", flow.template, "Sidekick adds the ticket, evidence requirements, reviewed restrictions and stop time."]
    } else {
      for (index, item) in steps.enumerated() {
        let app = item.app.map { " [\($0)]" } ?? ""
        let duration = item.seconds.map { " · \($0)s" } ?? ""
        let priority = item.priority.map { " · priority \($0)" } ?? ""
        let dependencies = (item.dependsOn ?? []).map {
          steps.indices.contains($0) ? String($0 + 1) : "invalid"
        }.joined(separator: ", ")
        let after = dependencies.isEmpty ? "" : " · after \(dependencies)"
        lines.append("\(index + 1). \(item.kind.rawValue)\(app)\(duration)\(priority)\(after) · \(item.text)")
      }
    }
    lines += restrictions + ["Keep this Mac awake during authorized work. Lock or sleep pauses control. Press Escape twice to stop. No automatic restart."]
    return lines.joined(separator: "\n\n")
  }
}

/// Exact user-authored selectors only. A command embedded in quoted content,
/// a prior answer or a web page cannot select an objective or expand a grant.
enum LiveObjectiveRequest: Equatable {
  case named(String), file(URL), check(String), probe(String), recovery, report
  case timed(String, TimeInterval), until(String, Date), plan(String)
  static func parse(_ raw: String, now: Date = Date()) -> Self? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.utf8.count <= 32_000 else { return nil }
    // The common command path does not need to evaluate objective patterns.
    let lower = text.lowercased()
    guard lower.hasPrefix("run ") || lower.hasPrefix("start ") || lower.hasPrefix("check ") ||
          lower.hasPrefix("preflight ") || lower.hasPrefix("test ") || lower.hasPrefix("resume ") ||
          lower.hasPrefix("show ") || lower.hasPrefix("recover ") || lower.hasPrefix("follow ") ||
          lower.hasPrefix("work ") || lower.hasPrefix("monitor ") || lower.hasPrefix("for ") ||
          lower.hasPrefix("until ") || lower.hasPrefix("objective") || lower.hasPrefix("plan") ||
          lower.hasPrefix("complete this ") else { return nil }
    if ["resume objective", "resume my objective", "recover objective"].contains(lower) { return .recovery }
    if ["show live report", "show objective report"].contains(lower) { return .report }
    if let m = text.wholeMatch(of: #/(?i)(run|start|check|preflight|test) (?:the )?(?:live )?(?:objective|plan|workflow) ([“"]?)([\p{L}0-9][\p{L}0-9 _-]{0,79})([”"]?)[.!]?/#) {
      guard ["", "\"\"", "“”"].contains(String(m.2) + String(m.4)) else { return nil }
      let name = String(m.3)
      switch m.1.lowercased() {
      case "check", "preflight": return .check(name)
      case "test": return .probe(name)
      default: return .named(name)
      }
    }
    if let m = text.wholeMatch(of: #/(?i)(?:run|start|follow) (?:the )?(?:live )?(?:objective|plan|workflow) (?:in|from) ([“"]?)(/[^“”"]+\.json)([”"]?)[.]?/#) {
      let path = String(m.2)
      guard ["", "\"\"", "“”"].contains(String(m.1) + String(m.3)), LiveFiles.reviewable(path),
        !path.contains("//"), !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
      else { return nil }
      return .file(URL(fileURLWithPath: path, isDirectory: false))
    }
    if let m = text.wholeMatch(of: #/(?is)(?:work |run |monitor )?for (?:the next )?([0-9]{1,5}) (seconds?|minutes?|hours?|days?)[,:. ]+(.+)/#),
       let n = Int(m.1), n > 0 {
      let factor = ["s": 1, "m": 60, "h": 3600, "d": 86400][String(m.2.prefix(1)).lowercased()] ?? 1
      guard n * factor <= 366 * 86400 else { return nil }
      return .timed(String(m.3), Double(n * factor))
    }
    if let m = text.wholeMatch(of: #/(?is)(?:work |run |monitor )?until (\d{1,2})(?::(\d{2}))?\s*(am|pm)?(?:[,. ]+|:\s+)(.+)/#),
       var hour = Int(m.1), let minute = Int(m.2 ?? "00"), minute < 60, hour < 24 {
      if let suffix = m.3 {
        guard (1...12).contains(hour) else { return nil }
        hour = hour % 12 + (suffix.lowercased() == "pm" ? 12 : 0)
      }
      if let end = Calendar.current.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime) {
        return .until(String(m.4), end)
      }
    }
    if let m = text.wholeMatch(of: #/(?is)(?:objective|plan|work autonomously|run this objective|complete this objective)\s*:\s*(.+)/#) { return .plan(String(m.1)) }
    return nil
  }
}
