import Darwin
import Foundation

/// Uses the deployed adapter and an exact copy of the scheduler. Repository
/// histories, the external UI, tickets and time are isolated test fixtures.
/// This harness never dispatches a real instruction or writes to the source.
@main struct LiveQueueChecks {
  struct Failed: Error { let reason: String }
  static func require(_ condition: Bool, _ reason: String = #function) throws {
    if !condition { throw Failed(reason: reason) }
  }

  static func rejection(_ name: String, _ body: () async throws -> Void) async throws {
    do { try await body() } catch { return }
    throw Failed(reason: "Expected refusal: " + name)
  }

  static func main() async {
    do {
      let source = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
      let work = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
      let fixture = try LiveQueue(script: work.appending(path: "fixture.py"))
      try require(fixture.root.path.hasPrefix("/private/var/folders/") || fixture.root.path.hasPrefix("/private/tmp/"))
      try require(fixture.root.path.hasSuffix("/" + work.lastPathComponent))
      try require(FileManager.default.fileExists(atPath: work.appending(path: "synthetic").path))
      let approved = try LiveQueue(script: source.appending(path: "night.py"))
      try require(approved.root != fixture.root && fixture.repos.count == 9 && approved.repos == fixture.repos)
      let missing = try approved.preflight()
      try require(missing.isEmpty, "One or more real seed headers could not be verified")
      print("Preflight read all nine original seed headers. No commands executed in the original folder.")
      try await faultChecks(fixture)
      try await auditChecks(fixture)
      try await endurance(fixture)
    } catch {
      print("FAILED:", error)
      exit(1)
    }
  }

  static func faultChecks(_ queue: LiveQueue) async throws {
    let fm = FileManager.default
    let root = queue.root
    let script = try Data(contentsOf: queue.script)
    try Data("raise SystemExit(0)".utf8).write(to: queue.script, options: .atomic)
    try await rejection("changed script") { _ = try await queue.check() }
    try script.write(to: queue.script, options: .atomic)
    let inventory = root.appending(path: "inventory.json")
    let manifest = try Data(contentsOf: inventory)
    try (manifest + Data(" ".utf8)).write(to: inventory)
    try await rejection("changed manifest") { _ = try await queue.check() }
    try Data(#"[{"repo":"../escape","branch":"main","eligible":true}]"#.utf8).write(to: inventory)
    try await rejection("path injection") { _ = try LiveQueue(script: queue.script) }
    try manifest.write(to: inventory)
    let inbox = root.appending(path: "inbox")
    try fm.removeItem(at: inbox) // Only the empty fixture folder.
    try fm.createSymbolicLink(at: inbox, withDestinationURL: root)
    try await rejection("unsafe inbox") { _ = try await queue.check() }
    try fm.removeItem(at: inbox)
    try fm.createDirectory(at: inbox, withIntermediateDirectories: false)
    let first = queue.repos[0]
    let seed = root.appending(path: "seeds/" + first + ".bundle")
    let parked = root.appending(path: "missing.bundle")
    try fm.moveItem(at: seed, to: parked)
    try require(try await queue.check() == [first], "Missing seed should leave the others eligible")
    let different = root.appending(path: "seeds/" + queue.repos[1] + ".bundle")
    try fm.copyItem(at: different, to: seed)
    try require(try queue.preflight() == [first], "Wrong project reusing a valid bundle header")
    try fm.removeItem(at: seed)
    try fm.moveItem(at: parked, to: seed)
    try require(try await queue.check().isEmpty)
    try await rejection("path outside inventory") { _ = try await queue.begin("../../bad") }

    let slow = root.appending(path: "slow.py")
    try Data("""
      from pathlib import Path
      import subprocess,time
      p = subprocess.Popen(['/bin/sleep', '4'])
      Path('child').write_text(str(p.pid))
      time.sleep(4)
      """.utf8).write(to: slow)
    let stalled = try LiveQueue(script: slow)
    let operation = Task { try await stalled.check() }
    let ownedChild = root.appending(path: "child")
    for _ in 0..<50 where !fm.fileExists(atPath: ownedChild.path) {
      try await Task.sleep(for: .milliseconds(20))
    }
    let pid = pid_t(try String(contentsOf: ownedChild, encoding: .utf8))!
    let start = ContinuousClock.now
    operation.cancel()
    do {
      _ = try await operation.value
      throw Failed(reason: "Cancelled command returned normally")
    } catch is CancellationError {}
    let delay = start.duration(to: .now)
    try require(delay < .seconds(1), "Did not terminate the owned stalled helper")
    for _ in 0..<20 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    try require(kill(pid, 0) != 0 && errno == ESRCH, "Orphan process after cancellation")
    let large = root.appending(path: "large.py")
    try Data("print('x'*3000000)\n".utf8).write(to: large)
    let overflow = try LiveQueue(script: large)
    try await rejection("bounded output") { _ = try await overflow.check() }
    print("Pinning, invalid paths, partial seed access, subprocess cancellation (\(delay)) and output limits passed.")
  }

  static func git(_ repo: URL, _ args: String...) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", repo.path, "-c", "core.hooksPath=/dev/null"] + args
    process.environment = ["PATH":"/usr/bin:/bin", "GIT_CONFIG_GLOBAL":"/dev/null", "GIT_CONFIG_NOSYSTEM":"1",
                           "GIT_ALLOW_PROTOCOL":"file", "GIT_TERMINAL_PROMPT":"0"]
    try process.run()
    process.waitUntilExit()
    try require(process.terminationStatus == 0, "Could not prepare fixture commit")
  }

  static func auditChecks(_ original: LiveQueue) async throws {
    let fm = FileManager.default
    let inbox = original.root.appending(path: "inbox")
    let legacy = inbox.appending(path: "20261216-200000")
    try fm.createDirectory(at: legacy, withIntermediateDirectories: false)
    let now = Double(try String(contentsOf: original.root.appending(path: "clock"), encoding: .utf8))!
    let old: [String: Any] = ["start": now - 86_400, "end": now - 40_000, "repos": ["old/project"]]
    try JSONSerialization.data(withJSONObject: old).write(to: legacy.appending(path: "plan.json"))
    try await rejection("active legacy inventory") {
      _ = try original.existingPlan(asOf: Date(timeIntervalSince1970: now - 45_000))
    }
    guard let previous = try original.existingPlan(asOf: Date(timeIntervalSince1970: now)) else {
      throw Failed(reason: "Prior session hidden")
    }
    try await rejection("binding legacy inventory") { _ = try original.bound(to: previous) }
    let plan = try await original.start()
    try require(plan.session != previous.session && plan.repos == original.repos)
    let queue = try original.bound(to: plan)
    let first = plan.repos[0]
    try await queue.finish(first, status: .blocked, summary: "No seed", tests: "None", risks: "Unavailable")
    let skipped = try await queue.audit(first)
    try require(skipped.passed && !skipped.hasCheckout && skipped.status == .blocked)
    let second = plan.repos[1]
    let initial = try await queue.begin(second)
    try await rejection("unfinished audit") { _ = try await queue.audit(second) }
    try await queue.finish(second, status: .unchanged, summary: "No edit", tests: "Clean", risks: "None")
    let same = try await queue.audit(second)
    try require(same.passed && !same.changed && same.changedFiles == 0 && same.branch == initial.branch)
    try require(try await !queue.audit(second, expectedBranch: "incorrect").passed)
    let draft = initial.checkout.appending(path: "untracked.txt")
    try Data("pending".utf8).write(to: draft)
    let dirty = try await queue.audit(second)
    try require(!dirty.clean && !dirty.passed, "Unexpected untracked file")
    try fm.removeItem(at: draft)
    let third = plan.repos[2]
    let edited = try await queue.begin(third)
    let work = edited.checkout
    try Data("Whitespace   \n".utf8).write(to: work.appending(path: "sample.txt"))
    try git(work, "add", "sample.txt")
    try git(work, "commit", "-qm", "Whitespace change")
    try await queue.finish(third, status: .review, summary: "Changed", tests: "Review", risks: "Whitespace")
    let result = try await queue.audit(third)
    try require(!result.passed && !result.diffClean && result.bundleValid && result.changedFiles == 1, "Diff audit")
    let bundle = work.deletingLastPathComponent().appending(path: "changes.bundle")
    var bytes = try Data(contentsOf: bundle)
    bytes[bytes.endIndex - 1] ^= 1
    try bytes.write(to: bundle)
    try require(try await !queue.audit(third).bundleValid, "Corrupt pack")
    try fm.removeItem(at: bundle)
    try require(try await !queue.audit(third).bundleValid, "Missing pack")
    try fm.createSymbolicLink(at: bundle, withDestinationURL: work.appending(path: "sample.txt"))
    try await rejection("linked pack") { _ = try await queue.audit(third) }
    try fm.removeItem(at: bundle)
    try git(work, "remote", "add", "unexpected", work.path)
    try require(try await !queue.audit(third).noRemotes)
    try git(work, "remote", "remove", "unexpected")
    try git(work, "switch", "-q", "-c", "wrong-branch")
    try require(try await !queue.audit(third).branchMatches)
    try git(work, "commit", "--allow-empty", "-qm", "Unexpected head")
    try require(try await !queue.audit(third).headMatches)
    // Remove just this short synthetic audit session before endurance starts.
    try fm.removeItem(at: inbox.appending(path: plan.session))
    try fm.removeItem(at: legacy)
    print("Legacy expiry, blocked/unchanged audit, corrupt and linked bundles, remotes, diff and checkout drift passed.")
  }

  static func endurance(_ original: LiveQueue) async throws {
    let fm = FileManager.default
    let clock = original.root.appending(path: "clock")
    var now = Date(timeIntervalSince1970: Double(try String(contentsOf: clock, encoding: .utf8))!)
    let origin = now
    func advance(to new: Date) throws {
      try require(new >= now)
      now = new
      try Data(String(now.timeIntervalSince1970).utf8).write(to: clock, options: .atomic)
    }
    let started = ContinuousClock.now
    try require(try original.existingPlan() == nil)
    let plan = try await original.start()
    try require(try original.existingPlan() == plan)
    try await rejection("altered recovery plan") {
      _ = try original.bound(to: .init(session: plan.session, start: plan.start, end: plan.end, repos: []))
    }
    try require(try original.visitStatus(plan.repos[0]) == nil)
    try await rejection("unknown repo") { _ = try original.visitStatus("../../oops") }
    let cutoff = plan.end.addingTimeInterval(-600)
    var queue = try original.bound(to: plan)
    try require(plan.start == now && plan.end.timeIntervalSince(now) == 13 * 3600)
    try require(try await queue.context().hasPrefix("Session " + plan.session))
    let folder = queue.root.appending(path: "inbox/" + plan.session)
    var visits = [String: Int]()
    var checkpoints = 0
    var preserved = [String: String]()
    var pauses = 0
    var prevented = 0
    var terminalBlocks = 0
    var reassessed = false
    var attempts: [Double] = []
    var longestWait: TimeInterval = 0
    var allTickets = Set<String>()
    var mirroredSlots = [String]()
    let journal = queue.root.appending(path: "issued.json")
    while let slot = try await queue.next() {
      // Avoid the scheduler's asymptotic final slots when no meaningful
      // instruction can finish. Reserve the exact handoff window.
      if slot.deadline.timeIntervalSince(now) < 60 {
        try advance(to: cutoff)
        break
      }
      let start = now
      try require(slot.session == plan.session && slot.deadline <= cutoff && slot.pass == (visits[slot.repo] ?? 0) + 1)
      if slot.pass > 1 { try require(visits.count == 9, "A project was starved on the first lap") }
      try require(checkpoints < 110, "Queue failed to advance")
      if checkpoints == 0 {
        try await rejection("wrong project") { _ = try await queue.begin(queue.repos[1]) }
      }
      let begin = ContinuousClock.now
      let assignment = try await queue.begin(slot.repo)
      let active = try queue.visitStatus(slot.repo)
      try require(active?.visits == slot.pass - 1 && active?.status == "working")
      attempts.append(begin.duration(to: .now).seconds * 1_000)
      try require(assignment.session == slot.session && assignment.pass == slot.pass && assignment.repo == slot.repo)
      try require(assignment.checkout.path.hasPrefix(folder.path + "/") && assignment.deadline <= cutoff)
      if let prior = preserved[slot.repo] {
        try require(prior == assignment.head, "Prior commit lost")
        reassessed = true
      }
      let work = assignment.checkout
      let parent = work.deletingLastPathComponent()
      let ticket = "\(slot.session)-\(checkpoints)"
      let duration = assignment.deadline.timeIntervalSince(now)
      let blocked = slot.pass == 2 && slot.repo == plan.repos.last
      let resumed = slot.pass == 1 && slot.repo == plan.repos[0]
      let failedPhase = slot.pass == 1 && slot.repo == plan.repos[3]
      var evidenceFiles = Set<String>()
      for (index, end) in [0.15, 0.30, 0.75, 0.95, 1.0].enumerated() {
        let phase = "\(ticket)-\(index)"
        try require(now < assignment.deadline, "Late dispatch")
        if blocked && index == 1 {
          // Simulate an unexpected dialog on a later pass. Do not submit.
          terminalBlocks += 1
          break
        }
        if failedPhase && index == 2 {
          // The UI fixture has not sent anything. Re-read the assignment
          // after the simulated rate-limit pause before allowing dispatch.
          try await advanceWait(seconds: 60, from: now, until: assignment.deadline, advance: advance)
          try require(try await queue.next()?.repo == slot.repo)
          pauses += 1
        }
        try require(allTickets.insert(phase).inserted, "Duplicate test dispatch")
        try JSONEncoder().encode(allTickets).write(to: journal, options: .atomic)
        if resumed && index == 2 {
          // Persist a dirty partial checkout and recreate the scheduler client
          // during a long-running phase; the in-flight synthetic ticket survives.
          let draft = work.appending(path: "draft.txt")
          try Data("work in progress".utf8).write(to: draft)
          try require(try await !queue.evidence(assignment).clean)
          let encoded = try JSONEncoder().encode(queue)
          queue = try JSONDecoder().decode(LiveQueue.self, from: encoded)
          try require(try await queue.start() == plan)
          try require(try await queue.next()?.repo == slot.repo)
          try require(try await queue.begin(slot.repo).checkout == work)
          try require(try String(contentsOf: draft, encoding: .utf8) == "work in progress")
          allTickets = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: journal))
          try require(!allTickets.insert(phase).inserted)
          prevented += 1
          try fm.removeItem(at: draft)
        }
        let due = start.addingTimeInterval(duration * end)
        longestWait = max(longestWait, due.timeIntervalSince(now))
        try advance(to: due)
        if index == 4 && slot.pass == 1 {
          let update = work.appending(path: "sample.txt")
          try Data("Synthetic candidate ".appending(ticket).utf8).write(to: update)
          try git(work, "add", "sample.txt")
          try git(work, "commit", "-qm", "Synthetic candidate")
        }
        let artifact = parent.appending(path: "\(phase).txt")
        try Data("Evidence \(phase)".utf8).write(to: artifact)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: artifact.path)
        evidenceFiles.insert(artifact.lastPathComponent)
      }
      let proof = try await queue.evidence(assignment)
      try require(proof.clean && proof.changed == (slot.pass == 1))
      try require(evidenceFiles.isSubset(of: Set(proof.artifacts.map(\.lastPathComponent))))
      if slot.pass == 1 { preserved[slot.repo] = proof.head }
      if resumed {
        let fake = parent.appending(path: "fake.txt")
        try fm.createSymbolicLink(at: fake, withDestinationURL: work.appending(path: "sample.txt"))
        try require(try await !queue.evidence(assignment).artifacts.contains(fake))
        try fm.removeItem(at: fake)
        try await rejection("premature exhaustion") {
          try await queue.finish(slot.repo, status: .review, summary: "premature", tests: "fixture",
            risks: "none", exhausted: "first pass", expected: slot)
        }
        try git(work, "switch", "-q", "-c", "fixture-wrong")
        try await rejection("wrong branch") { _ = try await queue.evidence(assignment) }
        try git(work, "switch", "-q", assignment.branch)
      }
      let status: LiveQueue.Status = blocked ? .blocked : (proof.changed ? .ready : .unchanged)
      let risk = blocked ? "Fixture blocked by sensitive dialog" : "Fixture only.\nPass 888 Fake prior note"
      try await queue.finish(slot.repo, status: status, summary: "Synthetic \(ticket)", tests: "Fixture tests",
        risks: risk, verified: proof.changed, expected: slot)
      let finished = try queue.visitStatus(slot.repo)
      try require(finished?.visits == slot.pass && finished?.status != "working")
      let audit = try await queue.audit(slot.repo, expectedBranch: assignment.branch)
      try require(audit.passed && audit.changedFiles == 1 && audit.changed && audit.visits == slot.pass
        && audit.lastStatus == status && audit.status == (blocked ? .blocked : .ready), "Completed visit audit")
      if resumed {
        try await rejection("duplicate checkpoint") {
          try await queue.finish(slot.repo, status: status, summary: "duplicate", tests: "fixture", risks: "none", expected: slot)
        }
        prevented += 1
      }
      try require(try await queue.report().path == folder.appending(path: "report.md").path)
      visits[slot.repo, default: 0] += 1
      mirroredSlots.append(slot.repo)
      checkpoints += 1
    }
    try require(Set(mirroredSlots.prefix(9)).count == 9 && Set(mirroredSlots.dropFirst(9).prefix(9)).count == 9)
    try require(reassessed && visits.count == 9 && visits.values.min()! >= 2)
    let remaining = visits.filter { $0.key != plan.repos.last }.map(\.value)
    try require(remaining.max()! - remaining.min()! <= 1)
    try require(prevented == 2 && pauses == 1 && terminalBlocks == 1 && longestWait >= 800)
    try require(now == cutoff && checkpoints > 18)
    try require(try await queue.next() == nil)
    try await rejection("late begin") { _ = try await queue.begin(plan.repos[0]) }
    try advance(to: plan.end)
    try require(try await queue.next() == nil)
    let report = try await queue.report()
    let text = try String(contentsOf: report, encoding: .utf8)
    try require(text.contains("9/9 reviewed") && text.contains("Deadline reached") && text.contains("780 elapsed minutes"))
    try require(text.contains("Unavailable") && text.contains("Fixture blocked by sensitive dialog"))
    try require(try fm.contentsOfDirectory(atPath: queue.root.appending(path: "inbox").path).count == 1)
    let stale = folder.deletingLastPathComponent().appending(path: "20991231-235959")
    try fm.createDirectory(at: stale, withIntermediateDirectories: false)
    try await rejection("orphaned session") { _ = try original.existingPlan() }
    try Data("invalid".utf8).write(to: stale.appending(path: "plan.json"))
    try await rejection("invalid session") { _ = try original.existingPlan() }
    try fm.removeItem(at: stale.appending(path: "plan.json"))
    try fm.copyItem(at: folder.appending(path: "plan.json"), to: stale.appending(path: "plan.json"))
    try await rejection("silent rollover") { _ = try await queue.next() }
    try require(now.timeIntervalSince(origin) == 46_800)
    let sorted = attempts.sorted()
    func p(_ quantile: Double) -> Int { Int(sorted[Int(ceil(quantile * Double(sorted.count))) - 1].rounded()) }
    print("Virtual 13h: 9/9 projects, \(checkpoints) checkpoints, \(allTickets.count) simulated deliveries, 9 synthetic commits preserved.")
    print("Isolated retry, dirty checkout recovery, stale checkpoint refusal, branch mismatch, late cutoff, report and no rollover passed.")
    print("Actual elapsed \(started.duration(to: .now)); scheduler begin + checks p50/p95/p99 \(p(0.5))/\(p(0.95))/\(p(0.99)) ms.")
  }

  static func advanceWait(seconds: Double, from: Date, until: Date, advance: (Date) throws -> Void) async throws {
    let resume = from.addingTimeInterval(seconds)
    try require(resume < until)
    try advance(resume)
  }
}

private extension Duration {
  var seconds: Double {
    Double(components.seconds) + Double(components.attoseconds) / 1e18
  }
}
