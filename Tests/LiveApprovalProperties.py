"""Offline checks for approval, cancellation and sensitive input routing."""
from pathlib import Path
import re

src = Path(__file__).resolve().parents[1] / "Sources"
drive = (src / "LiveDrive.swift").read_text()
runtime = (src / "LiveRuntime.swift").read_text()
every = {p.name: p.read_text() for p in src.glob("*.swift")}


def section(text, start, end):
    if text.count(start) != 1:
        raise ValueError("Review extraction of " + start)
    pos = text.index(start)
    return text[pos:text.index(end, pos + len(start))]


def check(ok, what):
    if not ok:
        raise SystemExit("FAIL " + what)


body = section(drive, "  func drive(_ actions:", "    let local = typedCheckID == id")
check("Allow this Live action?" in body and "reviewText" in body, "sensitive native actions require review")
for name in ["Run trusted project code?", "Resume this objective?", 'accept: previous == nil ? "Send test"']:
    check(any(name in text for text in every.values()), "kept review: " + name)
# Every guard the box sat among still runs, in order.
pos = 0
for marker in ["let approvedPaste = action == .edit(.paste) ? NSPasteboard.general.changeCount : nil",
               "await runRecipe(label, id: id)",
               "let binding = await native.bindFront()",
               'await review(title: "Allow this Live action?"',
               "if let notice = action.notice, LiveGuard.noticeSeconds > 0",
               "waitForUserPause(id, until: deadline)",
               "Keep the intended app and window in front.",
               "binding = await native.bindFront()",
               "binding?.pid == target?.processIdentifier",
               "guard validDrive(id)",
               "if let noticeShown, guardrail.escapedSince(noticeShown)",
               "pasteGeneration: approvedPaste"]:
    found = body.find(marker, pos)
    check(found >= 0, "in order in drive(): " + marker)
    pos = found + len(marker)
# The notice is one constant, and only actions with no spoken undo have one.
check(runtime.count("static let noticeSeconds") == 1, "one notice constant")
notice = section(drive, "  var notice: String? {", "\n  }\n")
check(set(re.findall(r"case \.([a-zA-Z(.)]+?):", notice))
      == {"window(.closeWindow)", "edit(.save)", "rename", "newFolder"}, "notice cases")
# A queued request keeps the app it was said in.
controller = (src / "LiveController.swift").read_text()
check("heardIn: request.front" in controller, "the queue passes the arrival app")
native = section(drive, "    case .actions(let actions) where mode == .drive:", "      let initial = choiceOwner")
check("The app in front changed while that waited." in native, "the queued-request check is in the native route")
check("?? requestFront.flatMap(Self.requestApp(pid:))" in controller, "planner requestApp falls back to the arrival app")
# The planner must ask after the intent check, never auto-approve a match.
approval = section(controller, "    session.events.approval = {", "    session.events.reviewReturn")
check(approval.index("self.decide(request)") < approval.index("self.ask(request)")
      < approval.index("self.turnID == turn") < approval.index("reply(approved)"),
      "planner veto precedes review and turn check")
check("reply(true)" not in approval, "no blanket approval")
returns = section(controller, "  private func reviewReturn(", "  func ask(_ request:")
check(returns.index("let automatic = classify && target.routine") < returns.index("decide(request, routine: automatic")
      < returns.index("guard approved, current()") < returns.index("target.stillFocused")
      < returns.index("if automatic {") < returns.index("ask(request, reply: finish)"),
      "only routine Return can bypass one-time review")
check("session.events.cancelReturn =" in controller, "Return can be cancelled")
ask = section(controller, "  func ask(_ request:", "  func stop()")
check(ask.index('addButton(withTitle: "Cancel")') < ask.index('addButton(withTitle: "Allow once")')
      < ask.index("NSApp.abortModal()") < ask.index("alert.runModal()") < ask.index("!InjectedInput.shared.posting"),
      "approval defaults to cancel, expires and rejects injected input")
check("static let plannerRefused = protectedApps" in every["LiveNativeCatalog.swift"],
      "planner and native protection scopes match")
print("PASS Live approval properties")
