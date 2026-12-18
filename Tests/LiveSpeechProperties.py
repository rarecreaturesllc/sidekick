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
