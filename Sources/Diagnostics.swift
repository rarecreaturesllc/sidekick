import Combine
import Darwin
import Foundation

struct DiagnosticEvent: Codable, Equatable, Sendable {
  let date: Date
  let stage: String
  let detail: String
  let suspected: Bool
}

struct DiagnosticRecord: Codable, Identifiable, Equatable, Sendable {
  let id: UUID
  let mode: String
  let started: Date
  var outcome = "In progress"
  var flagged = false
  var suspected = false
  var category = ""
  var note = ""
  var events: [DiagnosticEvent] = []

  mutating func append(_ event: DiagnosticEvent) {
    // Preserve initial context and recent activity even in a runaway retry loop.
    let limit = 512, keepFirst = 32
    let excess = events.count + 1 - limit
    if excess > 0 { events.removeSubrange(keepFirst..<(keepFirst + excess)) }
    events.append(event)
  }
}

@MainActor final class Diagnostics: ObservableObject {
  static let shared = Diagnostics()
  /// Aggregate counters and timing percentiles only. Computed on export.
  static var liveMetrics: (() -> String)?
  @Published private(set) var records: [DiagnosticRecord] = []
  @Published private(set) var lastError: String?
  @Published var enabled: Bool {
    didSet {
      defaults.set(enabled, forKey: "diagnosticsEnabled")
      if !enabled {
        closeOpen("Logging paused", suspect: false)
        flush()
      }
    }
  }
  @Published var includeText: Bool {
    didSet { defaults.set(includeText, forKey: "diagnosticsIncludeText") }
  }
  private let defaults: UserDefaults
  private let directory: URL
  private var running = false
  // Hands-free mode can start listening again before the user reports the result.
  private var waitingForSpeech: UUID?
  func autoResumed(_ id: UUID) {
    waitingForSpeech = id
  }
  func receivedSpeech(_ id: UUID) {
    if waitingForSpeech == id { waitingForSpeech = nil }
  }
  private var timer: Timer?
  private var nextExpiry: Date?
  private var pending: Set<UUID> = []
  private var batch: Task<Void, Never>?
  private var now: () -> Date = Date.init
  private static let lifetime: TimeInterval = 86400

  init(
    directory: URL = URL.applicationSupportDirectory.appending(path: "Sidekick/Diagnostics"),
    defaults: UserDefaults = .standard
  ) {
    self.directory = directory
    self.defaults = defaults
    enabled = defaults.object(forKey: "diagnosticsEnabled") as? Bool ?? true
    includeText = defaults.bool(forKey: "diagnosticsIncludeText")
  }

  func start() {
    guard !running else { return }
    running = true
    do {
      try prepareDirectory()
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .millisecondsSince1970
      var loaded: [DiagnosticRecord] = []
      for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      where url.pathExtension == "json" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil {
        do {
          let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
          guard info.isRegularFile == true, info.isSymbolicLink != true else { continue }
          let record = try decoder.decode(DiagnosticRecord.self, from: Data(contentsOf: url))
          guard url.lastPathComponent == file(record.id).lastPathComponent else { continue }
          loaded.append(record)
        } catch { lastError = "Some diagnostic records couldn’t be read." }
      }
      records = loaded.sorted { $0.started > $1.started }
      expire()
      closeOpen("Interrupted before completion", suspect: true)
    } catch { lastError = "Couldn’t open the diagnostics folder." }
  }

  func shutdown() {
    closeOpen("Exited during task", suspect: false)
    flush()
    timer?.invalidate()
    nextExpiry = nil
    running = false
  }

  private func closeOpen(_ outcome: String, suspect: Bool) {
    for var record in records where record.outcome == "In progress" {
      record.outcome = outcome
      record.suspected = record.suspected || suspect
      if suspect {
        record.append(DiagnosticEvent(date: now(), stage: "Recovery",
          detail: "Task unfinished on relaunch. Possible crash or forced quit.", suspected: true))
      }
      save(record)
    }
  }

  @discardableResult func begin(_ mode: String) -> UUID {
    let id = UUID()
    guard running, enabled else { return id }
    expireIfDue()
    var record = DiagnosticRecord(id: id, mode: Self.clean(mode), started: now())
    if let resident = Self.memory() { record.append(resident) }
    save(record)
    schedule()
    return id
  }

  func event(_ stage: String, _ detail: String = "", id: UUID? = nil, suspected: Bool = false) {
    guard running, enabled else { return }
    if !includeText && ["Spoken request", "Typed request", "Dictation"].contains(stage) { return }
    expireIfDue()
    let target = id ?? records.first?.id
    var record: DiagnosticRecord
    if let target {
      guard let existing = records.first(where: { $0.id == target }) else { return }
      record = existing
    } else {
      record = DiagnosticRecord(id: UUID(), mode: "System", started: now(), outcome: "Recorded")
    }
    record.suspected = record.suspected || suspected
    record.append(DiagnosticEvent(date: now(), stage: Self.clean(stage),
      detail: Self.clean(detail), suspected: suspected))
    save(record, coalesce: target != nil && !suspected && !record.flagged)
    if target == nil { schedule() }
  }

  func finish(_ id: UUID, _ outcome: String) {
    guard running, enabled, var record = records.first(where: { $0.id == id }) else { return }
    if let resident = Self.memory() { record.append(resident) }
    record.outcome = Self.clean(outcome)
    save(record)
  }

  @discardableResult func flag(_ id: UUID? = nil) -> UUID {
    expire()
    lastError = nil
    var latest = records.first
    if let waitingForSpeech, latest?.id == waitingForSpeech, latest?.outcome == "In progress",
       let previous = records.dropFirst().first(where: { $0.mode == "Live" }) {
      latest = previous
    }
    let target = id ?? latest?.id ?? UUID()
    var record = records.first(where: { $0.id == target })
      ?? DiagnosticRecord(id: target, mode: "Manual report", started: now(), outcome: "Reported")
    record.flagged = true
    record.append(DiagnosticEvent(date: now(), stage: "Flagged", detail: "", suspected: false))
    save(record)
    schedule()
    return target
  }

  func feedback(_ id: UUID, category: String, note: String) {
    guard var record = records.first(where: { $0.id == id }) else { return }
    record.flagged = true
    record.category = Self.clean(category)
    record.note = Self.clean(note)
    save(record)
    schedule()
  }

  func delete(_ id: UUID) {
    remove([id])
    schedule()
  }

  func clear() {
    remove(Set(records.map(\.id)))
    schedule()
  }

  private func expireIfDue() {
    if let nextExpiry, nextExpiry <= now() { expire() }
  }

  private func expire() {
    let cutoff = now().addingTimeInterval(-Self.lifetime)
    let expired = Set(records.filter { !$0.flagged && $0.started <= cutoff }.map(\.id))
    if !expired.isEmpty { remove(expired) }
    schedule()
  }

  private func schedule() {
    let due = records.last(where: { !$0.flagged })?.started.addingTimeInterval(Self.lifetime)
    if due == nextExpiry, timer?.isValid == true { return }
    timer?.invalidate()
    nextExpiry = due
    guard running, let due else { return }
    let timer = Timer(fire: max(Date().addingTimeInterval(1), due), interval: 0, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.expire() }
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  private func prepareDirectory() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
      throw CocoaError(.fileWriteNoPermission)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    var location = directory
    var flags = URLResourceValues()
    flags.isExcludedFromBackup = true
    try? location.setResourceValues(flags)
  }

  private func file(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".json") }

  // Begin, suspected failures, flags, feedback and completion persist immediately.
  // Ordinary progress updates the UI immediately and uses one bounded write window,
  // never a debounce that could be postponed indefinitely by continuous activity.
  private func save(_ record: DiagnosticRecord, coalesce: Bool = false) {
    if let index = records.firstIndex(where: { $0.id == record.id }) {
      records[index] = record
    } else {
      records.insert(record, at: 0)
    }
    if coalesce {
      pending.insert(record.id)
      if batch == nil {
        batch = Task { [weak self] in
          try? await Task.sleep(for: .milliseconds(200))
          guard !Task.isCancelled else { return }
          self?.flush()
        }
      }
    } else {
      pending.remove(record.id)
      persist(record)
    }
  }

  private func flush() {
    batch?.cancel()
    batch = nil
    guard !pending.isEmpty else { return }
    // Resolve current records here. An old snapshot can never recreate a deleted
    // task, undo a flag or overwrite a completion recorded in the meantime.
    for record in records where pending.contains(record.id) { persist(record) }
    pending.removeAll(keepingCapacity: true)
  }

  private func persist(_ record: DiagnosticRecord) {
    do {
      guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
        throw CocoaError(.fileWriteNoPermission)
      }
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .millisecondsSince1970
      try encoder.encode(record).write(to: file(record.id), options: .atomic)
    } catch { lastError = "Couldn’t save diagnostics. New reports may only be in memory." }
  }

  private func remove(_ ids: Set<UUID>) {
    guard !ids.isEmpty else { return }
    guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
      lastError = "Couldn’t access the diagnostics folder."
      return
    }
    var removed = Set<UUID>()
    for id in ids {
      if unlink(file(id).path) == 0 || errno == ENOENT { removed.insert(id) }
      else { lastError = "Couldn’t delete one or more diagnostic records." }
    }
    records.removeAll { removed.contains($0.id) }
    pending.subtract(removed)
  }

  // Defense in depth for explicitly shared feedback and request text.
  // Callers must only send structured, allow-listed metadata to event().
  private static let redactions = [
    #"(?is)(?:\#(LiveRouter.credentialNames)|\b(?:token|authorization|bearer|pin)\b).*"#,
    #"(?i)\b(?:sk-|gh[pousr]_|github_pat_|hf_|xox[bpars]-)[A-Za-z0-9._-]+"#,
    #"(?i)\b[a-z]+://\S+|(?:~|/(?:Users|Volumes|private|tmp))/\S+|[\w.+-]+@[\w.-]+"#,
    #"(?:\d[ -]?){6,}|[A-Za-z0-9+/=_-]{48,}"#
  ].map { try! NSRegularExpression(pattern: $0) }

  private static func clean(_ text: String, limit: Int = 1024) -> String {
    guard !text.isEmpty else { return "" }
    var result = text.utf8.count <= limit ? text : String(String(decoding: text.utf8.prefix(limit * 4), as: UTF8.self).prefix(limit))
    for pattern in redactions {
      result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
        withTemplate: "[redacted]")
    }
    return result
  }

  func export(to url: URL) async throws {
    expire()
    flush()
    let snapshot = records
    let metrics = enabled ? Self.liveMetrics.map { Self.clean($0(), limit: 4096) } : nil
    try await Task.detached(priority: .userInitiated) {
      try Self.archive(snapshot, liveMetrics: metrics, to: url)
    }.value
  }

  private struct Report: Encodable {
    let exported = Date()
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let macOS = ProcessInfo.processInfo.operatingSystemVersionString
    let model = Diagnostics.hardwareModel()
    let memoryBytes = ProcessInfo.processInfo.physicalMemory
    let liveMetrics: String?
    let records: [DiagnosticRecord]
  }

  private nonisolated static func hardwareModel() -> String {
    var bytes = [CChar](repeating: 0, count: 256)
    var size = bytes.count
    guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "Unknown" }
    return String(cString: bytes)
  }

  private static func memory() -> DiagnosticEvent? {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
      }
    }
    guard status == KERN_SUCCESS else { return nil }
    return DiagnosticEvent(date: Date(), stage: "Sidekick memory",
      detail: "\(info.resident_size / 1_048_576) MiB resident", suspected: false)
  }

  // Export a snapshot only. Never traverse the live logs directory or include other files.
  private nonisolated static func archive(_ records: [DiagnosticRecord], liveMetrics: String?, to url: URL) throws {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: temp) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    let source = temp.appending(path: "Sidekick-Diagnostics.json")
    try encoder.encode(Report(liveMetrics: liveMetrics, records: records)).write(to: source)
    let zip = temp.appending(path: "report.zip")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    process.arguments = ["-q", "-X", "-j", zip.path, source.path]
    process.environment = [:]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    try Data(contentsOf: zip).write(to: url, options: .atomic)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
}

extension Diagnostics {
  static func check() async throws {
    for label in ["private keys", "recovery phrase", "API_KEYS", "secrets", "bank PIN", "passwords"] {
      precondition(!clean("Feedback \(label):\nSyntheticMarker").contains("SyntheticMarker"))
    }
    let name = UUID().uuidString
    let dir = URL.temporaryDirectory.appending(path: name)
    let defaults = UserDefaults(suiteName: name)!
    defer {
      defaults.removePersistentDomain(forName: name)
      try? FileManager.default.removeItem(at: dir)
    }
    let log = Diagnostics(directory: dir, defaults: defaults)
    log.start()
    precondition(log.enabled && !log.includeText)
    let progress = log.begin("Live")
    log.event("Spoken request", "Should never persist", id: progress)
    log.event("Typed request", "Should never persist", id: progress)
    log.event("Dictation", "Should never persist", id: progress)
    precondition(!log.records[0].events.contains { $0.detail.contains("Should never persist") })
    for i in 0..<520 { log.event("Progress", "Step \(i)", id: progress) }
    precondition(log.pending == [progress] && log.records[0].events.count == 512)
    precondition(log.records[0].events.contains { $0.detail == "Step 0" })
    await log.batch?.value
    let persisted = try String(contentsOf: log.file(progress), encoding: .utf8)
    precondition(log.pending.isEmpty && persisted.contains("Step 519"))
    log.event("Progress", "Transient step", id: progress)
    log.event("Blocked", "password:\nDoNotRetain", id: progress, suspected: true)
    let failure = try String(contentsOf: log.file(progress), encoding: .utf8)
    precondition(log.pending.isEmpty && failure.contains("Transient step") && !failure.contains("DoNotRetain"))
    log.event("Progress", id: progress)
    log.delete(progress)
    log.flush()
    precondition(!FileManager.default.fileExists(atPath: log.file(progress).path))
    let expired = log.begin("Dictation")
    log.finish(expired, "Inserted")
    let pinned = log.begin("Live")
    log.event("Retry", "https://private.example password secret", id: pinned, suspected: true)
    log.finish(pinned, "Done")
    let listening = log.begin("Live")
    log.autoResumed(listening)
    precondition(log.flag() == pinned)
    log.receivedSpeech(listening)
    precondition(log.flag() == listening)
    log.delete(listening)
    let flagged = log.flag()
    precondition(flagged == pinned)
    log.feedback(flagged, category: "Wrong result", note: "Wrong station")
    precondition(log.records.first?.suspected == true)
    precondition(!log.records[0].events.contains { $0.detail.contains("secret") || $0.detail.contains("private.example") })
    log.now = { Date().addingTimeInterval(86401) }
    log.expire()
    precondition(log.records.map(\.id) == [pinned])
    precondition(!FileManager.default.fileExists(atPath: log.file(expired).path))
    log.now = Date.init
    log.enabled = false
    log.begin("Ignored")
    log.event("Ignored")
    precondition(log.records.count == 1 && log.records.first?.events.last?.stage == "Flagged")
    log.enabled = true
    let incomplete = log.begin("Live")
    let recovered = Diagnostics(directory: dir, defaults: defaults)
    recovered.start()
    precondition(recovered.records.first(where: { $0.id == incomplete })?.suspected == true)
    precondition(recovered.records.first(where: { $0.id == pinned })?.note == "Wrong station")
    let zip = dir.appending(path: "test.zip")
    let priorMetrics = liveMetrics
    defer { liveMetrics = priorMetrics }
    liveMetrics = { "Synthetic measurements · 12 ms\nhttps://private.example" }
    recovered.event("Export pending", id: incomplete)
    try await recovered.export(to: zip)
    let unpack = Process()
    unpack.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unpack.arguments = ["-q", zip.path, "-d", dir.path]
    try unpack.run()
    unpack.waitUntilExit()
    precondition(unpack.terminationStatus == 0)
    let report = try String(contentsOf: dir.appending(path: "Sidekick-Diagnostics.json"), encoding: .utf8)
    precondition(report.contains("Wrong station") && !report.contains("secret") && !report.contains(expired.uuidString))
    precondition(report.contains("Synthetic measurements") && !report.contains("private.example"))
    precondition(report.contains("Export pending") && recovered.pending.isEmpty)
    recovered.delete(incomplete)
    recovered.event("Stale update", id: incomplete)
    precondition(recovered.records.count == 1)
    recovered.clear()
    recovered.shutdown()
    recovered.start()
    precondition(recovered.records.isEmpty && recovered.lastError == nil)
    recovered.shutdown()
    print("Diagnostics retention, recovery, privacy, batching, feedback and ZIP checks passed")
  }
}
