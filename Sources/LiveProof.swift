import AppKit
import FreefallClient
import FreefallCore

/// What macOS itself can say about a finished planner task. The app reads
/// these facts, never the model's process, and they outrank the model's own
/// verdict on a screenshot. Requests, text and titles stay in memory.
struct LiveProof: Equatable {
  enum Claim: Hashable, Sendable {
    case running(String, Bool), front(String), playing(String?, Bool)
    /// More (+1) or fewer (-1) tabs in the browser window, or windows of the
    /// app, that was in front at the start.
    case tabs(Int), windows(Int)
    case typed(String)
  }
  enum Verdict: Equatable { case confirmed, already, contradicted(String), unknown }
  enum Reading { case yes, no, unreadable }

  /// Nil is always "could not be read".
  struct Facts: Sendable {
    var running: [String: Bool] = [:]
    var front: [String: Bool] = [:]
    var playing: Bool?
    var tabs: Int?
    var windows: Int?
    /// How often the text is in the field that had the cursor at the start,
    /// and a hash of all it holds.
    var typed: Int?
    var content: Int?
  }

  var claims: [Claim] = []
  /// The claims are the whole request. Only then can they confirm it.
  var whole = false

  /// A later step that may undo an earlier one.
  private static let undone = try! NSRegularExpression(
    pattern: #"\b(?:quit|close|exit|kill|restart|relaunch|reopen|open|launch|start|leave)\b"#, options: .caseInsensitive)
  private static let play = try! NSRegularExpression(
    pattern: #"^(?:please )?play .+ (?:on|in|from|with|using) (?:the )?(spotify|apple music)(?: app)?$"#, options: .caseInsensitive)

  /// Only effects the request states plainly. A clause that is not one ends
  /// the reading: what follows may be content ("write to Bob and open ...").
  /// `drive`: input goes to the app in front, so an opened app comes forward.
  static func parse(_ text: String, drive: Bool = true) -> LiveProof {
    var proof = LiveProof()
    if case .actions(let actions) = LiveRouter.route(text) {
      proof.add(actions, drive: drive)
      return proof
    }
    guard let clauses = LiveRouter.plainClauses(text) else { return proof }
    if let lead = LiveRouter.directLead(text), case .url(let url)? = lead.last, LiveRouter.spotifyQuery(url) != nil {
      proof.claims = [.playing("Spotify", true)]
      return proof
    }
    if clauses.count == 1, let match = play.firstMatch(in: clauses[0], range: NSRange(clauses[0].startIndex..., in: clauses[0])),
       let name = Range(match.range(at: 1), in: clauses[0]) {
      proof.claims = [.playing(clauses[0][name].lowercased() == "spotify" ? "Spotify" : "Music", true)]
      return proof
    }
    var actions: [LiveAction] = [], rest = clauses[...]
    while let clause = rest.first, case .actions(let part) = LiveRouter.route(clause) {
      actions += part
      rest = rest.dropFirst()
    }
    proof.add(actions, drive: drive)
    guard !rest.isEmpty else { return proof }
    proof.whole = false
    let tail = rest.joined(separator: " ")
    if undone.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)) != nil { proof.claims = [] }
    // Which app is in front changes as the rest is done.
    proof.claims.removeAll { if case .running(_, true) = $0 { false } else { true } }
    return proof
  }

  private mutating func add(_ actions: [LiveAction], drive: Bool) {
    whole = !actions.isEmpty
    if actions.count == 1 {
      switch actions[0] {
      case .browser(.newTab): claims = [.tabs(1)]; return
      case .browser(.closeTab): claims = [.tabs(-1)]; return
      case .window(.newWindow): claims = [.windows(1)]; return
      case .window(.closeWindow): claims = [.windows(-1)]; return
      case .media(.play): claims = [.playing(nil, true)]; return
      case .media(.pause): claims = [.playing(nil, false)]; return
      case .insert(let text), .insertDraft(let text): claims = [.typed(text)]; return
      default: break
      }
    }
    var running: [String: Bool] = [:]
    for action in actions {
      let (name, open): (String, Bool)
      switch action {
      case .openApp(let app): (name, open) = (app, true)
      case .quitApp(let app): (name, open) = (app, false)
      default: whole = false; continue
      }
      // Closing an app's last window can quit it.
      if open, actions.contains(where: { [.window(.closeWindow), .browser(.closeTab)].contains($0) }) { continue }
      // In Background an app that runs may still need its window opened.
      if open, !drive, LiveRouter.isRunning(name) { whole = false }
      if let before = running[name], before != open {
        // "Quit and reopen Slack" ends as it began: running proves nothing.
        claims = []; whole = false
        return
      }
      running[name] = open
    }
    // Only as the whole request: a later part may open the app again.
    claims = running.sorted { $0.key < $1.key }.filter { $0.value || whole }.map { .running($0.key, $0.value) }
    if drive, whole, case .openApp(let name)? = actions.last { claims.append(.front(name)) }
  }

  static func read(_ claim: Claim, before: Facts?, now: Facts) -> Reading {
    func match(_ value: Bool?) -> Reading { value.map { $0 ? .yes : .no } ?? .unreadable }
    func moved(_ from: Int?, _ to: Int?, by step: Int) -> Reading {
      guard let from, let to else { return .unreadable }
      return to == from + step ? .yes : to == from ? .no : .unreadable
    }
    switch claim {
    case .running(let name, let open): return match(now.running[name].map { $0 == open })
    // The user may have gone to another app since.
    case .front(let name): return now.front[name] == true ? .yes : .unreadable
    case .playing(_, let on): return match(now.playing.map { $0 == on })
    case .tabs(let step): return moved(before?.tabs, now.tabs, by: step)
    case .windows(let step): return moved(before?.windows, now.windows, by: step)
    case .typed:
      guard let found = now.typed, let had = before?.typed else { return .unreadable }
      // Changed but without the text: the app may have rewritten or sent it.
      return found > had ? .yes : now.content == before?.content ? .no : .unreadable
    }
  }

  private static func changes(_ claim: Claim) -> Bool {
    switch claim {
    case .tabs, .windows, .typed: return true
    case .running, .front, .playing: return false
    }
  }

  func judge(before: Facts?, now: Facts) -> Verdict {
    let readings = claims.map { Self.read($0, before: before, now: now) }
    if let wrong = readings.firstIndex(of: .no) { return .contradicted(claims[wrong].denial) }
    guard whole, !claims.isEmpty, readings.allSatisfy({ $0 == .yes }), let before else { return .unknown }
    let had = claims.map { !Self.changes($0) ? Self.read($0, before: before, now: before) : .no }
    if had.allSatisfy({ $0 == .yes }) { return .already }
    // A start that could not be read may already have been so.
    return had.contains(.no) ? .confirmed : .unknown
  }

  static func unsure(_ place: String) -> String { "I’m not sure that worked. Check \(place) before trying again." }
}

extension LiveProof.Claim {
  /// Why the task is not done. Never the typed text.
  var denial: String {
    switch self {
    case .running(let name, true): return "\(name) isn’t open."
    case .running(let name, false): return "\(name) is still open. It may be asking about unsaved changes."
    case .front(let name): return "\(name) isn’t in front."
    case .playing(let name, true): return "\(name ?? "The player") isn’t playing."
    case .playing(let name, false): return "\(name ?? "The player") is still playing."
    case .tabs(let step): return step > 0 ? "No new tab opened." : "The tab is still open."
    case .windows(let step): return step > 0 ? "No new window opened." : "The window is still open."
    case .typed: return "Nothing was typed in the field."
    }
  }
}

extension LiveAction {
  /// What to look at when this action was sent but not proved.
  var toCheck: String {
    switch self {
    case .media(.brighter), .media(.dimmer): return "the screen brightness"
    case .media, .volume: return "the player"
    case .browser, .webSearch, .findOnPage, .url: return "the browser"
    case .finder, .findFile, .revealFile, .newFolder, .rename, .openFolder: return "the Finder window"
    case .edit, .insert, .insertDraft, .replaceSelection: return "the text"
    case .window: return "your windows"
    case .settings: return "System Settings"
    case .screenshot: return "where your screenshots are saved"
    case .openApp(let name), .quitApp(let name): return name
    default: return "the app"
    }
  }
}

/// One planner task's facts: read once before it acts, and again when it ends.
@MainActor final class LiveProofRun {
  let proof: LiveProof
  private let apps: LiveAppResolver
  private let app: NSRunningApplication?
  private var start: Task<Start, Never>?
  /// Nil until read. A reading that finished after the first action is no "before".
  private var before: LiveProof.Facts?
  private var acted = false

  private struct Start: @unchecked Sendable {
    var ids: [String: String] = [:]
    var player: String?
    var window: AXNode?
    var field: AXNode?
  }

  /// `app`: the one the request is about, which was in front when it was made.
  init(_ proof: LiveProof, apps: LiveAppResolver, app: NSRunningApplication?) {
    self.proof = proof
    self.apps = apps
    self.app = app
    guard !proof.claims.isEmpty else { return }
    start = Task { [weak self] in
      let start = await self?.locate() ?? Start()
      let facts = await self?.facts(start)
      if let self, !self.acted { self.before = facts }
      return start
    }
  }

  func started() async { _ = await start?.value }

  /// The planner is about to act: nothing read from here on is a "before".
  func acting() { acted = true }

  /// Waits (bounded) only while the facts say the effect is missing.
  func verdict() async -> LiveProof.Verdict {
    guard let start = await start?.value else { return .unknown }
    var result = LiveProof.Verdict.unknown
    _ = try? await LiveNative.until(1500) {
      result = proof.judge(before: before, now: await facts(start))
      if case .contradicted = result { return false }
      return true
    }
    return result
  }

  private func locate() async -> Start {
    var found = Start()
    for claim in proof.claims {
      switch claim {
      case .running(let name, _), .front(let name):
        guard found.ids[name] == nil else { continue }
        if let id = LiveNative.runningApps(name).first?.bundleIdentifier { found.ids[name] = id }
        else { found.ids[name] = await apps.application(name)?.id }
      case .playing(let name, _):
        found.player = switch name {
        case "Spotify": LiveNative.spotifyID
        case "Music": "com.apple.Music"
        // "Pause the video" may be about another app than the one open player.
        default: LiveNative.players.first { $0 == app?.bundleIdentifier }
        }
      case .tabs, .windows, .typed:
        guard AXIsProcessTrusted(), let pid = app?.processIdentifier else { continue }
        let root = AXNode.application(pid: pid)
        let nodes = try? await LiveNative.background { () -> Start in
          var part = Start()
          part.window = LiveNative.Target.focusedWindow(pid)
          part.field = LiveNative.Target.child(LiveNative.Target.bounded(root), kAXFocusedUIElementAttribute)
          return part
        }
        found.window = nodes?.window
        found.field = nodes?.field
      }
    }
    return found
  }

  private func facts(_ start: Start) async -> LiveProof.Facts {
    var facts = LiveProof.Facts()
    let front = NSWorkspace.shared.frontmostApplication
    for claim in proof.claims {
      switch claim {
      case .running(let name, _):
        guard let id = start.ids[name] else { continue }
        facts.running[name] = NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { !$0.isTerminated }
      case .front(let name):
        guard let id = start.ids[name], let front, front != .current else { continue }
        facts.front[name] = front.bundleIdentifier == id
      case .playing(let name, _):
        guard AXIsProcessTrusted(), let id = start.player,
              let player = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated })
        else { continue }
        let pid = player.processIdentifier
        let playing = try? await LiveNative.background {
          Self.playing(LiveNative.menu(pid, names: ["Playback", "Controls"]).filter(\.enabled).map(\.title),
                       sound: LiveNative.playsAudio(id, pid))
        }
        // "On Spotify" may be its web player: a quiet app counts only in front.
        facts.playing = playing == false && name != nil && !player.isActive ? nil : playing
      case .tabs:
        guard let window = start.window, let app, !app.isTerminated,
              LiveNative.browsers.contains(app.bundleIdentifier ?? "") else { continue }
        facts.tabs = try? await LiveNative.background {
          let bar = LiveNative.tabBar(window)
          return bar.strip?.tabs.count ?? (bar.hidden ? 1 : nil)
        }
      case .windows:
        // Another app in front: the request may have been about its windows.
        guard AXIsProcessTrusted(), let app, app.isActive, !app.isTerminated else { continue }
        let root = AXNode.application(pid: app.processIdentifier), window = start.window
        facts.windows = try? await LiveNative.background {
          // From full screen, a new window can open in another space, unlisted.
          window?.attr("AXFullScreen") as? Bool != false ? nil : (LiveNative.Target.bounded(root).attr(kAXWindowsAttribute) as? [AXUIElement])?.count
        }
      case .typed(let text):
        // The task's own field: in Background the user types elsewhere.
        guard AXIsProcessTrusted(), let field = start.field else { continue }
        let root = app.map { AXNode.application(pid: $0.processIdentifier) }
        let read = try? await LiveNative.background { () -> (Int, Int)? in
          // The cursor moved on: the text may be in another field.
          guard let root, let focus = LiveNative.Target.child(LiveNative.Target.bounded(root), kAXFocusedUIElementAttribute),
                CFEqual(focus.element, field.element) else { return nil }
          guard field.isText, !field.isSecure, LiveNative.editorRange(field) != nil, let value = field.value,
                value.utf16.count <= 200_000 else { return nil }
          return (Self.count(text, in: value), value.hashValue)
        }
        if let read { (facts.typed, facts.content) = read }
      }
    }
    return facts
  }

  /// The player's menu and its sound must agree: sound goes on for a moment
  /// after a pause, and a menu can be a step behind.
  nonisolated static func playing(_ titles: [String], sound: Bool?) -> Bool? {
    let shows = titles.contains("Pause") ? true : titles.contains { ["Play", "Resume"].contains($0) } ? false : nil
    return shows == sound ? shows : nil
  }

  /// Straight and curly quotes, letter case and line ends are the same text.
  nonisolated static func count(_ text: String, in value: String) -> Int {
    func plain(_ text: String) -> String {
      var out = text.lowercased()
      for (curly, straight) in [("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""), ("\r\n", "\n"), ("\u{a0}", " ")] {
        out = out.replacingOccurrences(of: curly, with: straight)
      }
      return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let wanted = plain(text)
    return wanted.isEmpty ? 0 : plain(value).components(separatedBy: wanted).count - 1
  }
}

extension LiveProof {
  static func check() {
    let running = LiveRouter.isRunning
    LiveRouter.isRunning = { ["Slack", "Notes"].contains($0) }
    defer { LiveRouter.isRunning = running }
    func claims(_ text: String, drive: Bool = true) -> [Claim] { parse(text, drive: drive).claims }

    // Only a request whose every part is a plain effect is covered whole.
    precondition(parse("Open Notes") == LiveProof(claims: [.running("Notes", true), .front("Notes")], whole: true))
    precondition(parse("Open Calendar", drive: false) == LiveProof(claims: [.running("Calendar", true)], whole: true))
    // It runs, but may still need a window: that alone is not "already open".
    precondition(parse("Open Notes", drive: false) == LiveProof(claims: [.running("Notes", true)], whole: false))
    precondition(parse("Quit Slack and open Notes") == LiveProof(claims: [.running("Notes", true), .running("Slack", false), .front("Notes")], whole: true))
    precondition(parse("Quit Slack") == LiveProof(claims: [.running("Slack", false)], whole: true))
    precondition(parse("Open a new tab") == LiveProof(claims: [.tabs(1)], whole: true))
    precondition(parse("Close this window") == LiveProof(claims: [.windows(-1)], whole: true))
    precondition(parse("Pause the music") == LiveProof(claims: [.playing(nil, false)], whole: true))
    precondition(parse("Type \"see you at noon\"") == LiveProof(claims: [.typed("see you at noon")], whole: true))
    let part = parse("Open Notes and find my packing list")
    precondition(part == LiveProof(claims: [.running("Notes", true)], whole: false), "\(part)")
    precondition(parse("Play Radiohead on Spotify") == LiveProof(claims: [.playing("Spotify", true)], whole: false))
    // No claim from content, a condition, a negation, or a step undone later.
    for text in ["Write to Bob that I will open Notes", "Open Notes if Slack is closed", "Don't open Notes",
                 "Open Notes, find my packing list and then quit it", "Close Slack and reopen it",
                 "Close the Notes window", "Close the Notes window and find my packing list",
                 "Quit Slack and go to nytimes.com", "Quit Slack and play jazz", "Find the blue button", "Reply to Ana, and open Notes", "Open Notes?"] {
      precondition(claims(text).isEmpty && !parse(text).whole, text)
    }

    // Each fact: true, false, unreadable.
    func facts(_ set: (inout Facts) -> Void) -> Facts { var f = Facts(); set(&f); return f }
    let was = facts { $0.running = ["A": false]; $0.front = ["A": false]; $0.playing = false; $0.tabs = 3; $0.windows = 2; $0.typed = 1; $0.content = 7 }
    let cases: [(Claim, Facts, Facts)] = [
      (.running("A", true), facts { $0.running = ["A": true] }, facts { $0.running = ["A": false] }),
      (.running("A", false), facts { $0.running = ["A": false] }, facts { $0.running = ["A": true] }),
      (.playing(nil, true), facts { $0.playing = true }, facts { $0.playing = false }),
      (.playing(nil, false), facts { $0.playing = false }, facts { $0.playing = true }),
      (.tabs(1), facts { $0.tabs = 4 }, facts { $0.tabs = 3 }),
      (.tabs(-1), facts { $0.tabs = 2 }, facts { $0.tabs = 3 }),
      (.windows(1), facts { $0.windows = 3 }, facts { $0.windows = 2 }),
      (.windows(-1), facts { $0.windows = 1 }, facts { $0.windows = 2 }),
      (.typed("x"), facts { $0.typed = 2; $0.content = 8 }, facts { $0.typed = 1; $0.content = 7 }),
    ]
    for (claim, yes, no) in cases {
      precondition(read(claim, before: was, now: yes) == .yes, "\(claim)")
      precondition(read(claim, before: was, now: no) == .no, "\(claim)")
      precondition(read(claim, before: was, now: Facts()) == .unreadable, "\(claim)")
      let whole = LiveProof(claims: [claim], whole: true), some = LiveProof(claims: [claim], whole: false)
      // Missing: said so, even for one part. Unreadable: the model's verdict stands.
      precondition(whole.judge(before: was, now: no) == .contradicted(claim.denial))
      precondition(some.judge(before: was, now: no) == .contradicted(claim.denial))
      precondition(whole.judge(before: was, now: Facts()) == .unknown)
      // One part of a longer request never ends it, nor does an effect with no "before".
      precondition(some.judge(before: was, now: yes) == .unknown && whole.judge(before: nil, now: yes) == .unknown)
    }
    let open = LiveProof(claims: [.running("A", true), .front("A")], whole: true)
    let there = facts { $0.running = ["A": true]; $0.front = ["A": true] }
    precondition(open.judge(before: was, now: there) == .confirmed)
    precondition(open.judge(before: there, now: there) == .already)
    precondition(open.judge(before: Facts(), now: there) == .unknown)
    // The user went to another app: neither done nor failed.
    let away = facts { $0.running = ["A": true]; $0.front = ["A": false] }
    precondition(open.judge(before: was, now: away) == .unknown)
    // The field changed, but not to the text as asked for: it may have been sent or corrected.
    precondition(read(.typed("x"), before: was, now: facts { $0.typed = 0; $0.content = 8 }) == .unreadable)
    precondition(read(.typed("x"), before: nil, now: facts { $0.typed = 5; $0.content = 8 }) == .unreadable)
    precondition(!Claim.typed("private words").denial.contains("private"))

    precondition(LiveProofRun.playing(["Pause", "Next"], sound: true) == true && LiveProofRun.playing(["Play"], sound: false) == false)
    for (titles, sound) in [(["Play"], true), (["Pause"], false), (["Play"], nil), ([], true), ([], nil)] as [([String], Bool?)] {
      precondition(LiveProofRun.playing(titles, sound: sound) == nil)
    }
    precondition(LiveProofRun.count("I'm here", in: "Well, I’m here. i'm here") == 2 && LiveProofRun.count("here", in: "") == 0)
    print("Planner proof checks passed")
  }
}
