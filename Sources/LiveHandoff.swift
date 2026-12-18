import Darwin
import Foundation

/// A report is a view of recorded progress. No command, conversation, billing
/// service or model is consulted. The local queue files are evidence only.
struct LiveHandoff {
  let record: LiveLedger
  let now: Date
  let waitingSince: Date?
  let report: URL
  private var plan: LiveObjective { record.objective }

  func markdown() -> String {
    let start = record.queuePlan?.start ?? max(plan.startsAt, record.created)
    var rows = ["# Sidekick Live · \(text(plan.title))", "",
      "**\(record.status.rawValue.capitalized)** · \(duration(now.timeIntervalSince(start))) elapsed · Updated \(date(now))",
      "", "Approved window · \(date(plan.startsAt)) – \(date(plan.endsAt)) (\(TimeZone.current.identifier))", ""]
    var next = [String]()
    if let flow = plan.workflow {
      rows += queue(flow, next: &next)
    } else {
      let verified = record.steps.filter { $0.state == .verified }.count
      rows += ["**\(verified)/\(record.steps.count) steps verified** · Pass \(record.cycle)", "", text(record.summary), ""]
      for (index, step) in record.steps.enumerated() {
        rows.append("- Step \(index + 1) · \(plan.steps[index].kind.rawValue) · \(step.state.rawValue)" +
          (step.reason.map { " · " + text($0) } ?? ""))
        if step.state == .dispatched || step.state == .inconclusive {
          next.append("Check the result of step \(index + 1) before trying it again.")
        } else if step.state == .blocked {
          next.append("Resolve the blocker at step \(index + 1) before continuing its dependent steps.")
        }
      }
    }
    rows += reliability()
    rows += ["## Local records", "", "- Handoff · \(path(report))", "- Event timeline · `events.jsonl` beside this report"]
    if !next.isEmpty {
      rows += ["", "## Next priorities", ""] + next.prefix(4).enumerated().map { "\($0.offset + 1). \($0.element)" }
    }
    return rows.joined(separator: "\n") + "\n"
  }

  private enum Group: String, CaseIterable {
    case ready = "🟢 Ready for approval", review = "🟡 Review", blocked = "🔴 Blocked"
    case unchanged = "⚪ Unchanged", unfinished = "In progress or interrupted", pending = "Unstarted"
  }

  private struct Item: Decodable {
    struct Pass: Decodable { let status, head: String }
    let session, repo, status, base, head, summary: String
    let minutes: Double
    let passes: [Pass]
    let shots: [String]?

    /// A later unchanged pass can retain the earlier ready/review status.
    /// Count revisions, never repeated visits, when identifying new work.
    var change: Int? {
      guard head != base else { return nil }
      return passes.indices.last { i in
        ["ready", "review"].contains(passes[i].status) &&
          passes[i].head != (i == 0 ? base : passes[i-1].head)
      }.map { $0 + 1 }
    }
  }

  private func queue(_ flow: LiveObjective.Workflow, next: inout [String]) -> [String] {
    let folder = sessionFolder(flow)
    var groups = [Group: [String]]()
    var reviewed = 0, passes = 0, candidates = 0
    var priorities = [Group: [String]]()
    for route in flow.routes {
      let id = route.item
      let result = record.targets[id] ?? .init()
      let active = record.visit?.slot.repo == id
      let audit = record.audits?[id]
      let local = folder?.appending(path: id)
      let item = local.flatMap { checkpoint($0, id, result) }
      let matched = item.map { item in
        !result.gap && (result.verifiedHead.map { $0 == item.head } ?? (result.lastStatus != "ready")) &&
          audit?.hasPrefix("Verified · \(item.head.prefix(12)) · ") == true
      } == true
      let checked = matched && !active
      let group: Group
      if active { group = .unfinished }
      else if result.passes == 0 { group = .pending }
      else if result.lastStatus == "blocked" { group = .blocked }
      else if checked && result.lastStatus == "ready" && item?.change != nil { group = .ready }
      else if checked && result.lastStatus == "unchanged" && item?.change == nil { group = .unchanged }
      else { group = .review }
      if result.passes > 0 { reviewed += 1; passes += result.passes }
      if checked && item?.change != nil && (group == .ready || group == .review) { candidates += 1 }

      var lines = ["- **\(id)** · \(result.passes) completed \(result.passes == 1 ? "pass" : "passes")" +
        (item.map { " · \(duration($0.minutes * 60)) recorded" } ?? "")]
      if let item, let change = item.change {
        let revision = "`\(item.base.prefix(12))` → `\(item.head.prefix(12))`"
        let prefix = "Pass \(change) — "
        let note = item.summary.components(separatedBy: "\n").first { $0.hasPrefix(prefix) }
        let label = change < result.passes ? "Earlier change on pass \(change)" : "Local change"
        let summary = change == result.passes ? result.summary : note.map { String($0.dropFirst(prefix.count)) }
        lines.append("  - \(label) · \(revision)" + (summary.map { " · " + brief($0) } ?? ""))
      } else if let item, !item.head.isEmpty {
        lines.append("  - Snapshot · `\(item.base.prefix(12))` · No new revision recorded.")
      }
      if result.passes > 0 {
        let label = result.closingReview == result.passes ? "Closing review" : "Last pass"
        if item?.change != result.passes { lines.append("  - \(label) · \(brief(result.summary))") }
        lines += ["  - Reported checks · \(brief(result.tests))", "  - Risks and follow-up · \(brief(result.risks))"]
        if audit?.hasPrefix("Verified · ") == true && !matched {
          lines.append("  - The audit has no matching revision. Recheck before approval.")
        } else if let audit { lines.append("  - Audit · \(text(audit))") }
        else if group != .blocked { lines.append("  - Checkout audit unavailable. Review the local evidence.") }
        if let item, let local {
          let files = evidence(in: local, item: item, ticket: result.previousTicket)
          if !files.isEmpty { lines.append("  - Files · " + files.map { "`\($0)`" }.joined(separator: " · ")) }
        } else { lines.append("  - No matching local checkpoint. Confirm the revision before approval.") }
      } else if let problem = record.skipped[id] {
        lines.append("  - \(text(problem))")
      } else if result.lastStatus == "Historical only" {
        lines.append("  - Earlier session only. No new result recorded.")
      }
      groups[group, default: []].append(lines.joined(separator: "\n"))
      priorities[group, default: []].append(id)
    }

    var rows = ["**\(reviewed)/\(flow.routes.count) reviewed** · \(passes) completed \(passes == 1 ? "pass" : "passes") · \(candidates) with audited changes · \(groups[.ready]?.count ?? 0) ready · \(groups[.pending]?.count ?? 0) unstarted", "",
      cost(folder), ""]
    if let visit = record.visit {
      rows += ["**Open assignment** · \(visit.slot.repo) · Pass \(visit.slot.pass)", ""]
      if let delivery = visit.delivery {
        rows += ["Outstanding receipt · `\(text(delivery.target.ticket))` · \(delivery.status.rawValue)", ""]
        next.append("Reconcile the existing ticket for \(visit.slot.repo) against its local evidence. Do not resend it.")
      } else { next.append("Inspect preserved work in \(visit.slot.repo) before starting another pass.") }
    }
    for (group, action) in [(Group.blocked, "Resolve the recorded blockers for"), (.review, "Inspect the diff and rerun missing or failed checks for"),
      (.pending, "Check access and establish a baseline for"), (.ready, "Review the local changes before approving")] {
      if let ids = priorities[group] { next.append(action + " " + ids.joined(separator: ", ") + ".") }
    }
    if let ready = priorities[.ready]?.first, record.visit == nil {
      rows += ["**Next** · Start with the local diff and test evidence for \(ready).", ""]
    } else if let first = next.first { rows += ["**Next** · " + first, ""] }
    rows += ["## Approval queue", "",
      "These are local results. Ready candidates still need approval. A later unchanged pass adds no new fix.", ""]
    if let folder {
      rows += ["Project folders · \(path(folder))", "",
        "Open each project’s folder below this location. See `report.json` for all passes, `work/` for local history and `changes.bundle` for packaged revisions, when available.", ""]
      if let url = record.remoteReport, url.path == folder.appending(path: "report.md").path, regular(url) {
        rows += ["Detailed queue report · \(path(url))", ""]
      }
    }
    for group in Group.allCases {
      let entries = groups[group] ?? []
      if entries.isEmpty && (group == .pending || group == .unfinished) { continue }
      rows += ["### \(group.rawValue) · \(entries.count)", ""]
      if !entries.isEmpty { rows += entries + [""] }
    }
    return rows
  }

  private func sessionFolder(_ flow: LiveObjective.Workflow) -> URL? {
    guard let queue = flow.queue, let saved = record.queuePlan, saved.repos == queue.repos,
      saved.session.wholeMatch(of: #/[0-9]{8}-[0-9]{6}/#) != nil,
      queue.root.appending(path: queue.script.lastPathComponent).path == flow.script else { return nil }
    return queue.root.appending(path: "inbox/" + saved.session)
  }

  private func checkpoint(_ folder: URL, _ id: String, _ result: LiveLedger.TargetState) -> Item? {
    guard result.passes > 0, let data = try? LiveFiles.read(folder.appending(path: "report.json"), limit: 200_000),
      let item = try? JSONDecoder().decode(Item.self, from: data),
      item.session == record.queuePlan?.session, item.repo == id, item.status == result.lastStatus,
      item.passes.count == result.passes, let last = item.passes.last, last.head == item.head,
      last.status == item.status || (last.status == "unchanged" && ["ready", "review"].contains(item.status)),
      last.status != "unchanged" || item.head == (item.passes.dropLast().last?.head ?? item.base),
      item.minutes >= 0, item.minutes <= 366 * 86400 / 60,
      [item.base, item.head].allSatisfy({ ($0.isEmpty && item.status == "blocked") ||
        ($0.count == 40 || $0.count == 64) && $0.allSatisfy(\.isHexDigit) })
    else { return nil }
    return item
  }

  // Only name evidence from this visit, in its own directory. Never copy the
  // file contents, embed images or follow paths supplied by a conversation.
  private func evidence(in folder: URL, item: Item, ticket: String?) -> [String] {
    struct Evidence: Decodable {
      let item, ticket, head: String
      let pass: Int
      let artifacts: [String]
    }
    var names = [String]()
    if let ticket, UUID(uuidString: ticket) != nil,
      let data = try? LiveFiles.read(folder.appending(path: "Evidence-\(ticket).json"), limit: 32_000),
      let proof = try? JSONDecoder().decode(Evidence.self, from: data), proof.item == item.repo,
      proof.ticket == ticket, proof.pass == item.passes.count, proof.head == item.head {
      names += proof.artifacts.prefix(16)
    }
    names += (item.shots ?? []).prefix(30)
    return Array(names.filter { name in
      name.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_ .-]{0,110}\.(?:md|txt|log|png)/#) != nil &&
        LiveFiles.safe(name) == name && regular(folder.appending(path: name))
    }.sorted { $0.hasSuffix(".png") && !$1.hasSuffix(".png") }.prefix(3))
  }

  private func regular(_ url: URL) -> Bool {
    var st = stat()
    return url.resolvingSymlinksInPath().path == url.standardizedFileURL.path &&
      lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && st.st_nlink == 1 &&
      st.st_uid == getuid() && st.st_size > 0
  }

  private func cost(_ folder: URL?) -> String {
    struct Cost: Decodable { let usd, basis, credits: String? }
    let unknown = "**Incremental cost unavailable.** This session lacks a billed total or enough usage and pricing data to calculate one."
    guard let folder, let url = record.remoteReport, url.path == folder.appending(path: "report.md").path, regular(url),
      let data = try? LiveFiles.read(folder.appending(path: "cost.json"), limit: 1_024),
      let cost = try? JSONDecoder().decode(Cost.self, from: data) else { return unknown }
    func number(_ value: String?) -> String? {
      value.flatMap { $0.wholeMatch(of: #/[0-9]{1,12}(?:\.[0-9]{1,8})?/#) == nil ? nil : $0 }
    }
    let credits = number(cost.credits).map { " Queue total · \($0) credits." } ?? ""
    guard let amount = number(cost.usd), let basis = cost.basis, ["billed", "estimated"].contains(basis)
    else { return unknown + credits }
    return "**Incremental cost** · $\(amount) USD (\(basis), recorded by the local queue)." + credits
  }

  private func reliability() -> [String] {
    let wall = record.durations["Session", default: 0]
    let waiting = record.durations["Waiting", default: 0] + max(0, now.timeIntervalSince(waitingSince ?? now))
    let peak = record.peakMLXMiB > 0 ? "\(record.peakMLXMiB) MiB" : "unavailable"
    var rows = ["## Sidekick reliability", "",
      "\(duration(wall)) monitored · \(duration(waiting)) waiting · \(duration(wall - waiting)) outside waits", "",
      String(format: "Host CPU %.2f s · process peak %.1f MiB · observed MLX peak %@ · GPU utilization unavailable",
        record.durations["Host CPU", default: 0], record.peakRSSMiB, peak), ""]
    let counters = ["Verified action", "Sent", "Receipt", "Evidence", "Audit", "Blocked", "Inconclusive",
      "Retry", "Navigation", "Insertion failure", "Missed receipt", "Duplicate prevented", "Uncertain",
      "Recovery", "Intervention", "Suspended", "Human input", "History gap", "Loop prevented",
      "Fallback", "Local reasoning", "Observations", "Visual inference", "Reused image"]
      .compactMap { key in record.counts[key].map { "\(key) \($0)" } }
    let spans = record.durations.keys.sorted().filter { !["Session", "Waiting", "Host CPU"].contains($0) }
    if !counters.isEmpty { rows += [counters.joined(separator: " · "), ""] }
    if !spans.isEmpty { rows += [spans.map { "\(text($0)) \(duration(record.durations[$0] ?? 0))" }.joined(separator: " · "), ""] }
    if record.counts["Navigation", default: 0] + record.counts["Insertion failure", default: 0] > 0 {
      rows += ["Check destination labels and focus before another run.", ""]
    }
    if !record.incidents.isEmpty {
      rows += ["### Recent issues and recovery", ""]
      rows += record.incidents.suffix(5).map { "- \(date($0.when)) · \(text($0.kind)) · \(text($0.note))" }
      rows.append("")
    }
    return rows
  }

  private func date(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }
  private func duration(_ seconds: Double) -> String {
    let n = Int(max(0, seconds))
    if n < 60 { return String(format: "%.1f s", max(0, seconds)) }
    return n < 3600 ? "\(n/60)m \(n%60)s" : "\(n/3600)h \(n%3600/60)m"
  }
  private func path(_ url: URL) -> String {
    let value = (url.path as NSString).abbreviatingWithTildeInPath
    return LiveFiles.reviewable(value) && !value.contains("`") ? "`\(value)`" : "See the approved local folder."
  }
  private func brief(_ value: String) -> String {
    var seen = Set<String>()
    let safe = LiveFiles.safe(value, max: 1_000)
    let parts = safe.components(separatedBy: " · ").filter { !$0.isEmpty && seen.insert($0).inserted }
    guard !parts.isEmpty else { return "Not recorded." }
    let line = parts.joined(separator: " · ")
    return line.count <= 300 ? text(line) : text(String(line.prefix(145))) + " … " + text(String(line.suffix(145)))
  }
  private func text(_ value: String) -> String {
    LiveFiles.safe(value, max: 360).replacingOccurrences(of: #"([\\`*_{}\[\]<>|~])"#, with: #"\\$1"#, options: .regularExpression)
  }
}
