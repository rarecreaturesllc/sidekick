import Foundation

extension LiveObjectiveEngine {
  static func auditSummary(_ item: LiveQueue.Audit, target: LiveLedger.TargetState) -> String {
    guard item.visits == target.passes, item.status.rawValue == target.lastStatus else {
      return "Review · The queue's pass or outcome changed."
    }
    // The queue can consistently report, bundle and check out a later clean
    // commit. Only the independently recorded tested revision is approved.
    if item.status == .ready && target.verifiedHead == nil {
      return "Review · No verified test revision was recorded for this pass."
    }
    if let tested = target.verifiedHead, tested != item.head {
      return "Review · The checkout differs from the tested revision."
    }
    if item.passed && item.hasCheckout, let head = item.head {
      return "Verified · \(head.prefix(12)) · \(item.changedFiles) file(s) changed from the seed."
    }
    if item.passed { return "Blocked before checkout." }
    let checks = [(item.clean, "uncommitted files"), (item.noRemotes, "remote configured"),
                  (item.baseMatches, "seed changed"), (item.headMatches, "revision changed"),
                  (item.branchMatches, "different branch"), (item.ancestry, "unexpected ancestry"),
                  (item.diffClean, "diff check failed"), (item.bundleValid, "bundle inconsistent")]
    return "Review · " + checks.filter { !$0.0 }.map(\.1).joined(separator: ", ")
  }

  /// Cross-check the queue's receipt against the real Git state without
  /// executing repository code. A report file alone cannot certify a change.
  @discardableResult
  func auditHandoffItem(_ queue: LiveQueue, _ name: String, pass: Int, branch: String? = nil) async throws -> Bool {
    try require()
    var results = record.audits ?? [:]
    var summary: String
    let started = now
    do {
      let item = try await queue.audit(name, expectedBranch: branch)
      try require()
      guard let target = record.targets[name], target.passes == pass else { throw LiveFailure("The completed pass changed.") }
      summary = Self.auditSummary(item, target: target)
    } catch {
      try require()
      summary = "Review · Could not verify the checkout and its local handoff."
    }
    let changed = results[name] != summary
    results[name] = summary
    record.audits = results
    let accepted = !summary.hasPrefix("Review")
    record.targets[name]?.gap = !accepted
    record.durations["Handoff checks", default: 0] += max(0, now.timeIntervalSince(started))
    let category = changed && !accepted ? "Inconclusive" : "Audit"
    try checkpoint(category, "\(name) · \(summary)")
    return accepted
  }

  /// Once there is no room for a safe full assignment or a new final review,
  /// check for late changes, without repeating prompts or polling an AI service.
  /// Never extend a late start or keep a blocked or exhausted queue alive.
  func watchHandoff(_ queue: LiveQueue) async throws {
    let items = queue.repos.filter { (record.targets[$0]?.passes ?? 0) > 0 }
    guard !items.isEmpty, plan.cutoff > now, (plan.workflow?.reportingSeconds ?? 0) > 0 else { return }
    let until = min(plan.cutoff, now.addingTimeInterval(Double(items.count * 180)))
    try checkpoint("Handoff watch", "Checking closed pass counts and late checkout changes before the final report.")
    var index = 0
    while now < until {
      try await beforeAction()
      guard now < until else { break }
      let name = items[index % items.count]
      if let state = record.targets[name] {
        show("Verifying", "Checking the handoff for \(name)")
        let latest = try queue.visitStatus(name)
        guard latest?.visits == state.passes && latest?.status == state.lastStatus else {
          throw LiveFailure("A finished assignment changed. Review its local evidence.")
        }
        try await auditHandoffItem(queue, name, pass: state.passes)
      }
      index += 1
      let spacing = max(60.0, min(240.0, until.timeIntervalSince(now) / Double(max(1, items.count - index))))
      try await wait(until: min(until, now.addingTimeInterval(spacing)))
    }
  }

  func auditHandoff(_ queue: LiveQueue) async throws {
    for item in queue.repos {
      try await beforeAction()
      guard let state = record.targets[item], state.passes > 0 else { continue }
      guard now.addingTimeInterval(12) < plan.endsAt else {
        try checkpoint("Inconclusive", "Insufficient reporting time to repeat every final handoff check.")
        break
      }
      show("Verifying", item + " · final local handoff")
      try await auditHandoffItem(queue, item, pass: state.passes)
    }
  }
}

