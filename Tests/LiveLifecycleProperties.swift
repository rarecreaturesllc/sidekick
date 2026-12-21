// Template for LiveLifecycleProperties.py. No AppKit and no scheduled jobs.
import Foundation
import CoreGraphics

final class Task {
  var cancelled = false
  init(_ job: @escaping @MainActor () async -> Void) {}
  func cancel() { cancelled = true }
  static var isCancelled: Bool { fatalError() }
  static func sleep(for duration: Duration) async throws { fatalError() }
}
enum AVCaptureDevice {
  enum Media { case audio }
  enum Status { case denied, restricted }
  static func authorizationStatus(for media: Media) -> Status { fatalError() }
}

final class Live {
  var active = false, listening = false, builtIn = false, checkingFromSettings = false
  var status = "Paused", listeningIssue: String?, emergency = true
  var models = Models()
  struct Models { var isReady = false }
  var canListen: Bool { listeningIssue == nil }
  func ensureEmergencyStop() -> Bool { emergency }
  // @refresh
}

final class App {
  let live = Live()
  var session: App { self }
  var companion: App { self }
  var liveMode = true, continuous = false, busy = false, prepared = true
  var panel: Int?, resumeListening: Task?, replies = [String](), starts = 0, hides = 0
  func toggle() { starts += 1 }
  func reply(_ text: String) { replies.append(text) }
  func hideReply() { hides += 1 }
  func stopActivity() { fatalError() }
  // @start

  static func check() {
    for mask in 0..<512 {
      func bit(_ n: Int) -> Bool { mask & (1 << n) != 0 }
      let app = App()
      app.liveMode = bit(0); app.continuous = bit(1); app.busy = bit(2)
      app.live.checkingFromSettings = bit(3); app.prepared = bit(4)
      app.live.listeningIssue = bit(5) ? "Denied" : nil
      app.live.emergency = bit(6); app.live.active = bit(7); app.panel = bit(8) ? 1 : nil
      let requested = app.liveMode && !app.continuous && !app.busy && !app.live.checkingFromSettings
      let missing = requested && !bit(4)
      let accepted = requested && app.prepared && !bit(5) && app.live.emergency
      let setup = "Finish voice setup to start Live."
      for _ in 0..<2 { app.startListening() }
      precondition(app.live.status == (missing ? setup : accepted && !bit(7) ? "Ready" : "Paused"))
      precondition(app.starts == (accepted ? 1 : 0) && app.hides == app.starts)
      precondition(app.continuous == (accepted || bit(1)))
      if missing { precondition(app.replies == (bit(8) ? [setup, setup] : [])) }
    }
  }
}

struct BubbleLayout { let edge: CGFloat, small: Bool, scale: CGFloat = 1 }
struct CompanionReply {
  let scale: CGFloat, text: String, expanded: Bool
  let toggle: () -> Void, close: () -> Void, hover: (Bool) -> Void
}
final class NSHostingView {
  let rootView: CompanionReply, fittingSize = CGSize.zero
  var sizingOptions = [Int]()
  init(rootView: CompanionReply) { self.rootView = rootView }
}
final class Panel {
  struct Screen { let visibleFrame = CGRect.zero }
  var contentView: NSHostingView?, screen: Screen? = Screen(), isVisible = false
  func setContentSize(_ size: CGSize) {}
  func orderFrontRegardless() { isVisible = true }
  func orderOut(_ sender: Any?) { isVisible = false }
}
final class Companion {
  let avatar = Panel(), response = Panel(), frame = CGRect.zero
  var replyTimer: Task?, replyText = "", replyRevision = UUID(), replyExpanded = false
  func placeReply(_ bounds: CGRect) {}
  // @replies

  static func check() {
    for reopen in [false, true] {
      for event in 0..<4 {
        let c = Companion()
        c.reply("first")
        let stale = c.response.contentView!.rootView
        if reopen { c.hideReply() }
        c.reply(reopen ? "first" : "replacement")
        let current = c.response.contentView!, timer = c.replyTimer!
        [stale.close, stale.toggle, { stale.hover(true) }, { stale.hover(false) }][event]()
        precondition(c.response.contentView === current && c.response.isVisible)
        precondition(c.replyTimer === timer && !timer.cancelled)
        current.rootView.hover(true)
        precondition(timer.cancelled)
        current.rootView.hover(false)
        precondition(c.replyTimer !== timer && c.replyTimer?.cancelled == false)
        current.rootView.toggle()
        precondition(c.response.contentView!.rootView.expanded)
        if reopen { c.response.contentView!.rootView.close() }
        else {
          c.avatar.screen = nil
          c.reply("cannot display")
        }
        precondition(!c.response.isVisible && c.replyTimer == nil)
      }
    }
  }
}

enum Capture {
  // @limit
}
protocol View {}
enum Style {
  case semibold, rounded
  static func system(size: Int, weight: Style, design: Style) -> Style { weight }
}
final class Text: View {
  let title: String
  var label = "", value = ""
  init(_ title: String) { self.title = title }
  func font(_ style: Style) -> Text { self }
  func monospacedDigit() -> Text { self }
  func foregroundStyle(_ color: Int) -> Text { self }
  func accessibilityLabel(_ s: String) -> Text { label = s; return self }
  func accessibilityValue(_ s: String) -> Text { value = s; return self }
  func help(_ s: String) -> Text { self }
}
struct Clock {
  let live: Bool, scheme = (critical: 0, text: 1)
  // @elapsed

  func check() {
    for t in 0...Capture.maximumSeconds + 1 {
      let text = elapsed(t) as! Text
      if live || t < Capture.maximumSeconds - 30 {
        precondition(text.label == "Listening" && text.title == String(format: "%d:%02d", t / 60, t % 60))
        precondition(text.value == "\(t / 60) minutes, \(t % 60) seconds")
      } else {
        let n = max(0, Capture.maximumSeconds - t)
        precondition(text.label == "Recording ends in" && text.title == "\(n)s left" && text.value == "\(n) seconds")
      }
    }
  }
}

/// What a finished planner task is called, from the real failure tracking.
final class Turn {
  // @ending
  static let repeatedFailureLimit = 3
  // @limits

  struct Parsed { let isGuideSafe: Bool }
  struct Command { let line: String }
  struct Result { let ok: Bool; var error: String? }
  typealias Streak = (line: Int, verb: String, code: String, count: Int)
  var actionFailed = false, actionSent = false, failureStreak: Streak?

  static func waitsForUser(_ code: String) -> Bool { code == "user_active" || code == "user_active_partial" }

  func record(_ line: String, _ error: String? = nil) {
    let command = Command(line: line), result = Result(ok: error == nil, error: error)
    let verb = String(line.prefix { $0 != " " }), parsed: Parsed? = Parsed(isGuideSafe: verb == "say")
    // @tracking
  }

  func ending(_ confirmed: Bool, click: Bool = false, input: Bool = false, looped: Bool = false) -> PlannerEnding {
    Self.plannerEnding(confirmed: confirmed, needsInput: input, clickSent: click, sent: actionSent,
                       failed: actionFailed, looped: looped)
  }

  static func check() {
    for lines in [[("click 1 1", "stale_target"), ("click 1 1", nil)], [("click 1 1", nil), ("click 1 1", "user_active")],
                  [("click 1 1", nil), ("type a", "user_active_partial")]] as [[(String, String?)]] {
      let turn = Turn()
      for (line, error) in lines { turn.record(line, error) }
      // A retry or his own typing is never reported as a failure.
      precondition(turn.ending(true) == .done && turn.ending(true, looped: true) == .done)
      precondition(turn.ending(true, input: true) == .needsInput)
      // Unconfirmed is never done.
      precondition(turn.ending(false) == .stepsSent && turn.ending(false, click: true) == .clickSent)
      precondition(turn.ending(false, looped: true) == .repeated)
    }
    let failed = Turn()
    failed.record("click 1 1"); failed.record("click 2 2", "ax_failed"); failed.record("say hi")
    precondition(failed.ending(false) == .unfinished && failed.ending(false, click: true) == .unfinished)
    precondition(Turn().ending(false) == .unfinished)
    // A line too late for its screen never ends the turn before the planner judges it.
    for count in 1..<9 {
      precondition(endsTurn(failures: count, code: "ax_failed") == (count >= 3))
      precondition(!endsTurn(failures: count, code: "stale_target"))
    }
  }
}

enum LiveGuard {
  static let pauseIdle = 0.05, pauseNotice = 0.2, pauseLimit = 0.8
  static let waitingForPause = "Waiting for you to pause"
}

/// The real wait, with the user's last input as a closure.
@MainActor final class Pause {
  typealias Task<S: Sendable, F: Error> = _Concurrency.Task<S, F>
  final class Guard { var userIdle = 0.0 }
  let guardrail = Guard()
  var operationID = UUID(), status = "Working", actionHint = "Closing window"
  func showAction(_ label: String) { actionHint = label }

  // @pause

  func quiet() -> Bool { status == "Working" && actionHint == "Closing window" }

  static func check() async {
    // Short: nothing shows. Long: it says so, then clears when the step goes ahead.
    for (busy, shows) in [(0.06, false), (0.5, true)] {
      let p = Pause()
      let wait = Task { await p.waitForUserPause(p.operationID) }
      try? await Task.sleep(for: .seconds(busy))
      precondition(p.quiet() != shows && (p.status == LiveGuard.waitingForPause) == shows)
      p.guardrail.userIdle = 1
      let done = await wait.value
      precondition(done && p.quiet())
    }
    // It runs out only at the limit, and still says why.
    let p = Pause()
    let start = ContinuousClock.now
    let done = await p.waitForUserPause(p.operationID)
    precondition(!done && ContinuousClock.now - start >= .seconds(LiveGuard.pauseLimit) && p.status == LiveGuard.waitingForPause)
    // Stop ends it at once and keeps its own status.
    let s = Pause()
    let wait = Task { await s.waitForUserPause(s.operationID) }
    try? await Task.sleep(for: .seconds(0.4))
    s.operationID = UUID(); s.status = "Stopped"; s.actionHint = ""
    s.guardrail.userIdle = 1
    let stopped = ContinuousClock.now
    wait.cancel()
    let went = await wait.value
    precondition(!went && ContinuousClock.now - stopped < .seconds(0.3) && s.status == "Stopped" && s.actionHint.isEmpty)
  }
}

// @sends

/// One send per message he asks for, over every order of results.
enum Sends {
  static func check() {
    typealias Part = LiveIntent.Part
    func step(_ parts: [Part], _ request: String, target: LiveEffect? = nil, names: [String] = [],
              dialog: String? = nil, front: String? = nil) -> LiveSends.Step {
      LiveSends.step(parts, request: request, returnTarget: target, returnNames: names, returnDialog: dialog, front: front)
    }
    func on(_ kind: String, _ role: String, _ name: String) -> [Part] {
      [Part(kind: kind, role: role, names: [name], dialog: "", in_dialog: false)]
    }
    let chord = [Part(kind: "key", rule: "sends", keys: ["cmd", "return"])]
    let review = [Part(kind: "return_review")]
    for (got, want) in [
      (step(on("target", "button", "Send"), "send it"), .sends), (step(chord, "send it"), .sends),
      (step(chord + on("return_field", "textarea", "Message Body"), "send it"), .sends),
      (step(on("return_field", "textarea", "Message"), "send it"), .sends),
      (step(review, "text Mom I'm late", target: .send, names: ["iMessage"]), .sends),
      (step(review, "send it", target: .send), .sends),
      (step(review, "send it", target: .send, names: ["Search"], dialog: "Send?"), .sends),
      (step(on("target", "button", "Post"), "post it"), .sends),
      (step(on("target", "button", "Reply"), "reply to Bob saying yes"), .opens),
      (step(on("target", "button", "Reply All"), "reply to Bob saying yes"), .opens),
      (step(on("target", "button", "Send Reply"), "reply to Bob saying yes"), .sends),
      (step(on("target", "textarea", "Post your reply"), "post a reply"), .none),
      (step(on("return_field", "textarea", "Message Body"), "send it"), .none),
      (step(on("return_field", "textfield", "Subject"), "send it"), .none),
      (step(review, "find Bob and send it", target: .send, names: ["Search"]), .none),
      (step(on("return_field", "textfield", "untitled folder"), "rename that to X and send it"), .none),
      (step(on("target", "button", "Forward"), "go forward", front: "Safari"), .none),
      (step([Part(kind: "focus_unknown", rule: "typed")], "send it", target: .send), .none),
      (step([Part(kind: "key", rule: "closes", keys: ["cmd", "w"])], "close it"), .none),
    ] as [(LiveSends.Step, LiveSends.Step)] { precondition(got == want, "\(got) \(want)") }
    for (request, want) in [
      ("send it", 1), ("send", 1), ("send them", 1), ("reply to Bob and send it", 1),
      ("type hello and send it to Bob", 1), ("message Bob saying hi", 1), ("message Bob saying hi and send it", 1),
      ("send a message to Bob and send the message", 1), ("reply to Bob and send the message", 1),
      ("send Bob a note saying I called 3 times", 1), ("send Bob a note saying send 4 emails", 1),
      ("reply to Bob: send Alice 5 emails", 1), ("send Bob \"send it twice\"", 1), ("send 3 photos to Bob", 1),
      ("send Bob 1 message", 1),
      ("reply all", 1), ("reply all saying thanks", 1), ("text Mom that I and Dad are late", 1),
      ("text Mom I'm late", 1), ("text Mom everyone is late", 1), ("text Mom and I'll be late", 1),
      ("text Bob Smith hi", 1), ("send all the photos to Bob", 1), ("post hello and submit the post", 1),
      ("text Mom and Dad I'm late", 2), ("text Bob hi, then text Alice hello", 2), ("send Bob and Alice the doc", 2),
      ("text Bob Smith and Alice Jones hi", 2), ("submit the form and send Bob the receipt", 2),
      ("send it to Bob, Alice, and my boss", 3), ("reply to all three emails", 3), ("reply to all three", 3),
      ("reply to all three of them", 3), ("reply to everyone in this list", 10), ("reply to all of them", 10),
      ("reply to all the emails", 10), ("reply to each of them", 10), ("send messages to everyone", 10),
      ("send 500 messages to Bob", 10), ("reply to all 15 emails", 10),
      ("send Bob hi and send Alice hello", 2), ("send it to Bob and send it to Alice", 2),
      ("send the photo and send the invoice", 2), ("send it to Bob, then forward it to my boss", 2),
      ("text Mom I'm late. Text Dad I'm late.", 2), ("send it twice", 2), ("send both emails", 2),
      ("send 3 messages to Bob", 3), ("send Bob three separate emails", 3), ("send it to Bob 4 times", 4),
    ] { precondition(LiveSends.limit(request) == want, "\(request) → \(LiveSends.limit(request))") }
    // Results: sent, partly sent, uncertain, given back, stale before a post.
    let results: [(ok: Bool, error: String?, via: String, posted: Bool, unrun: Bool)] = [
      (true, nil, "hid-events", true, false), (false, "user_active_partial", "none", false, false),
      (false, "target_changed", "hid-events", true, false), (false, "stale_target", "hid-events", true, false),
      (false, nil, "none", false, false), (false, "user_active", "none", false, true),
      (false, "stale_target", "none", false, true),
    ]
    for limit in 1...3 {
      for code in 0..<Int(pow(7.0, 4)) {
        var sends = LiveSends(), used = 0, code = code
        for index in 0..<4 {
          let result = results[code % 7], id = "c_\(index)"
          code /= 7
          let may = sends.take(.sends, id: id, limit: limit)
          precondition(may == (used < limit) && sends.take(.none, id: "x\(index)", limit: limit))
          guard may else { continue }
          precondition(sends.take(.sends, id: id, limit: limit))  // the same line is one send
          let unrun = LiveSends.unrun(ok: result.ok, error: result.error, via: result.via, posted: result.posted)
          precondition(unrun == result.unrun)
          if unrun { sends.giveBack(id) } else { used += 1 }
        }
      }
    }
    // A Reply that opens leaves the send; a second one is a send itself.
    var sends = LiveSends()
    precondition(sends.take(.opens, id: "a", limit: 1) && sends.take(.opens, id: "b", limit: 1))
    precondition(!sends.take(.sends, id: "c", limit: 1) && !sends.take(.opens, id: "d", limit: 1))
    sends = LiveSends()
    precondition(sends.take(.sends, id: nil, limit: 1) && !sends.take(.sends, id: nil, limit: 1))
  }
}

@main enum Properties {
  static func main() async {
    await Pause.check()
    Turn.check()
    Sends.check()
    for mask in 0..<32 {
      let notice = "Download your model in Live settings."
      for old in [notice, notice + " ", "Ready", "Paused", "Interrupted"] {
        let live = Live()
        live.active = mask & 1 != 0; live.listening = mask & 2 != 0
        live.builtIn = mask & 4 != 0; live.models.isReady = mask & 8 != 0
        live.listeningIssue = mask & 16 != 0 ? "Needs consent" : nil
        live.status = old
        live.refreshReadiness()
        let eligible = mask & 15 == 12 && old == notice
        precondition(live.status == (eligible ? live.listeningIssue ?? "Ready" : old))
      }
    }
    App.check()
    Companion.check()
    for live in [false, true] { Clock(live: live).check() }
    print("Live task endings, readiness, startup, reply ownership and recording clock properties passed")
  }
}
