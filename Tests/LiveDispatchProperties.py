"""Exercise the actual Live choice and dependency guards without linking desktop APIs."""
from pathlib import Path
import subprocess
import tempfile

src = Path(__file__).resolve().parents[1] / "Sources"
drive = (src / "LiveDrive.swift").read_text()
controller = (src / "LiveController.swift").read_text()


def section(text, start, end):
    if text.count(start) != 1:
        raise ValueError("Review extraction of " + start)
    pos = text.index(start)
    return text[pos:text.index(end, pos + len(start))]


body = section(drive, "  func drive(_ actions:", "    let local = typedCheckID == id")
source = r"""
import Foundation
// Identity and active-state edges only. No AppKit or real applications.
final class NSRunningApplication: NSObject {
  let bundleIdentifier: String?
  var isTerminated = false, isActive = true
  init(_ bundle: String?) { bundleIdentifier = bundle }
  static let current = NSRunningApplication("fixture")
}
final class NSWorkspace {
  static let shared = NSWorkspace()
  var frontmostApplication: NSRunningApplication?
}
enum Mode { case drive, background }
enum LiveNative { typealias Permission = (String?) -> Bool }
// RESULT
final class Trial {
  let id = UUID(), typedCheckID: UUID? = nil
  var enabled = true, sent = 0, stopped: String?
  func validDrive(_ key: UUID) -> Bool { enabled && key == id }
  func completeTurn(_ key: UUID, outcome: String, message: String) { stopped = outcome }
  func choice(_ value: String, _ mode: Mode, _ builtIn: Bool, _ fromSpeech: Bool, _ queued: Bool)
      -> (LiveRoute, NSRunningApplication?) {
    var route = LiveRoute.planner
    let allowChatChoice = ELIGIBILITY
    // ROUTE
    return (route, choiceOwner)
  }
  func permission(_ choiceOwner: NSRunningApplication?, _ scope: String?) -> LiveNative.Permission {
    let id = self.id
    // PERMISSION
    return allowed
  }
  func execute(_ chain: [(LiveAction, LiveNativeResult.Status)]) {
    // INITIAL
    for (action, status) in chain {
      // GUARD
      sent += 1
      let result = LiveNativeResult(status: status, message: "", bundleID: nil,
                                    contextMS: 0, dispatchMS: 0, verifyMS: 0)
      // OUTCOME
    }
  }
}

@main enum Check {
  static func main() {
    // Eligibility is fixed at submission. Subsequent switching, relaunching
    // with the same bundle, or loss of authority must all deny dispatch.
    let chat = NSRunningApplication("com.openai.chat")
    let codex = NSRunningApplication("com.openai.codex")
    let other = NSRunningApplication(chat.bundleIdentifier)
    var checks = 0
    for owner in [chat, codex, .current, NSRunningApplication("browser"), nil] {
      for mask in 0..<32 {
        NSWorkspace.shared.frontmostApplication = owner
        owner?.isActive = mask & 16 == 0
        let test = Trial()
        let (route, pinned) = test.choice("Choose the Atlas project.", mask & 1 == 0 ? .drive : .background,
                                          mask & 2 == 0, mask & 4 == 0, mask & 8 != 0)
        let eligible = mask == 0 && (owner === chat || owner === codex)
        let unavailable = owner == nil || owner === NSRunningApplication.current || owner?.isActive == false
        switch route {
        case .actions: precondition(eligible && pinned === owner)
        case .clarify: precondition(mask & 15 == 0 && unavailable && pinned == nil)
        case .planner: precondition(!eligible && (mask & 15 != 0 || !unavailable) && pinned == nil)
        default: preconditionFailure("Unexpected named choice route")
        }
        checks += 1
        guard let pinned else { continue }
        let allow = test.permission(pinned, pinned.bundleIdentifier)
        for change in 0..<32 {
          pinned.isTerminated = change & 1 != 0
          pinned.isActive = change & 2 == 0
          NSWorkspace.shared.frontmostApplication = change & 4 == 0 ? pinned : other
          test.enabled = change & 8 == 0
          precondition(allow(change & 16 == 0 ? pinned.bundleIdentifier : nil) == (change == 0))
          checks += 1
        }
        pinned.isTerminated = false
      }
    }
    // Test each possible preceding dispatch history, including verified
    // navigation between an unverified action and an attempted change.
    let navigate = LiveAction.browser(.address)
    for length in 0...6 {
      for bits in 0..<(1 << length) {
        let prefix: [(LiveAction, LiveNativeResult.Status)] = (0..<length).map {
          (navigate, bits & (1 << $0) != 0 ? .dispatched : .verified)
        }
        for action in [navigate, .insert("x"), .replaceSelection("x")] {
          for status in [LiveNativeResult.Status.verified, .dispatched, .unsupported, .uncertain, .denied] {
            let trial = Trial()
            trial.execute(prefix + [(action, status), (navigate, .verified)])
            let withheld = bits != 0 && action != navigate
            let allowed = [.verified, .dispatched].contains(status)
            precondition(trial.sent == length + (withheld ? 0 : allowed ? 2 : 1))
            precondition((trial.stopped == "Unverified dependency") == withheld)
            checks += 1
          }
        }
      }
    }
    print("PASS \(checks) choice, owner and dependent action schedules")
  }
}
"""
blocks = {
    "// RESULT": section((src / "LiveNative.swift").read_text(), "struct LiveNativeResult:", "/// Executes"),
    "ELIGIBILITY": section(controller, "allowChatChoice: builtIn", ") { return }").split(": ", 1)[1],
    "// ROUTE": section(drive, "    var choiceOwner:", "    switch route {"),
    "// PERMISSION": section(body, "    let pinned = scope", "    var priorApp:"),
    "// INITIAL": section(body, "    var verified =", "\n"),
    "// GUARD": section(body, "      if !verified &&", "      // A paste request applies"),
    "// OUTCOME": section(body, "      switch result.status {", "      priorApp ="),
}
for name, code in blocks.items():
    if source.count(name) != 1:
        raise ValueError(name)
    source = source.replace(name, code)
with tempfile.TemporaryDirectory() as tmp:
    trial = Path(tmp) / "Trial.swift"
    trial.write_text(source)
    binary = trial.with_suffix("")
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-j", "2",
                    src / "LiveRoute.swift", src / "LiveNativeCatalog.swift", src / "LiveGrammar.swift",
                    trial, "-o", binary], check=True)
    subprocess.run([binary], check=True)
