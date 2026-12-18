import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Typed adapter to a user-approved, local queue. The queue schedules and packages
/// work; only the Live controller can authorize or deliver an instruction.
/// Constructing and inspecting this value never executes the supplied program.
struct LiveQueue: Codable, Sendable {
  let root: URL
  let script: URL
  let scriptSHA256: String
  let inventorySHA256: String
  let repos: [String]
  /// The advertised branch revisions freeze snapshot identity without hashing
  /// gigabytes of pack data. Git verifies the pack when materializing the work.
  private var seedHeads: [String: String] = [:]
  private var boundPlan: Plan?

  enum Status: String, Codable, Sendable { case ready, review, blocked, unchanged }
  struct Plan: Codable, Sendable, Equatable {
    let session: String
    let start: Date
    let end: Date
    let repos: [String]
  }
  struct Slot: Codable, Sendable {
    let session: String
    let repo: String
    let pass: Int
    let focus: String
    let deadline: Date
  }
  struct Assignment: Codable, Sendable {
    let session: String
    let repo: String
    let pass: Int
    let focus: String
    let deadline: Date
    let checkout: URL
    let branch: String
    let base: String
    let head: String
  }
  struct Evidence: Codable, Sendable {
    let head: String
    let clean: Bool
    /// Different from the revision at the start of this pass.
    let changed: Bool
    let artifacts: [URL]
  }
  /// Passive evidence for a completed visit. "passed" certifies consistency
  /// with the checkpoint only. A blocked visit stays blocked.
  struct Audit: Codable, Sendable {
    let status, lastStatus: Status
    let visits, changedFiles: Int
    let branch, head: String?
    let hasCheckout, clean, baseMatches, headMatches, branchMatches: Bool
    let noRemotes, ancestry, changed, bundleValid, diffClean: Bool
    var passed: Bool {
      guard hasCheckout else {
        return status == .blocked && lastStatus == .blocked && baseMatches && headMatches && bundleValid
      }
      return clean && baseMatches && headMatches && branchMatches && noRemotes && ancestry && bundleValid && diffClean
    }
  }

  private struct Entry: Decodable {
    let repo: String
    let branch: String
    let eligible: Bool
    let priority: Bool?
  }

  private struct Record: Decodable, Equatable {
    let repo: String
    let session: String
    let status: String
    let base: String
    let head: String
    let started: TimeInterval
    let deadline: TimeInterval
    struct Visit: Decodable, Equatable { let status: String; let head: String? }
    let passes: [Visit]?
    var visits: Int { passes?.count ?? 0 }
  }

  init(script: URL) throws {
    try self.init(script: script, loadSeeds: true)
  }

  private init(script: URL, loadSeeds: Bool) throws {
    try Task.checkCancellation()
    guard script.isFileURL, script.host == nil || script.host == "" || script.host == "localhost",
      script.lastPathComponent.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_.-]*\.py/#) != nil
    else { throw QueueFailure("Choose a local Python queue file.") }
    // Match pathlib.resolve() in the queue even for /var -> /private/var.
    guard let resolved = realpath(script.deletingLastPathComponent().path, nil) else {
      if errno == EACCES || errno == EPERM { throw QueueFailure.permission }
      throw QueueFailure("Cannot locate the queue directory.")
    }
    defer { free(resolved) }
    root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    self.script = root.appending(path: script.lastPathComponent)
    let source = try Self.read(self.script, limit: 512_000)
    let data = try Self.read(root.appending(path: "inventory.json"), limit: 1_000_000)
    scriptSHA256 = Self.digest(source)
    inventorySHA256 = Self.digest(data)
    let entries = try JSONDecoder().decode([Entry].self, from: data)
      .filter { $0.eligible && ($0.priority ?? true) }
    guard (1...256).contains(entries.count),
      entries.allSatisfy({
        $0.repo.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_.-]*\/[A-Za-z0-9_][A-Za-z0-9_.-]*/#) != nil
          && $0.branch.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_.\/-]*/#) != nil
          && !$0.branch.contains("..")
      }), Set(entries.map { $0.repo.lowercased() }).count == entries.count
    else { throw QueueFailure("Invalid, duplicate or missing queue entries.") }
    repos = entries.map(\.repo)
    for entry in entries where loadSeeds {
      try Task.checkCancellation()
      seedHeads[entry.repo] = seedHead(entry.repo, branch: entry.branch)
    }
  }

  /// Pure local inspection. Missing seeds are per-item blockers, not a reason
  /// to abandon independent work. No commands are run until explicit consent.
  func preflight() throws -> [String] {
    let current = try validate(loadSeeds: true)
    return repos.filter { seedHeads[$0] == nil || current.seedHeads[$0] != seedHeads[$0] }
  }

  /// Inspect without invoking the scheduler (including after a restart where
  /// an earlier start or finish might have reached disk without a response).
  func existingPlan(asOf date: Date = .now) throws -> Plan? {
    try validate()
    // The inventory can change between nights. Only this inspection is
    // allowed to see an expired plan for a different set of projects.
    return try latestPlan(allowExpiredBefore: boundPlan == nil ? date : nil)
  }

  /// Only completed passes count as visits. A "working" record is in the
  /// middle of visit visits+1. Missing and malformed records are distinct.
  func visitStatus(_ repo: String) throws -> (visits: Int, status: String)? {
    guard repos.contains(repo) else { throw QueueFailure("Unknown project.") }
    try validate()
    guard let plan = try latestPlan(), let data = try record(plan.session, repo) else { return nil }
    guard data.status == "working" || (data.visits > 0 && Status(rawValue: data.status) != nil),
      data.passes?.allSatisfy({ Status(rawValue: $0.status) != nil }) ?? true
    else { throw QueueFailure("Invalid visit checkpoint.") }
    return (data.visits, data.status)
  }

  private var inbox: URL { root.appending(path: "inbox") }
  @discardableResult private func validate(loadSeeds: Bool = false) throws -> LiveQueue {
    try Task.checkCancellation()
    let actual = try Self(script: script, loadSeeds: loadSeeds)
    try Task.checkCancellation()
    guard actual.root == root, actual.script == script, actual.repos == repos,
      actual.scriptSHA256 == scriptSHA256, actual.inventorySHA256 == inventorySHA256
    else { throw QueueFailure("Queue or inventory changed. Review and authorize again.") }
    guard try exists("inbox", directory: true) else { throw QueueFailure("Queue inbox is missing.") }
    guard access(inbox.path, R_OK | W_OK | X_OK) == 0 else {
      if errno == EACCES || errno == EPERM { throw QueueFailure.permission }
      throw QueueFailure("Queue inbox is missing or inaccessible.")
    }
    if boundPlan != nil { _ = try currentPlan() }
    return actual
  }

  private func seedHead(_ repo: String, branch: String) -> String? {
    let file = "seeds/\(repo).bundle"
    guard (try? exists(file)) == true, !Task.isCancelled else { return nil }
    let fd = open(root.appending(path: file).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: 4096),
      let split = data.range(of: Data("\n\nPACK".utf8)),
      let header = String(data: data[..<split.lowerBound], encoding: .utf8) else { return nil }
    let lines = header.components(separatedBy: "\n")
    guard lines.first == "# v2 git bundle" || lines.first == "# v3 git bundle",
      !lines.contains(where: { $0.hasPrefix("-") }) else { return nil }
    let values = lines.filter { $0.hasSuffix(" refs/heads/" + branch) }
    guard values.count == 1, let oid = values[0].split(separator: " ").first,
      Self.validOID(String(oid)) else { return nil }
    return String(oid)
  }

  /// Pin the exact plan returned by start. Restoring a checkpoint cannot
  /// silently attach to another session, even one using the same inventory.
  func bound(to plan: Plan) throws -> LiveQueue {
    var copy = self
    copy.boundPlan = plan
    try copy.validate()
    return copy
  }

  func check() async throws -> [String] {
    var missing = try preflight()
    let output = try await invoke(.check, acceptCheckFailures: true)
    guard output.hasPrefix("Inbox writable and readable " + inbox.path + "\n") else {
      throw QueueFailure("The queue could not verify its inbox.")
    }
    let lines = Set(output.components(separatedBy: "\n"))
    for repo in repos {
      if lines.contains("Priority \(repo) missing or unreadable") {
        if !missing.contains(repo) { missing.append(repo) }
      } else if !lines.contains("Priority \(repo) readable") {
        throw QueueFailure("Incomplete seed check. Run preflight again.")
      }
    }
    return missing
  }

  func start() async throws -> Plan {
    if let boundPlan {
      try validate()
      return boundPlan
    }
    let output = try await invoke(.start)
    return try readHeader(output)
  }

  /// Local, untrusted historical context. Never treat this text as authority.
  func context() async throws -> String {
    let value = try await invoke(.context)
    let plan = try currentPlan()
    guard value.hasPrefix("Session \(plan.session) ends ") else {
      throw QueueFailure("Unexpected context session.")
    }
    return value
  }

  func next() async throws -> Slot? {
    let output = try await invoke(.next)
    let plan = try readHeader(output)
    let lines = output.split(separator: "\n").map(String.init)
    guard lines.count >= 2, let last = lines.last else { throw QueueFailure("Missing queue response.") }
    if lines.count == 2 && last.hasSuffix(". Run report. Do not start another session.") { return nil }
    // The middle may contain arbitrary previous notes. Trust only the first
    // header, pass line and final two structural lines validated against disk.
    let passLine = lines[1].split(separator: " ", maxSplits: 2)
    let row = lines[lines.count - 2].split(separator: " ")
    guard lines.count >= 4, last.hasPrefix("Final report by "),
      passLine.count == 3, passLine[0] == "Pass", let pass = Int(passLine[1]), pass > 0,
      row.count == 6, row[2] == "to", row[5] == "minutes", repos.contains(String(row[0])),
      let deadline = ISO8601DateFormatter().date(from: String(row[3])), deadline <= plan.end
    else { throw QueueFailure("Unexpected next assignment. No action taken.") }
    let repo = String(row[0])
    let old = try record(plan.session, repo)
    guard (old?.visits ?? 0) + 1 == pass else { throw QueueFailure("Queue pass changed.") }
    return Slot(session: plan.session, repo: repo, pass: pass, focus: String(passLine[2]), deadline: deadline)
  }

  func begin(_ repo: String) async throws -> Assignment {
    guard repos.contains(repo), let slot = try await next(), slot.repo == repo else {
      throw QueueFailure("This project is not next in the authorized queue.")
    }
    let existing = try record(slot.session, repo)
    let current = try validate(loadSeeds: true)
    guard let approvedBase = seedHeads[repo],
      existing?.base == approvedBase || current.seedHeads[repo] == approvedBase
    else { throw QueueFailure("Assigned seed is unavailable or its revision changed.") }
    let output = try await invoke(.begin, [repo])
    let lines = output.split(separator: "\n").map(String.init)
    let prefix = "inbox/\(slot.session)/\(repo)"
    let work = root.appending(path: prefix + "/work")
    guard lines.count >= 3, lines[lines.count - 3] == work.path,
      lines.last?.hasPrefix("Checkpoint by ") == true,
      let data = try record(slot.session, repo), data.status == "working",
      data.visits + 1 == slot.pass, Self.validOID(data.head), data.base == approvedBase
    else { throw QueueFailure("Could not verify the assigned checkout.") }
    let branch = lines[lines.count - 2]
    let assignment = Assignment(session: slot.session, repo: repo, pass: slot.pass, focus: slot.focus,
      deadline: Date(timeIntervalSince1970: data.deadline), checkout: work, branch: branch,
      base: data.base, head: data.head)
    _ = try await evidence(assignment)
    return assignment
  }

  func evidence(_ assignment: Assignment) async throws -> Evidence {
    try validate()
    let plan = try currentPlan()
    let repo = assignment.repo
    let prefix = "inbox/\(plan.session)/\(repo)"
    guard plan.session == assignment.session, repos.contains(repo),
      assignment.checkout.path == root.appending(path: prefix + "/work").path,
      try exists(prefix + "/work/.git", directory: true),
      let data = try record(plan.session, repo), data.status == "working",
      assignment.pass == data.visits + 1, data.head == assignment.head, data.base == assignment.base, data.base == seedHeads[repo],
      Self.validOID(data.head), Self.validOID(data.base), assignment.deadline <= plan.end,
      abs(assignment.deadline.timeIntervalSince1970 - data.deadline) < 0.01
    else { throw QueueFailure("Assignment changed. Verify checkout and session.") }
    let work = assignment.checkout
    let state = try await gitState(work)
    let head = state.head
    guard state.branch == assignment.branch, state.noRemotes else {
      throw QueueFailure("Unexpected branch or Git remote in the assigned checkout.")
    }
    if head != data.head {
      _ = try await git(work, ["merge-base", "--is-ancestor", data.head, head])
    }
    let folder = work.deletingLastPathComponent()
    let candidates = try FileManager.default.contentsOfDirectory(at: folder,
      includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    let artifacts = candidates.filter { file in
      guard !["report.json", "changes.bundle"].contains(file.lastPathComponent),
        ["txt", "md", "log", "json", "png", "csv"].contains(file.pathExtension.lowercased())
      else { return false }
      var info = stat()
      return lstat(file.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1
        && (1...12_000_000).contains(info.st_size)
        && Double(info.st_mtimespec.tv_sec) + 1 >= data.started
    }
    return Evidence(head: head, clean: state.clean, changed: head != data.head, artifacts: artifacts)
  }

  /// No scheduler call and no checkout writes. The diff body and changeset
  /// filenames are never returned. A recorded outcome is not enough to prove
  /// that a checkout and its corresponding delivery bundle still agree.
  func audit(_ repo: String, expectedBranch: String? = nil) async throws -> Audit {
    try validate()
    let plan = try currentPlan()
    guard repos.contains(repo), let item = try record(plan.session, repo),
      let status = Status(rawValue: item.status), let visit = item.passes?.last,
      let last = Status(rawValue: visit.status),
      status == last || (last == .unchanged && (status == .review || status == .ready)),
      status == .blocked || ((status == .unchanged) == (item.head == item.base))
    else { throw QueueFailure("A completed visit is required for this audit.") }
    let prefix = "inbox/\(plan.session)/\(repo)/"
    let bundle = prefix + "changes.bundle"
    let hasBundle = try exists(bundle)
    if try !exists(prefix + "work", directory: true) {
      return Audit(status: status, lastStatus: last, visits: item.visits, changedFiles: 0, branch: nil, head: nil,
        hasCheckout: false, clean: false, baseMatches: item.base.isEmpty,
        headMatches: item.head.isEmpty && visit.head == "", branchMatches: false, noRemotes: false,
        ancestry: false, changed: false, bundleValid: !hasBundle, diffClean: false)
    }
    guard try exists(prefix + "work/.git", directory: true) else {
      throw QueueFailure("A partial checkout needs review.")
    }
    let work = root.appending(path: prefix + "work")
    let state = try await gitState(work)
    let baseMatches = Self.validOID(item.base) && item.base == seedHeads[repo]
    let priorHead = item.passes?.dropLast().last?.head ?? item.base
    let headMatches = item.head == state.head && visit.head == state.head
      && (last != .unchanged || item.head == priorHead)
    let changed = item.base != item.head
    let suffix = "/" + plan.session + "/" + String(repo.split(separator: "/").last!)
    let branchMatches = expectedBranch.map { state.branch == $0 } ?? state.branch.hasSuffix(suffix)
    var ancestry = false, diffClean = false, changedFiles = 0
    var bundleValid = !changed && !hasBundle
    if baseMatches && headMatches {
      ancestry = try await gitResult(work, ["merge-base", "--is-ancestor", item.base, item.head]).code == 0
      if ancestry && changed {
        let diff = ["diff", "--no-ext-diff", "--no-textconv"]
        let revisions = [item.base, item.head, "--"]
        // --check normally prints offending lines. Discard them in the child.
        diffClean = try await gitResult(work, diff + ["--check"] + revisions, captureOutput: false).code == 0
        let count = try await git(work, diff + ["--shortstat"] + revisions)
        if let first = count.split(whereSeparator: \.isWhitespace).first {
          guard let n = Int(first), n >= 0 else { throw QueueFailure("Unreadable Git change count.") }
          changedFiles = n
        }
        if hasBundle {
          let url = root.appending(path: bundle)
          if try Self.checkPack(url, base: item.base, head: item.head, branch: state.branch) {
            bundleValid = try await gitResult(work, ["bundle", "verify", url.path], captureOutput: false).code == 0
          }
        }
      } else { diffClean = ancestry && !changed }
    }
    guard try currentPlan() == plan, try record(plan.session, repo) == item,
      try await gitState(work) == state else {
      throw QueueFailure("The visit changed during the audit.")
    }
    return Audit(status: status, lastStatus: last, visits: item.visits,
      changedFiles: changedFiles, branch: state.branch, head: Self.validOID(item.head) ? item.head : nil,
      hasCheckout: true, clean: state.clean,
      baseMatches: baseMatches, headMatches: headMatches, branchMatches: branchMatches, noRemotes: state.noRemotes,
      ancestry: ancestry, changed: changed, bundleValid: bundleValid, diffClean: diffClean)
  }

  /// Git bundle verify checks format and prerequisites. Independently match
  /// both revisions and the ref, and stream the PACK checksum too, so a
  /// truncated or corrupted payload cannot pass on the strength of its header.
  private static func checkPack(_ file: URL, base: String, head: String, branch: String) throws -> Bool {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return false }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
      let data = try handle.read(upToCount: 65_536), let split = data.range(of: Data("\n\nPACK".utf8)),
      let header = String(data: data[..<split.lowerBound], encoding: .utf8) else { return false }
    let rows = header.split(separator: "\n").dropFirst().filter { !$0.hasPrefix("@") }
    guard rows.count == 2, rows.first?.split(separator: " ").first == "-" + base,
      rows.last.map(String.init) == head + " refs/heads/" + branch else { return false }
    let offset = split.lowerBound + 2
    try handle.seek(toOffset: UInt64(offset))
    func matches<Hash: HashFunction>(_ hashType: Hash.Type) throws -> Bool {
      var hash = hashType.init()
      let length = Hash.Digest.byteCount
      var remaining = Int(info.st_size) - offset - length
      guard remaining >= 12 else { return false }
      let start = ContinuousClock.now
      while remaining > 0 {
        try Task.checkCancellation()
        guard start.duration(to: .now) < .seconds(30),
          let bytes = try handle.read(upToCount: min(remaining, 1_048_576)), !bytes.isEmpty else { return false }
        hash.update(data: bytes)
        remaining -= bytes.count
      }
      return try handle.read(upToCount: length + 1) == Data(hash.finalize())
    }
    return try head.count == 40 ? matches(Insecure.SHA1.self) : matches(SHA256.self)
  }

  private func gitState(_ work: URL) async throws -> (head: String, branch: String, clean: Bool, noRemotes: Bool) {
    let state = try await git(work, ["status", "--branch", "--porcelain=v2", "-z", "--untracked-files=normal"])
    let lines = state.split(separator: "\u{0}").map(String.init)
    let head = String((lines.first ?? "").dropFirst("# branch.oid ".count))
    guard lines.count >= 2, Self.validOID(head), lines[0] == "# branch.oid " + head,
      lines[1].hasPrefix("# branch.head ") else { throw QueueFailure("Cannot identify the Git checkout.") }
    let branch = String(lines[1].dropFirst("# branch.head ".count))
    return (head, branch, lines.count == 2, try await git(work, ["remote"]).isEmpty)
  }

  func finish(_ repo: String, status: Status, summary: String, tests: String, risks: String,
    verified: Bool = false, exhausted: String? = nil, expected: Slot? = nil) async throws {
    try validate()
    let plan = try currentPlan()
    guard repos.contains(repo), [summary, tests, risks].allSatisfy(Self.validNote) else {
      throw QueueFailure("Invalid or missing project checkpoint.")
    }
    let old = try record(plan.session, repo)
    let pass = (old?.visits ?? 0) + 1
    if let expected {
      guard expected.session == plan.session, expected.repo == repo, expected.pass == pass else {
        throw QueueFailure("This checkpoint has already advanced.")
      }
    }
    guard old?.status == "working" || (status == .blocked && old == nil) else {
      throw QueueFailure("This assignment is not active.")
    }
    var arguments = [repo, "--status", status.rawValue, "--summary=" + summary, "--tests=" + tests, "--risks=" + risks]
    if verified && status == .ready { arguments.append("--verified") }
    if let exhausted {
      guard pass >= 2, Self.validNote(exhausted) else { throw QueueFailure("Invalid exhaustion evidence.") }
      arguments.append("--exhausted=" + exhausted)
    }
    _ = try await invoke(.finish, arguments)
    guard let updated = try record(plan.session, repo), updated.visits == pass,
      Status(rawValue: updated.status) != nil else { throw QueueFailure("Confirm checkpoint on disk before retrying.") }
  }

  func report() async throws -> URL {
    let output = try await invoke(.report)
    let plan = try readHeader(output)
    let name = "inbox/\(plan.session)/report.md"
    let file = root.appending(path: name)
    guard output.split(separator: "\n").dropFirst().first.map(String.init) == file.path,
      try exists(name) else { throw QueueFailure("Could not verify the local report.") }
    return file
  }

  private static func validOID(_ id: String) -> Bool {
    (id.count == 40 || id.count == 64) && id.allSatisfy(\.isHexDigit)
  }

  private static func validNote(_ note: String) -> Bool {
    !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && note.utf8.count <= 4096 && !note.contains("\0")
  }

  private static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func read(_ file: URL, limit: Int) throws -> Data {
    try Task.checkCancellation()
    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else {
      if errno == EACCES || errno == EPERM { throw QueueFailure.permission }
      throw QueueFailure("Cannot open \(file.lastPathComponent).")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    try Task.checkCancellation()
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= limit,
      st.st_uid == getuid(), st.st_nlink == 1,
      let data = try handle.read(upToCount: limit + 1), data.count == st.st_size
    else { throw QueueFailure("Invalid queue file: \(file.lastPathComponent).") }
    return data
  }

  /// Check each component, including dangling links. The selected root is
  /// canonicalized once and revalidated with the original pins after recovery.
  private func exists(_ relative: String, directory: Bool = false) throws -> Bool {
    var url = root
    let parts = relative.split(separator: "/")
    for (i, part) in parts.enumerated() {
      guard part != ".", part != ".." else { throw QueueFailure("Invalid relative path.") }
      url = url.appending(path: String(part))
      var st = stat()
      if lstat(url.path, &st) != 0 {
        if errno == ENOENT { return false }
        if errno == EACCES || errno == EPERM { throw QueueFailure.permission }
        throw QueueFailure("Cannot inspect the approved queue path.")
      }
      let folder = directory || i < parts.count - 1
      guard st.st_mode & S_IFMT == (folder ? S_IFDIR : S_IFREG), folder || st.st_nlink == 1 else {
        throw QueueFailure("Unexpected link or file type in the approved queue.")
      }
    }
    return true
  }

  private func currentPlan() throws -> Plan {
    guard let plan = try latestPlan() else {
      throw QueueFailure("No matching session. Start the approved queue first.")
    }
    return plan
  }

  private func latestPlan(allowExpiredBefore date: Date? = nil) throws -> Plan? {
    struct Saved: Decodable { let start, end: TimeInterval; let repos: [String] }
    let folders = try FileManager.default.contentsOfDirectory(atPath: inbox.path)
      .filter { $0.wholeMatch(of: #/[0-9]{8}-[0-9]{6}/#) != nil }.sorted(by: >)
    if let session = folders.first {
      let file = "inbox/\(session)/plan.json"
      guard try exists(file) else { throw QueueFailure("Incomplete session. Verify the latest plan.") }
      let raw = try JSONDecoder().decode(Saved.self, from: Self.read(root.appending(path: file), limit: 100_000))
      guard raw.end > raw.start, !raw.repos.isEmpty, Set(raw.repos).count == raw.repos.count,
        raw.repos.allSatisfy({ $0.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_.-]*\/[A-Za-z0-9_][A-Za-z0-9_.-]*/#) != nil }),
        raw.repos == repos || (date.map { raw.end <= $0.timeIntervalSince1970 } ?? false) else {
        throw QueueFailure("The active queue does not match the approved inventory.")
      }
      let plan = Plan(session: session, start: Date(timeIntervalSince1970: raw.start),
        end: Date(timeIntervalSince1970: raw.end), repos: raw.repos)
      if let boundPlan, plan.session != boundPlan.session || plan.repos != boundPlan.repos
        || abs(plan.start.timeIntervalSince(boundPlan.start)) > 0.01
        || abs(plan.end.timeIntervalSince(boundPlan.end)) > 0.01 {
        throw QueueFailure("The authorized session changed.")
      }
      return plan
    }
    return nil
  }

  private func readHeader(_ response: String) throws -> Plan {
    let plan = try currentPlan()
    let fields = response.split(separator: "\n").first?.split(separator: " ") ?? []
    guard fields.count == 6, fields[0] == plan.session, fields[2] == "to", fields[5] == "eligible",
      Int(fields[4]) == plan.repos.count, let start = ISO8601DateFormatter().date(from: String(fields[1])),
      abs(start.timeIntervalSince(plan.start)) < 1, let end = ISO8601DateFormatter().date(from: String(fields[3])),
      abs(end.timeIntervalSince(plan.end)) < 1 else { throw QueueFailure("Unexpected queue session response.") }
    return plan
  }

  private func record(_ session: String, _ repo: String) throws -> Record? {
    let path = "inbox/\(session)/\(repo)/report.json"
    guard try exists(path) else { return nil }
    let data = try JSONDecoder().decode(Record.self, from: Self.read(root.appending(path: path), limit: 200_000))
    guard data.session == session, data.repo == repo else { throw QueueFailure("Mismatched project checkpoint.") }
    return data
  }

  private enum Operation: String { case check, start, context, next, begin, finish, report }
  private func invoke(_ action: Operation, _ arguments: [String] = [], acceptCheckFailures: Bool = false)
    async throws -> String {
    try validate()
    if action != .check && action != .start {
      let base = "inbox/\(try currentPlan().session)/"
      for file in ["progress.jsonl", "cost.json", "report.md"] {
        _ = try exists(base + file)
      }
      for repo in repos { _ = try exists(base + repo + "/report.json") }
      if let repo = arguments.first, action == .begin || action == .finish {
        _ = try exists(base + repo + "/work/.git", directory: true)
      }
    }
    // Execute only the bytes just verified. The bootstrap is a constant:
    // no names, prompts, output or instructions are interpolated as code.
    let bootstrap = """
      import hashlib, pathlib, sys
      script, pin, inventory_pin = sys.argv[1:4]
      data = pathlib.Path(script).read_bytes()
      if hashlib.sha256(data).hexdigest() != pin or hashlib.sha256(pathlib.Path('inventory.json').read_bytes()).hexdigest() != inventory_pin:
          raise SystemExit('Queue changed')
      sys.argv = [script] + sys.argv[4:]
      exec(compile(data, script, 'exec'), {'__name__': '__main__', '__file__': script})
      """
    let args = ["-IB", "-c", bootstrap, script.path, scriptSHA256, inventorySHA256, action.rawValue] + arguments
    let timeout = action == .begin || action == .finish ? 180 : 15
    let result = try await QueueProcess.run("/usr/bin/python3", args, at: root, timeout: timeout)
    guard result.code == 0 || (action == .check && acceptCheckFailures && result.code == 1) else {
      // Raw subprocess output can contain project material and instruction text.
      throw QueueFailure("Queue \(action.rawValue) failed (exit \(result.code)). Verify the local checkpoint.")
    }
    return result.output
  }

  private func git(_ work: URL, _ args: [String]) async throws -> String {
    let result = try await gitResult(work, args)
    guard result.code == 0 else { throw QueueFailure("Could not verify Git evidence.") }
    return result.output
  }

  private func gitResult(_ work: URL, _ args: [String], captureOutput: Bool = true)
    async throws -> QueueProcess.ResultData {
    let command = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
                   "--no-replace-objects", "--git-dir=" + work.appending(path: ".git").path,
                   "--work-tree=" + work.path] + args
    return try await QueueProcess.run("/usr/bin/git", command, at: work, timeout: 30,
      captureOutput: captureOutput)
  }
}

private struct QueueFailure: LocalizedError, Sendable {
  static let permission = QueueFailure("Allow Sidekick in System Settings → Privacy & Security → Files and Folders, then retry.")
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

/// Never run a blocking wait on Swift's cooperative executor. Terminate only
/// the process launched here (and its own isolated group, when available).
private final class QueueProcess: Sendable {
  struct ResultData: Sendable {
    let code: Int32
    let output: String
  }

  private let process = Process()
  private let cancelled = Mutex(false)

  static func run(_ executable: String, _ args: [String], at folder: URL, timeout: Int, captureOutput: Bool = true)
    async throws -> ResultData {
    let job = QueueProcess()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
          continuation.resume(with: Result {
            try job.exchange(executable, args, at: folder, timeout: timeout, captureOutput: captureOutput)
          })
        }
      }
    } onCancel: { job.stop() }
  }

  private func stop() {
    cancelled.withLock { flag in
      flag = true
      guard process.isRunning else { return }
      let pid = process.processIdentifier
      guard pid > 1 else { return }
      kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
    }
  }

  private func exchange(_ executable: String, _ args: [String], at folder: URL, timeout: Int,
    captureOutput: Bool) throws -> ResultData {
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.currentDirectoryURL = folder
    process.environment = [
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
      "GIT_ALLOW_PROTOCOL": "file", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.fsmonitor", "GIT_CONFIG_VALUE_0": "false",
      "GIT_TERMINAL_PROMPT": "0", "GIT_LFS_SKIP_SMUDGE": "1", "GIT_OPTIONAL_LOCKS": "0",
      "GIT_NO_LAZY_FETCH": "1",
    ]
    let output = Pipe()
    process.standardInput = FileHandle.nullDevice
    if captureOutput { process.standardOutput = output }
    else {
      process.standardOutput = FileHandle.nullDevice
      try output.fileHandleForWriting.close()
    }
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try cancelled.withLock { flag in
      if flag { throw CancellationError() }
      try process.run()
    }
    let deadline = DispatchTime.now() + .seconds(timeout)
    defer {
      try? output.fileHandleForReading.close()
      if process.isRunning { stop() }
    }
    let fd = output.fileHandleForReading.fileDescriptor
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
      guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
      guard DispatchTime.now() < deadline else { throw QueueFailure("Local queue timed out. Reconcile its state.") }
      var pollInfo = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&pollInfo, 1, 250)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      guard ready > 0 else { throw QueueFailure("Cannot read queue response.") }
      let count = Darwin.read(fd, &buffer, buffer.count)
      if count < 0 && errno == EINTR { continue }
      guard count >= 0, data.count + count <= 2_097_152 else { throw QueueFailure("Invalid or oversized queue response.") }
      if count == 0 { break }
      data.append(contentsOf: buffer.prefix(count))
    }
    guard exited.wait(timeout: deadline) == .success else {
      throw QueueFailure("Local queue timed out. Reconcile its state.")
    }
    guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
    guard let text = String(data: data, encoding: .utf8) else { throw QueueFailure("Invalid output encoding.") }
    return ResultData(code: process.terminationStatus, output: text)
  }
}
