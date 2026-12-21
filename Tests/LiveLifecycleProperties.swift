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

@main enum Properties {
  static func main() async {
    await Pause.check()
    Turn.check()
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
