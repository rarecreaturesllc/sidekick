"""Offline Live app-sound ownership and cleanup. Run with python3 -IB Tests/LiveSoundProperties.py."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

src = Path(__file__).resolve().parents[1] / "Sources"
audio = (src / "SystemAudio.swift").read_text()
controller = (src / "LiveController.swift").read_text()


def extract(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i + len(start))]


# Shadow OS endpoints, including Data and FileManager. No system audio, disk,
# process or workspace lookup is performed by the generated Swift program.
swift = "".join(["""
import Foundation

struct App {
  var processIdentifier: Int32, bundleIdentifier: String?, localizedName: String?, executableURL: URL?
  var isTerminated = false
}
final class NSWorkspace { static let shared = NSWorkspace(); var runningApplications = [App]() }
struct ProcessIdentity: Equatable {
  let pid: Int32, launch: Int
  static var running = [Int32: ProcessIdentity]()
  static func of(_ pid: Int32) -> Self? { running[pid] }
}
final class FileManager {
  static let `default` = FileManager()
  var removed = [String](), written = [String](), error: CocoaError.Code?
  func removeItem(at url: URL) throws {
    removed.append(url.path)
    if let error { throw CocoaError(error) }
  }
}
struct Data {
  enum Options { case atomic }
  func write(to url: URL, options: Options) throws { FileManager.default.written.append(url.path) }
}
final class Output {
  var reads = 0, silent = false
  func snapshot() -> Data? { reads += 1; return silent ? nil : Data() }
}
final class Sound {
  static func getpid() -> Int32 { 7 }
  var owner: ProcessIdentity?, output: Output? = Output()
  static func lookup(_ name: String) throws -> ProcessIdentity? { try resolve(name) }
""",
    extract(audio, "  private static func resolve(", "  func start("),
    extract(audio, "  func snapshot(target:", "private final class SoundOutput"),
    """
final class ClientSession {
  var events: ClientSession { self }
  var executor: ClientSession { self }
  var say: ((String) -> Void)?, bound: ProcessIdentity?, sent = [String]()
  func boundTarget() -> ProcessIdentity? { bound }
  func sendText(_ text: String) { sent.append(text) }
  func setMemory(_ text: String, history: Bool) {}
}
struct Memory { func context(now: TimeInterval) -> String { "" } }
@main @MainActor final class Probe {
  let sessionMemory = Memory()
  let sound = Sound(), turnID = UUID()
  var targetName = "Voice", draft = "", answer = "", status = "", remembered = ""
  var audioFolder = URL(string: "fixture:/session"), slowTurn: Task<Void, Never>?, approval: Bool?
  var ended = false, generation = UUID(), speak = true, interruptionPending = false
  var guardrail: Probe { self }
  func rememberReply(_ text: String) { remembered = text }
  func end(_ message: String) { ended = true }
  func trace(_ label: String, _ message: String = "", suspected: Bool = false) {}
  func bind(_ session: ClientSession) {
    let id = generation
""",
    extract(controller, "    session.events.say =", "    session.events.label ="),
    "  }\n  func closeSession() {\n",
    extract(controller, "    // The folder lives with the brain; this session's clip does not.\n", "    timeout?.cancel()"),
    "  }\n  func cleanup() {\n",
    extract(controller, "    if let audioFolder {\n      // Remove the recording even", "    audioFolder = nil\n"),
    "    audioFolder = nil\n  }\n",
    extract(controller, "  private func submit(_ text: String, to client:", "  typealias Focus"),
    r"""
  static func main() throws {
    let ids = (1...3).map { ProcessIdentity(pid: Int32($0), launch: 1) }
    let old = ids[0], reused = ProcessIdentity(pid: 1, launch: 2)
    for id in ids + [ProcessIdentity(pid: 7, launch: 1)] { ProcessIdentity.running[id.pid] = id }
    let apps = [App(processIdentifier: 1, bundleIdentifier: "VOICE", localizedName: nil, executableURL: nil),
                App(processIdentifier: 2, bundleIdentifier: nil, localizedName: "Voice", executableURL: nil),
                App(processIdentifier: 3, bundleIdentifier: nil, localizedName: nil, executableURL: URL(string:"fixture:/voice"))]
    for i in apps.indices {
      let candidates = Array(apps[i...])
      for order in [candidates, Array(candidates.reversed())] {
        NSWorkspace.shared.runningApplications = order
        let found = try Sound.lookup("voice")
        precondition(found == ids[i])
        var twin = apps[i]; twin.processIdentifier = 42
        NSWorkspace.shared.runningApplications.append(twin)
        do { _ = try Sound.lookup("Voice"); fatalError("accepted ambiguous source") } catch SoundError.ambiguous {}
      }
    }
    for name in ["7", "42", "absent"] {
      do { _ = try Sound.lookup(name); fatalError("accepted \(name)") } catch SoundError.target {}
    }
    let fs = FileManager.default, clip = "/session/context.wav"
    for identity in [old, reused, ids[1], nil] {
      for bound in [old, reused, ids[1], nil] {
        for silent in [false, true] {
          for failure in [nil, CocoaError.Code.fileNoSuchFile, .fileWriteNoPermission] {
            fs.removed = []; fs.written = []; fs.error = failure
            ProcessIdentity.running[1] = identity
            let p = Probe(), client = ClientSession()
            client.bound = bound; p.sound.owner = old; p.sound.output!.silent = silent
            p.submit("request", to: client)
            p.slowTurn?.cancel()
            let ok = identity == old && bound == old && failure != .fileWriteNoPermission
            precondition(client.sent == (ok ? ["request"] : []) && p.ended != ok)
            precondition(p.draft == (ok ? "" : "request") && p.sound.output!.reads == (ok ? 1 : 0))
            precondition(fs.removed == [clip] && fs.written == (ok && !silent ? [clip] : []))
            // A client session closing keeps the brain's folder, not the clip.
            fs.removed = []; p.closeSession()
            precondition(fs.removed == [clip] && p.audioFolder != nil)
            fs.removed = []; p.cleanup()
            precondition(fs.removed == [clip, "/session"] && p.audioFolder == nil)
          }
        }
      }
    }
    for stale in [false, true] {
      for interrupted in [false, true] {
        let p = Probe(), client = ClientSession()
        p.bind(client)
        p.interruptionPending = interrupted
        if stale { p.generation = UUID() }
        client.say?("reply")
        let reply = stale || interrupted ? "" : "reply"
        precondition(p.answer == reply && p.status == reply && p.remembered == reply)
      }
    }
    print("PASS Live source resolution, audio lifetime, cleanup and stale replies")
  }
}
"""])

with TemporaryDirectory() as temp:
    (Path(temp) / "Probe.swift").write_text(swift)
    run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", "Probe.swift", "-o", "probe"],
        cwd=temp, check=True, timeout=60)
    run(["./probe"], cwd=temp, check=True, timeout=10)
