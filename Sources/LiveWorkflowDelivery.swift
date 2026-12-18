import Foundation

extension LiveObjectiveEngine {
  /// A receipt is a signal to verify the evidence, never a new instruction.
  struct Proof: Decodable {
    let ticket, item, phase: String
    let pass: Int
    let summary, tests, risks: String
    let verified: Bool
    let exitCode: Int?
    let head: String
    let artifacts: [String]
  }

  enum CheckResult { case passed, failed, inconclusive }

  /// Evaluate both sources. A positive footer cannot override failed tests,
  /// and the JSON's own claim cannot stand in for output at that revision.
  static func checkEvidence(_ proof: Proof, logs: [String]) -> CheckResult {
    func classify(_ raw: String) -> CheckResult {
      let plain = raw.replacingOccurrences(of: #"\x1B\[[0-9;]*m"#, with: "", options: .regularExpression)
      guard LiveFiles.reviewable(plain, multiline: true) else { return .inconclusive }
      let text = plain.replacingOccurrences(
        of: #"(?i)\b(?:0|no)[ \t]+(?:failed|failures?|errors?|skipped)\b|\b(?:failed|failures?|errors?|skipped)[ \t]*[:=][ \t]*0\b"#,
        with: "", options: .regularExpression)
      if text.range(of: #"(?i)\b(fail|fails|failed|failing|failures?|errors?|broken|crashed|timed out|timeout|unsuccessful|nonzero|not (?:all )?(?:pass(?:ed|ing)?|successful|green)|exit(?:[ _-]?(?:code|status))?[ :=]+-?[1-9][0-9]*)\b"#,
                    options: .regularExpression) != nil { return .failed }
      if text.range(of: #"(?i)\b(skipped|skip|not[ _-](?:run|tested|executed|verified)|unverified|partial|incomplete|unable to|cancelled|canceled|aborted|(?:0|no) (?:tests?|checks?|passed)|not all)\b"#,
                    options: .regularExpression) != nil { return .inconclusive }
      // The task's pass number (e.g. "pass 2") is not a test result.
      return text.range(of: #"(?m)(?:^PASS(?:\s|$)|(?i:\b(?:passed|passing|succeeded|successful|success|green)\b))"#,
                        options: .regularExpression) == nil ? .inconclusive : .passed
    }
    let reported = classify(proof.tests)
    guard proof.exitCode.map({ $0 == 0 }) ?? true, reported != .failed else { return .failed }
    let expected = "RESULT \(proof.ticket) \(proof.head) PASS 0"
    var matched = false, incomplete = false
    for log in logs {
      let lines = log.split(whereSeparator: \.isNewline)
      let footers = lines.filter { $0.hasPrefix("RESULT ") }
      let output = footers.isEmpty ? log : lines.dropLast().joined(separator: "\n")
      switch classify(output) {
      case .failed: return .failed
      case .inconclusive: incomplete = true
      case .passed: break
      }
      if !footers.isEmpty {
        if matched || footers.count != 1 || lines.last.map(String.init) != expected { incomplete = true }
        matched = true
      }
    }
    return proof.verified && proof.exitCode == 0 && reported == .passed && matched && !incomplete ? .passed : .inconclusive
  }

  func visitPhases(_ queue: LiveQueue, _ flow: LiveObjective.Workflow) async throws {
    guard let visit = record.visit, let assignment = visit.assignment,
          let route = flow.routes.first(where: { $0.item == assignment.repo }) else {
      throw LiveFailure("Missing phase scope.")
    }
    let last = min(plan.cutoff, assignment.deadline)
    while let current = record.visit, current.phaseIndex < flow.phases.count && current.failed == nil {
      try await beforeAction()
      let index = current.phaseIndex
      let phase = flow.phases[index]
      let scope = "\(assignment.repo) · pass \(assignment.pass) · \(phase.name)"
      if current.delivery == nil {
        let left = last.timeIntervalSince(now)
        if left < 8 {
          record.visit?.failed = "Time reserved for checkpointing. Review unfinished work."
          return
        }
        // Recalculate the deadline after each receipt. Early finishes return
        // time to later phases. A bounded correction uses only the same slot.
        let remaining = flow.phases[index...].reduce(0) { $0 + $1.weight }
        let fraction = Double(phase.weight) / Double(remaining)
        let due = min(last, now.addingTimeInterval(min(left, max(8, (left - 4) * fraction))))
        let previous = record.targets[assignment.repo]
        let ticket = UUID().uuidString
        guard !record.knownTickets.contains(ticket) else { throw LiveFailure("Ticket collision.") }
        let target = LiveInteraction.Target(bundleID: flow.bundle, project: route.project, ticket: ticket,
          previousTicket: previous?.previousTicket, thread: previous?.thread, marker: flow.marker)
        var request = LiveLedger.Delivery(target: target, phaseIndex: index, created: now,
          due: due, status: .preparing, promptHash: "", correction: current.corrected.contains(index))
        let text = try prompt(flow, assignment, route, request)
        request.promptHash = LiveFiles.hash(Data(text.utf8))
        record.knownTickets.append(ticket)
        record.visit?.delivery = request
        try checkpoint("Prepared", "\(scope) · \(ticket)")
      }
      guard let delivery = record.visit?.delivery else { throw LiveFailure("Missing delivery intent.") }
      if delivery.status == .preparing {
        show("Sending", scope)
        try await deliver(flow, assignment, route, delivery)
        if record.visit?.failed != nil { return }
      } else {
        try checkpoint("Duplicate prevented", "\(scope) · reconciling the existing ticket only.")
      }
      try require()
      let blocked: Bool
      if delivery.status == .observed, let decision = delivery.terminalBlocked {
        blocked = decision
      } else {
        blocked = try await waitForReceipt(delivery, scope: scope)
        try require()
        let conversation = await services.thread(delivery.target)
        try require()
        // Do not leave a completed conversation behind if it cannot be
        // selected again. Keep the original ticket for read-only recovery.
        if flow.routes.count > 1, !blocked, conversation == nil {
          throw LiveFailure("Reply verified. Show its unique conversation row in the sidebar and resume. No message will be repeated.")
        }
        var destination = record.targets[assignment.repo] ?? .init()
        if let conversation {
          guard !conversation.isEmpty, conversation.count <= 180, LiveFiles.reviewable(conversation),
            !flow.routes.contains(where: { other in
              other.item != assignment.repo && other.project == route.project &&
                record.targets[other.item]?.thread?.lowercased() == conversation.lowercased()
            }) else { throw LiveFailure("The thread is ambiguous. Review the exact destination.") }
          destination.thread = conversation
        }
        destination.previousTicket = delivery.target.ticket
        record.targets[assignment.repo] = destination
        record.visit?.delivery?.status = .observed
        record.visit?.delivery?.terminalBlocked = blocked
        record.durations["Phase " + phase.name, default: 0] += max(0, now.timeIntervalSince(delivery.created))
        try checkpoint("Receipt", "\(scope) · \(delivery.target.ticket)")
      }
      show("Verifying", scope)
      if blocked {
        record.visit?.delivery = nil
        record.visit?.failed = "An exact blocked receipt ended phase \(phase.name). Inspect the assigned checkout."
        try checkpoint("Blocked receipt", scope)
        return
      }
      let proof: Proof
      let digests: Set<String>
      let check: CheckResult
      do {
        (proof, digests, check) = try await evidence(for: delivery, phase: phase, in: assignment, queue: queue)
      } catch {
        try require()
        try await correctOrBlock(scope, index: index, due: last, reason: "Missing or inconsistent local evidence.")
        continue
      }
      try require()
      record.visit?.summaries.append(LiveFiles.safe(proof.summary, max: 160))
      record.visit?.tests.append(LiveFiles.safe(proof.tests, max: 160))
      record.visit?.risks.append(LiveFiles.safe(proof.risks, max: 160))
      let corroborated = check == .passed
      let failure = check == .failed || (proof.verified && !corroborated)
      var decision = Advice.proceed
      if !failure && (index + 1 == flow.phases.count || (!proof.verified && !proof.risks.isEmpty)),
          now.addingTimeInterval(25) < last {
        do {
          let details = [proof.summary, proof.tests, proof.risks].map { LiveFiles.safe($0, max: 260) }
          decision = try await advice("Local evidence for \(phase.name). Verified flag \(proof.verified).\n" +
                                      details.joined(separator: "\n"))
        } catch {
          try require()
          try checkpoint("Fallback", "No valid advisory verdict. Apply deterministic evidence checks.")
        }
      }
      if failure || (decision == .retest && !proof.verified) {
        try await correctOrBlock(scope, index: index, due: last, reason: "A test requires correction and an independent retest.")
        continue
      }
      record.visit?.delivery = nil
      record.visit?.nextAction = decision.text
      record.observedEvidence.formUnion(digests)
      record.visit?.phaseEvidence.append(delivery.target.ticket)
      record.visit?.verified = corroborated
      record.visit?.verifiedHead = corroborated ? proof.head : nil
      record.visit?.needsRetest = false
      record.visit?.phaseIndex += 1
      try checkpoint("Evidence", "\(scope) · independently matched receipt, checkout revision and local evidence.")
    }
  }

  private func correctOrBlock(_ scope: String, index: Int, due: Date, reason: String) async throws {
    guard let current = record.visit else { throw LiveFailure("Missing assignment.") }
    // A correction is new, explicit work, permitted only after a terminal
    // response for the exact previous ticket. No timer can trigger a resend.
    record.visit?.delivery = nil
    record.visit?.needsRetest = true
    if current.closingReview != true, !current.corrected.contains(index), due.timeIntervalSince(now) > 40 {
      record.visit?.corrected.insert(index)
      record.visit?.nextAction = reason + " Inspect the existing work first. Repair only the gap and independently retest."
      try checkpoint("Retry", "\(scope) · \(reason)")
    } else {
      record.visit?.failed = reason + " Preserved the checkout."
      try checkpoint("Loop prevented", "\(scope) · stopped after the available correction budget.")
    }
  }

  func prompt(_ flow: LiveObjective.Workflow, _ work: LiveQueue.Assignment, _ route: LiveObjective.Destination,
              _ delivery: LiveLedger.Delivery) throws -> String {
    let phase = flow.phases[delivery.phaseIndex]
    let ticket = delivery.target.ticket
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = TimeZone.current
    let deadline = formatter.string(from: delivery.due)
    let take = delivery.correction ? "Correction and retest only. Do not repeat completed work. " : ""
    let task = record.visit?.closingReview == true ? (flow.closingReview ?? "") : take + phase.task
    guard !task.isEmpty else { throw LiveFailure("Missing approved final review.") }
    let fields = [
      "{ticket}": ticket, "{phase}": phase.name, "{task}": task,
      "{item}": work.repo, "{checkout}": work.checkout.path, "{session}": work.session,
      "{pass}": String(work.pass), "{deadline}": deadline, "{instructions}": flow.instructions,
      "{destination}": route.label,
    ]
    // Only template tokens expand. A reviewed field can itself contain literal braces.
    var text = flow.template.replacing(#/\{[a-z]+\}/#) { match in
      fields[String(match.output)] ?? String(match.output)
    }
    if let priorities = flow.priorities, !priorities.isEmpty, work.pass > 0 {
      let reviewed = priorities[min(work.pass, priorities.count) - 1]
      guard work.focus == reviewed else { throw LiveFailure("The assigned focus differs from the approved plan.") }
      text += " Focus for this pass: " + reviewed + "."
    }
    if let next = record.visit?.nextAction, !next.isEmpty { text += " " + next }
    if delivery.phaseIndex == 0, let strategy = record.strategy,
       let advice = Advice(rawValue: strategy), !advice.text.isEmpty { text += " " + advice.text }
    if delivery.phaseIndex == 0, let prior = record.targets[work.repo], !prior.summary.isEmpty {
      text += " Prior work exists. Verify this snapshot first. Do not replay prior changes."
    }
    text += " " + plan.restrictions.joined(separator: " ")
    text += " Beside work, outside the checkout, write Evidence-\(ticket).json with fields ticket, item (\(work.repo)), phase (\(phase.name)), pass (integer \(work.pass)), summary, tests, risks, verified (boolean), exitCode (integer or null if not run), head (full git HEAD), artifacts (filenames). List a new .txt or .log there with this ticket, command and brief actual results under 256 KB. Omit secrets."
    text += " Only for relevant integrated checks that passed, set verified to true, report passed in tests and output, and end that log with RESULT \(ticket) <HEAD> PASS 0 replacing <HEAD> with the full tested revision."
    text += " On a separate final line write \(flow.marker) \(ticket) DONE or \(flow.marker) \(ticket) BLOCKED."
    guard text.utf16.count <= 6000, LiveFiles.reviewable(text), !text.contains("{ticket}"),
      !text.contains("{checkout}"), !text.contains("{task}") else { throw LiveFailure("The reviewed instruction is too long or incomplete.") }
    return text
  }

  private func deliver(_ flow: LiveObjective.Workflow, _ work: LiveQueue.Assignment, _ route: LiveObjective.Destination,
                       _ delivery: LiveLedger.Delivery) async throws {
    try await beforeAction()
    let text = try prompt(flow, work, route, delivery)
    guard LiveFiles.hash(Data(text.utf8)) == delivery.promptHash else {
      throw LiveFailure("Message state changed. Review the existing draft.")
    }
    guard now < delivery.due else {
      record.visit?.delivery = nil
      record.visit?.failed = "The phase expired before the delivery attempt."
      return
    }
    _ = try flow.checkedQueue()
    guard let queue = flow.queue, let session = record.queuePlan else { throw LiveFailure("Missing active queue.") }
    let bound = try queue.bound(to: session)
    _ = try await bound.evidence(work)
    try require()
    let ticket = delivery.target.ticket
    let valid: () -> Bool = { [weak self] in
      guard let self, self.permitted, self.now >= self.plan.startsAt,
        self.now < delivery.due, self.now < self.plan.cutoff,
        self.record.visit?.delivery?.target.ticket == ticket, self.plan.applications == [flow.bundle],
        self.record.pendingUntil.map({ $0 <= self.now }) ?? true else { return false }
      return true
    }
    services.takingInput(true)
    defer { services.takingInput(false) }
    do {
      try await services.dispatch(text, delivery.target, valid) { [weak self] in
        guard let self, valid(), self.record.visit?.delivery?.status == .preparing else {
          throw LiveFailure("Duplicate or expired delivery refused.")
        }
        self.record.visit?.delivery?.status = .committing
        try self.checkpoint("Send intent", ticket)
      }
      try require()
      guard record.visit?.delivery?.status == .committing else { throw LiveFailure("Missing durable send intent.") }
      record.visit?.delivery?.status = .submitted
      try checkpoint("Sent", "\(work.repo) · \(ticket)")
    } catch {
      try require()
      if record.visit?.delivery?.status == .committing {
        try checkpoint("Uncertain", "Reconciling the existing ticket. No automatic resend.")
        return
      }
      guard let failure = error as? LiveInteractionFailure else { throw error }
      switch failure {
      case .project, .thread, .newConversation, .ambiguous, .draft, .composer, .approval:
        record.visit?.failed = failure.rawValue
        record.visit?.delivery = nil
        try checkpoint("Navigation", failure.rawValue)
      case .insertion:
        try checkpoint("Insertion failure", failure.rawValue)
        throw failure
      default:
        try checkpoint("Navigation", failure.rawValue)
        throw failure
      }
    }
  }

  private func waitForReceipt(_ delivery: LiveLedger.Delivery, scope: String) async throws -> Bool {
    var delay = 1.0
    var missing = 0
    var busy = false
    var idleSince = now
    let start = now
    while true {
      try require()
      let observationEnd = min(plan.endsAt.addingTimeInterval(-8), plan.cutoff.addingTimeInterval(12))
      guard now < observationEnd else {
        try checkpoint("Missed receipt", "Reporting reserved. Preserved outstanding delivery.")
        throw LiveFailure("Reporting window reached. Check the unresolved ticket in the Live report.")
      }
      show(busy ? "Working" : "Waiting", scope)
      let state = await services.receipt(delivery.target)
      try require()
      record.counts["Receipt checks", default: 0] += 1
      switch state {
      case .completed(let blocked, _):
        return blocked
      case .working:
        if !busy {
          try checkpoint("Working", scope)
          delay = 2
        }
        busy = true
        idleSince = now
        missing = 0
        delay = min(24, delay * 1.45)
      case .waiting:
        if busy { delay = 1; idleSince = now }
        busy = false
        missing = 0
        if now.timeIntervalSince(idleSince) > 90 || (now > delivery.due && now.timeIntervalSince(start) > 25 && now.timeIntervalSince(idleSince) > 8) {
          try checkpoint("Missed receipt", "No matching final line. Check the existing ticket.")
          throw LiveFailure("No matching receipt. Resume with the exact conversation visible.")
        }
        delay = min(8, delay * 1.45)
      case .blocked:
        try checkpoint("Human input", "An external dialog, limit or approval blocked progress.")
        throw LiveFailure("Review the external app. Live will not approve a dialog for you.")
      case .unavailable:
        missing += 1
        if missing >= 4 {
          try checkpoint("Missed receipt", "Lost access to the exact thread or ticket.")
          throw LiveFailure("Show the exact conversation and resume. No message was repeated.")
        }
        delay = min(4, Double(missing))
      }
      if busy && now > delivery.due.addingTimeInterval(120) {
        // An overrun is not evidence of failure, nor permission for another send.
        // Preserve ownership while the external job is genuinely making progress.
        if now > delivery.due.addingTimeInterval(300) {
          try checkpoint("Missed receipt", "Activity exceeded the phase and five-minute grace period. Inspect the existing ticket.")
          throw LiveFailure("The outstanding ticket is still busy. Review that conversation before resuming.")
        }
        delay = 30
      }
      try await wait(until: min(observationEnd, now.addingTimeInterval(delay)))
    }
  }

  private func evidence(for delivery: LiveLedger.Delivery, phase: LiveObjective.Phase,
                        in work: LiveQueue.Assignment, queue: LiveQueue) async throws -> (Proof, Set<String>, CheckResult) {
    let state = try await queue.evidence(work)
    let ticket = delivery.target.ticket
    let name = "Evidence-\(ticket).json"
    let files = Dictionary(uniqueKeysWithValues: state.artifacts.map { ($0.lastPathComponent, $0) })
    guard let url = files[name], let proof = try? JSONDecoder().decode(Proof.self, from: LiveFiles.read(url, limit: 32_000)),
      proof.ticket == ticket, proof.item == work.repo, proof.phase == phase.name,
      proof.pass == work.pass, proof.head == state.head, !proof.summary.isEmpty, !proof.tests.isEmpty,
      (1...16).contains(proof.artifacts.count), Set(proof.artifacts).count == proof.artifacts.count
    else { throw LiveFailure("The local evidence receipt is incomplete.") }
    var proved = Set<String>()
    var logs = [String]()
    var remaining = 256_000
    for filename in proof.artifacts {
      guard filename.count <= 240, !filename.contains("/"), filename != name, let path = files[filename],
        let attributes = try? path.resourceValues(forKeys: [.contentModificationDateKey]),
        let mtime = attributes.contentModificationDate,
        mtime >= delivery.created.addingTimeInterval(-1) else { throw LiveFailure("Unrelated or missing evidence.") }
      guard ["txt", "log", "md"].contains(path.pathExtension.lowercased()) else { continue }
      guard remaining > 0, let data = try? LiveFiles.read(path, limit: remaining),
            let text = String(data: data, encoding: .utf8), LiveConversationScene.includesTicket(text, ticket),
            text.trimmingCharacters(in: .whitespacesAndNewlines).count > ticket.count + 4
      else { throw LiveFailure("A text artifact is missing, too large or unrelated to this ticket.") }
      remaining -= data.count
      logs.append(text)
      let digest = LiveFiles.hash(data)
      guard !record.observedEvidence.contains(digest) else { throw LiveFailure("Evidence already claimed.") }
      proved.insert(digest)
    }
    guard !proved.isEmpty else { throw LiveFailure("No independent local test or observation artifact.") }
    return (proof, proved, Self.checkEvidence(proof, logs: logs))
  }
}
