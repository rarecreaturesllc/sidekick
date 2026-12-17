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
}

@MainActor final class Diagnostics: ObservableObject {
  static let shared = Diagnostics()
  @Published private(set) var records: [DiagnosticRecord] = []
  @Published private(set) var lastError: String?
  @Published var enabled: Bool {
    didSet {
      defaults.set(enabled, forKey: "diagnosticsEnabled")
      if !enabled { closeOpen("Logging paused", suspect: false) }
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
    timer?.invalidate()
    running = false
  }

  private func closeOpen(_ outcome: String, suspect: Bool) {
    for var record in records where record.outcome == "In progress" {
      record.outcome = outcome
      record.suspected = record.suspected || suspect
      if suspect {
        record.events.append(DiagnosticEvent(date: now(), stage: "Recovery",
          detail: "Task unfinished on relaunch. Possible crash or forced quit.", suspected: true))
      }
      save(record)
    }
  }

  @discardableResult func begin(_ mode: String) -> UUID {
    let id = UUID()
    guard running, enabled else { return id }
    expire()
    var record = DiagnosticRecord(id: id, mode: Self.clean(mode), started: now())
    if let resident = Self.memory() { record.events.append(resident) }
    save(record)
    schedule()
    return id
  }

  func event(_ stage: String, _ detail: String = "", id: UUID? = nil, suspected: Bool = false) {
    guard running, enabled else { return }
    expire()
    let target = id ?? records.first?.id
    var record: DiagnosticRecord
    if let target {
      guard let existing = records.first(where: { $0.id == target }) else { return }
      record = existing
    } else {
      record = DiagnosticRecord(id: UUID(), mode: "System", started: now(), outcome: "Recorded")
    }
    record.suspected = record.suspected || suspected
    // Keep initial context and recent steps even during runaway retries.
    if record.events.count >= 512 { record.events.remove(at: 32) }
    record.events.append(DiagnosticEvent(date: now(), stage: Self.clean(stage),
      detail: Self.clean(detail), suspected: suspected))
    save(record)
    if target == nil { schedule() }
  }

  func finish(_ id: UUID, _ outcome: String) {
    guard running, enabled, var record = records.first(where: { $0.id == id }) else { return }
    if let resident = Self.memory() { record.events.append(resident) }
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
    record.events.append(DiagnosticEvent(date: now(), stage: "Flagged", detail: "", suspected: false))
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

  private func expire() {
    let cutoff = now().addingTimeInterval(-Self.lifetime)
    let expired = Set(records.filter { !$0.flagged && $0.started <= cutoff }.map(\.id))
    if !expired.isEmpty { remove(expired) }
    schedule()
  }

  private func schedule() {
    timer?.invalidate()
    guard running, let oldest = records.last(where: { !$0.flagged }) else { return }
    let due = max(Date().addingTimeInterval(1), oldest.started.addingTimeInterval(Self.lifetime))
    let timer = Timer(fire: due, interval: 0, repeats: false) { [weak self] _ in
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
    var location = directory
    var flags = URLResourceValues()
    flags.isExcludedFromBackup = true
    try? location.setResourceValues(flags)
  }

  private func file(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".json") }

  // Atomic per-task snapshots survive force quits without rewriting the entire day.
  private func save(_ record: DiagnosticRecord) {
    if let index = records.firstIndex(where: { $0.id == record.id }) {
      records[index] = record
    } else {
      records.insert(record, at: 0)
    }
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
  }

  // Defense in depth for explicitly shared feedback and request text.
  // Callers must only send structured, allow-listed metadata to event().
  private static func clean(_ text: String) -> String {
    var result = String(text.prefix(1024))
    for pattern in [
      #"(?i)\b(?:pass(?:word|code)|secret|access[ _-]?token|token|authorization|bearer|api[ _-]?key|private key|pin|verification code)\b.*"#,
      #"(?i)\b(?:sk-|gh[pousr]_|github_pat_|hf_|xox[bpars]-)[A-Za-z0-9._-]+"#,
      #"(?i)\b[a-z]+://\S+|/(?:Users|Volumes|private)/\S+|[\w.+-]+@[\w.-]+"#,
      #"(?:\d[ -]?){6,}"#
    ] {
      result = result.replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
    }
    return result
  }

  func export(to url: URL) async throws {
    expire()
    let snapshot = records
    try await Task.detached(priority: .userInitiated) {
      try Self.archive(snapshot, to: url)
    }.value
  }

  private struct Report: Encodable {
    let exported = Date()
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let macOS = ProcessInfo.processInfo.operatingSystemVersionString
    let model = Diagnostics.hardwareModel()
    let memoryBytes = ProcessInfo.processInfo.physicalMemory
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
  private nonisolated static func archive(_ records: [DiagnosticRecord], to url: URL) throws {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: temp) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    let source = temp.appending(path: "Sidekick-Diagnostics.json")
    try encoder.encode(Report(records: records)).write(to: source)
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
    try await recovered.export(to: zip)
    let unpack = Process()
    unpack.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unpack.arguments = ["-q", zip.path, "-d", dir.path]
    try unpack.run()
    unpack.waitUntilExit()
    precondition(unpack.terminationStatus == 0)
    let report = try String(contentsOf: dir.appending(path: "Sidekick-Diagnostics.json"), encoding: .utf8)
    precondition(report.contains("Wrong station") && !report.contains("secret") && !report.contains(expired.uuidString))
    recovered.delete(incomplete)
    recovered.event("Stale update", id: incomplete)
    precondition(recovered.records.count == 1)
    recovered.clear()
    recovered.shutdown()
    recovered.start()
    precondition(recovered.records.isEmpty && recovered.lastError == nil)
    recovered.shutdown()
    print("Diagnostics retention, recovery, privacy, feedback and ZIP checks passed")
  }
}
