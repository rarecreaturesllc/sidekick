import Foundation

extension LiveObjectiveEngine {
  /// Dependency order is authoritative. Priority breaks ties only among ready
  /// steps. Independent work can continue when another branch is blocked.
  func runSteps() async throws {
    while now < plan.endsAt {
      try await beforeAction()
      let selection = try record.stepSelection()
      for index in selection.blocked {
        try complete(index, .blocked, "A required step could not be verified.")
      }
      guard let index = selection.next else {
        if !selection.blocked.isEmpty { continue }
        guard let interval = plan.repeatInterval else { return }
        let failed = record.steps.contains { $0.state != .verified }
        if failed {
          try checkpoint("Loop prevented", "Stopped repeating a pass with an unverified result.")
          break
        }
        if record.nextCycle == nil {
          record.nextCycle = min(plan.endsAt, now.addingTimeInterval(Double(interval)))
          try checkpoint("Interval", "Waiting between approved passes.")
        }
        show("Waiting", "Completed pass \(record.cycle)")
        try await wait(until: record.nextCycle ?? plan.endsAt)
        guard now < plan.endsAt else { return }
        record.nextCycle = nil
        record.cycle += 1
        record.steps = Array(repeating: .init(), count: plan.steps.count)
        try checkpoint("Repeat", "Starting pass \(record.cycle).")
        continue
      }
      let step = plan.steps[index]
      record.currentStep = index
      let title = "Step \(index + 1) of \(record.steps.count) · pass \(record.cycle)"
      if record.steps[index].state == .pending {
        record.steps[index].attempts += 1
        try checkpoint("Attempt", "\(title) · \(step.kind.rawValue)")
      }
      switch step.kind {
      case .action:
        show("Working", title)
        try await runAction(step, at: index)
      case .wait:
        let due = record.steps[index].due ?? now.addingTimeInterval(Double(step.seconds ?? 0))
        record.steps[index].state = .waiting
        record.steps[index].due = due
        try checkpoint("Wait", title)
        show("Waiting", title)
        try await wait(until: due)
        try complete(index, now >= due ? .verified : .blocked, now >= due ? "Wait finished." : "Window ended.")
      case .observeApp, .observeWindow, .observeFile, .visual:
        let stop = min(plan.endsAt, record.steps[index].due ?? now.addingTimeInterval(
          Double(step.seconds ?? max(1, Int(plan.endsAt.timeIntervalSince(now))))))
        record.steps[index].state = .waiting
        record.steps[index].due = stop
        try checkpoint("Observe", title)
        var backoff: Double = step.kind == .visual ? 15 : 0.5
        var observed = false
        var errors = 0
        var issue: String?
        while now < stop {
          try await beforeAction()
          guard now < stop else { break } // A requested deferral may have consumed this step's budget.
          show("Checking", title)
          do {
            observed = try await services.observe(step)
            try require()
            record.counts["Observations", default: 0] += 1
            issue = nil
            if observed && now <= stop { break }
            observed = false
            errors = 0
          } catch {
            try require()
            // Only app-authored messages may appear in progress or the report.
            // Never copy screen contents or another app's diagnostic text.
            issue = (error as? LiveFailure).map { LiveFiles.safe($0.message, max: 160) }
            errors += 1
            if errors >= 3 { break }
            try checkpoint("Retry", issue ?? "Refreshing the approved observation.")
          }
          show("Waiting", issue ?? title)
          try await wait(until: min(stop, now.addingTimeInterval(backoff)))
          backoff = min(step.kind == .visual ? 120 : 30, backoff * 1.65)
        }
        try complete(index, observed ? .verified : .blocked,
                     observed ? "Observed the approved condition." : (issue ?? "Condition has not been verified."))
      }
      record.currentStep = nil
    }
  }

  private func runAction(_ step: LiveObjective.Step, at index: Int) async throws {
    let commands = try record.approvedCommands(at: index)
    if record.steps[index].state == .dispatched {
      try checkpoint("Duplicate prevented", "Skipped uncertain action from interrupted step \(index + 1).")
      try complete(index, .inconclusive, "Check the previous action manually. It was not repeated.")
      return
    }
    while record.steps[index].command < commands.count {
      try await beforeAction()
      let action = commands[record.steps[index].command]
      record.steps[index].state = .dispatched
      try checkpoint("Dispatch intent", action.descriptor.id)
      let start = now
      services.takingInput(true)
      let result = await services.execute(action) { [weak self] id in
        guard let self, self.permitted, self.now >= self.plan.startsAt,
          self.record.currentStep == index, self.record.steps[index].state == .dispatched,
          self.record.pendingUntil.map({ $0 <= self.now }) ?? true else { return false }
        return step.allows(id, allowSystem: self.plan.allowSystem)
      }
      services.takingInput(false)
      try require()
      record.durations["Native actions", default: 0] += max(0, now.timeIntervalSince(start))
      record.counts["Native \(result.status.rawValue)", default: 0] += 1
      guard result.status == .verified else {
        let uncertain = result.status == .dispatched || result.status == .uncertain
        try complete(index, uncertain ? .inconclusive : .blocked, result.message)
        return
      }
      record.steps[index].command += 1
      record.steps[index].state = .pending
      try checkpoint("Verified action", action.descriptor.id)
    }
    try complete(index, .verified, "All actions verified.")
  }

  private func complete(_ index: Int, _ state: LiveLedger.StepState, _ note: String) throws {
    record.steps[index].state = state
    record.steps[index].reason = LiveFiles.safe(note)
    try checkpoint(state == .verified ? "Completed" : state == .inconclusive ? "Inconclusive" : "Blocked",
                   "Step \(index + 1) · " + note)
  }
}
