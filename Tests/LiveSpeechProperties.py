"""Run with python3 -IB Tests/LiveSpeechProperties.py on macOS, without a model or devices."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

src = Path(__file__).resolve().parents[1] / "Sources"
session = (src / "Session.swift").read_text()
speech = (src / "Speech.swift").read_text()


def between(start, end, source=session):
    i = source.index(start)
    return source[i:source.index(end, i + len(start))]


# Keep the production queue, detached decoder orchestration, permission probes,
# short-control decisions and cancellation. The fixture omits preview startup,
# wall timer scheduling and UI updates. Sample arrays carry UTF-8 test responses.
swift = "".join([
    "import Foundation\nimport Combine\n",
    between("enum Phase", "// Waveform"),
    between("struct LiveEndpoint", "final class Capture", speech),
    """
struct NoSpeech: Error {}
struct Decoder {
  func decode(_ samples: [Float]) async throws -> String {
    String(decoding: samples.map { UInt8($0) }, as: UTF8.self)
  }
}
struct LivePreview {
  enum Mode { case replay }
  let mode: Mode
  func transcribe(_ samples: [Float]) async throws -> String { fatalError("unexpected fallback") }
}
enum DictationAudio {
  static func utterance(_ a: [Float], live: Bool) -> [Float] { a }
  static func controlInput(_ a: [Float]) -> [Float] { a }
  static func detachedLead(_ a: [Float]) -> Range<Int>? { nil }
}
final class Capture {
  var words = ""
  func shortControlTail() -> [Float] { words.utf8.map { Float($0) } }
  func nextTurn(throughMeter: Bool) throws -> [Float] {
    precondition(throughMeter)
    return shortControlTail()
  }
}
@MainActor struct Diagnostics {
  static let shared = Diagnostics()
  let includeText = false
  func begin(_ s: String) -> UUID { UUID() }
  func autoResumed(_ id: UUID) {}
  func event(_ s: String, _ detail: String = "", id: UUID, suspected: Bool = false) {}
  func finish(_ id: UUID, _ s: String) {}
}
enum LiveFiles { static func safe(_ text: String) -> String { fatalError() } }
enum LiveObjectiveRequest { static func parse(_ text: String) -> String? { fatalError() } }

@main @MainActor final class Session {
  let model = Decoder()
  var voiceWorker: Decoder?, warmup: Task<Void, Error>?, reader: Task<Void, Never>?
  var generation = 0, segment = 0, draft = DictationDraft(), phase = Phase.listening
  var endpoint: LiveEndpoint? = LiveEndpoint(), current: Capture? = Capture()
  var liveMode = true, editingTurn = false, hearingVoice = false, expandedLive = false
  var diagnosticID: UUID?, startedAt: Date?, preview = "", secure = false
  func IsSecureEventInputEnabled() -> Bool { secure }
  func endEditing() {}
  func changed() {}
  func fail(_ error: Error) { fatalError(String(describing: error)) }
""",
    between("  var onLiveTurn:", "  @Published var screenShared"),
    between("  @Published private var liveDecodes:", "    if !UserDefaults.standard.bool", session),
    "  }\n  func discard() {\n",
    between("    generation += 1", "    releaseWhenIdle()"),
    "  }\n",
    between("  private func finishLiveSegment(", "  private func startPreview("),
    r"""
  // All turns enter the main actor before its first suspension. Inject loss
  // during exactly one permission read, then allow every later request.
  enum Fault: CaseIterable { case none, denied, secure, replaced, replacedDenied }
  static func queue(_ words: [String], fault: Fault = .none, at index: Int = 0,
                    expecting expected: [String]) async {
    let s = Session()
    var reads = 0, pauses = 0, delivered = [String]()
    s.onLiveTurn = { delivered.append($0) }
    s.onPauseLive = { [unowned s] in pauses += 1; s.discard() }
    s.listeningAllowed = { [unowned s] in
      defer { reads += 1 }
      guard reads == index else { return true }
      switch fault {
      case .none: return true
      case .denied: return false
      case .secure: s.secure = true; return true
      case .replaced, .replacedDenied:
        s.generation += 1 // isolate generation from task cancellation
        return fault == .replaced
      }
    }
    var tasks = [Task<Void, Never>]()
    for word in words {
      s.current!.words = word
      _ = s.endpoint!.ingest(level: 1, duration: 0.5)
      precondition(s.endpoint!.ingest(level: 0, duration: 1.3))
      s.finishLiveSegment(s.current!)
      if let task = s.lastDecode { tasks.append(task) }
    }
    for task in tasks { await task.value }
    let pause = words.count > 6 || fault == .denied || fault == .secure
    precondition(pauses == (pause ? 1 : 0) && delivered == expected,
      "queue \(words) \(fault) at \(index), delivered \(delivered), pauses \(pauses)")
    if pause { precondition(s.liveDecodes.isEmpty) }
  }

  enum Change: CaseIterable { case none, edit, replace, conflictingFinal, noise, revoke, secure }
  static func compact(_ word: String, change: Change, expected: String) async {
    let s = Session()
    var callbacks = ""
    s.listeningAllowed = { true }
    s.onPauseLive = { callbacks += "pause" }
    s.onEndLive = { callbacks += "stop" }
    s.onCancelLiveAction = { callbacks += "cancel" }
    s.current!.words = word
    _ = s.endpoint!.ingest(level: 1, duration: 0.18)
    _ = s.endpoint!.ingest(level: 0, duration: 0.64)
    precondition(s.endpoint!.takeOfflineControlCheck())
    s.checkShortControl(s.current!)
    await s.shortProbe?.value
    precondition(callbacks.isEmpty)
    _ = s.endpoint!.ingest(level: 0, duration: 0.64)
    // Reenter between the two release checks, after the decoder has returned.
    s.listeningAllowed = { [unowned s] in
      switch change {
      case .none: break
      case .edit: s.editingTurn = true
      case .replace: s.current = Capture()
      case .conflictingFinal: s.endpoint!.cue("Open Safari", final: true)
      case .noise: _ = s.endpoint!.ingest(level: 0.15, duration: 0.02)
      case .revoke: s.cancelShortCheck()
      case .secure: s.secure = true
      }
      return true
    }
    s.finishShortCheck()
    s.finishShortCheck()
    precondition(callbacks == (change == .none ? expected : ""), "\(word) \(change) \(callbacks)")
  }

  static func main() async {
    let words = ["Stop", "Open Notes", "Cancel", "Pause", "Open Safari", "Resume", "Stop"]
    for n in 1...7 {
      let batch = Array(words.prefix(n))
      await queue(batch, expecting: n <= 6 ? batch : [])
      if n <= 6 {
        for fault in Fault.allCases where fault != .none {
          for i in batch.indices { await queue(batch, fault: fault, at: i, expecting: Array(batch.prefix(i))) }
        }
      }
    }
    for prefix in ["Don't", "Do not", "Never"] {
      await queue([prefix, "Open Safari", "Open Notes"], expecting: ["Open Notes"])
      await queue([prefix, "Stop"], expecting: ["Stop"])
    }
    for (word, result) in [("Stop","stop"), ("Stop listening","stop"), ("Cancel","cancel"),
                           ("Pause","pause"), ("Resume",""), ("Wait",""), ("Open Notes","")] {
      for change in Change.allCases { await compact(word, change: change, expected: result) }
    }
    print("PASS Live speech queue, permission lifecycle and short controls")
  }
}
"""])

with TemporaryDirectory() as temp:
    probe = Path(temp) / "Probe.swift"
    probe.write_text(swift)
    files = [src / (name + ".swift") for name in ("LiveRoute", "LiveGrammar", "LiveNativeCatalog", "FillerRemoval")]
    run(["xcrun", "swiftc", "-j", "2", "-swift-version", "5", "-parse-as-library",
         "-enable-bare-slash-regex", *files, probe, "-o", "probe"], cwd=temp, check=True, timeout=120)
    run(["./probe"], cwd=temp, check=True, timeout=30)

# Barge-in over a spoken answer, and an answer that outlives a pointer move to
# another display. Production files with inert capture, screens and playback.
observation = "\n".join(line for line in (src / "LiveObservation.swift").read_text().splitlines()
                        if not line.startswith("import Freefall"))
answers = observation + r"""
struct CapturedFrame { var captured: Double? = 0 }
final class ObservationHistory: @unchecked Sendable {
  private(set) var epoch = UUID()
  func invalidate(at: Double) { epoch = UUID() }
  func record(_ frame: CapturedFrame) {}
  func sample(at: Double) -> (current: CapturedFrame, previous: CapturedFrame?, epoch: UUID)? { nil }
}
struct SessionClock: Sendable { func now() -> Double { 9 }; func ms(since: Double) -> Double { 0 } }
struct CaptureOptions {
  enum Mode { case screen, app }
  var excludedBundles = Set<String>(), maxFPS = 0.0, maxEdge = 0, adaptive = false, heartbeat = 0.0
  var jpegQuality = 0.0, mode = Mode.screen, displayID: UInt32?, targetApp = "", targetWait = 0.0
}
final class ScreenCapturer: @unchecked Sendable {
  static var last: ScreenCapturer?
  let options: CaptureOptions
  let deliver: (CapturedFrame) -> Void
  var onGap: (() -> Void)?, onError: ((String) -> Void)?
  init(options: CaptureOptions, clock: SessionClock, frame: @escaping (CapturedFrame) -> Void) {
    self.options = options
    deliver = frame
    Self.last = self
  }
  func start() async throws {}
  func stop() {}
  func interact(refresh: Bool = false) {}
}
struct ProcessIdentity: Equatable { let pid: pid_t; static func of(_ pid: pid_t) -> Self? { Self(pid: pid) } }
enum Apps { static var frontmost: NSRunningApplication? { nil }; static func find(_ name: String) -> NSRunningApplication? { nil } }
enum Displays {
  struct Display { let id: UInt32 }
  static var pointer: UInt32 = 1
  static func containing(_ id: UInt32) -> Display? { Display(id: id) }
}
final class SecureFieldMask {
  enum Scope { case screen(front: pid_t?) }
  enum Verdict { case mask([CGRect]), hold }
  static let shared = SecureFieldMask()
  var held = false
  func verdict(_ scope: Scope) -> Verdict { held ? .hold : .mask([]) }
}
enum LiveVisualRead { static func warm() async {} }
var secure = false, shared = true
func CGPreflightScreenCaptureAccess() -> Bool { shared }
func AXIsProcessTrusted() -> Bool { true }
func IsSecureEventInputEnabled() -> Bool { secure }

@MainActor final class LiveController {
  let answerSpeech = LiveAnswerSpeech()
  var speak = true, operationID = UUID(), stopped = 0, replies = [[Int]]()
  func isSpokenReply(_ text: String) -> Bool { false }
  func activeSpokenReplies() -> [[Int]] { replies }
  func stopPlannerSpeech() { stopped += 1 }
}

@main @MainActor enum Answers {
  static func main() {
    LiveAnswerSpeech.check()
    let live = LiveController()
    live.replies = [["the", "meeting", "is", "on", "tuesday", "at", "noon"].map(\.hashValue)]
    live.interruptAnswer(for: "the meeting is on choose day at noon")
    precondition(live.stopped == 0, "The answer interrupted itself")
    live.interruptAnswer(for: "Is Tuesday free")
    live.interruptAnswer(for: "What is on Tuesday")
    live.interruptAnswer(for: "the meeting is on Tuesday stop")
    precondition(live.stopped == 3, "The user could not interrupt")
    live.interruptAnswer(for: "the meeting is on choose day at noon", accepted: true)
    precondition(live.stopped == 4, "An accepted request left the old answer playing")

    let screen = LiveObservation()
    screen.start(target: "")
    let answering = screen.epoch
    precondition(screen.valid(answering))
    Displays.pointer = 2
    screen.interact()  // a voice onset after the pointer moved
    precondition(ScreenCapturer.last!.options.displayID == 2 && screen.epoch != answering)
    precondition(screen.valid(answering), "Moving the pointer lost the answer")
    Displays.pointer = 1
    screen.interact()
    precondition(screen.valid(answering))
    ScreenCapturer.last!.onGap!()
    precondition(screen.valid(answering), "Starting the new display's stream lost the answer")
    ScreenCapturer.last!.deliver(CapturedFrame())
    ScreenCapturer.last!.onGap!()  // a secure field or lost frame on the new display
    precondition(!screen.valid(answering), "A gap kept the earlier display's picture")
    Displays.pointer = 2
    screen.interact()
    precondition(!screen.valid(answering), "A later move revived it")
    screen.stop()
    screen.start(target: "")
    let next = screen.epoch
    Displays.pointer = 1
    screen.interact()
    precondition(screen.valid(next))
    SecureFieldMask.shared.held = true  // before the new display's first frame
    ScreenCapturer.last!.onGap!()
    precondition(!screen.valid(next), "A hidden password screen kept the earlier picture")
    SecureFieldMask.shared.held = false
    let last = screen.epoch
    precondition(screen.valid(last))
    secure = true
    precondition(!screen.valid(last))
    secure = false
    shared = false
    precondition(!screen.valid(last))
    shared = true
    let current = screen.epoch
    ScreenCapturer.last!.deliver(CapturedFrame())
    ScreenCapturer.last!.onGap!()
    precondition(!screen.valid(current), "A capture gap kept its picture")
    screen.stop()
    screen.start(target: "")
    precondition(!screen.valid(last) && screen.valid(screen.epoch))
    screen.stop()
    print("PASS Live answer barge-in and display changes")
  }
}
"""

with TemporaryDirectory() as temp:
    probe = Path(temp) / "Answers.swift"
    probe.write_text(answers)
    files = [src / (name + ".swift") for name in ("LiveRoute", "LiveGrammar", "LiveNativeCatalog", "LiveAnswerSpeech")]
    run(["xcrun", "swiftc", "-j", "2", "-swift-version", "5", "-parse-as-library",
         "-enable-bare-slash-regex", *files, probe, "-o", "answers"], cwd=temp, check=True, timeout=120)
    run(["./answers"], cwd=temp, check=True, timeout=30)
