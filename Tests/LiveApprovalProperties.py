"""Live asks no "Allow this Live action?" question: source properties of the
native drive path (and, once it lands, the planner path). Offline, read-only."""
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
check("Allow this Live action?" not in drive, "the native box is gone from LiveDrive.swift")
check("reviewText" not in drive, "reviewText is gone")
for pattern in [r"(?<![A-Za-z])review\(", r"NSAlert", r"runModal", r"NSApp\.activate"]:
    check(re.search(pattern, body) is None, "drive() has no " + pattern)
# The kept reviews: recipe code, objective / resume, send test.
calls = sum(text.count("await review(title:") for text in every.values())
check(calls == 3, f"three kept review() callers, found {calls}")
# Every guard the box sat among still runs, in order.
pos = 0
for marker in ["let approvedPaste = action == .edit(.paste) ? NSPasteboard.general.changeCount : nil",
               "await runRecipe(label, id: id)",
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
# The planner path: no box, no modal, no ask().
check(all("Allow this Live action?" not in text for text in every.values()), "the box is gone from Sources/")
check(all('addButton(withTitle: "Allow once")' not in text for text in every.values()), "no Allow once button")
alerts = sum(text.count("NSAlert()") for name, text in every.items() if name.startswith("Live"))
check(alerts == 3, f"three kept alerts (consent, end task, review), found {alerts}")
for start, end in [("    session.events.approval = {", "    session.events.reviewReturn"),
                   ("  private func reviewReturn(", "  func stop()")]:
    part = section(controller, start, end)
    for pattern in [r"NSAlert", r"runModal", r"NSApp\.activate", r"(?<![A-Za-z])ask\("]:
        check(re.search(pattern, part) is None, start.strip() + " has no " + pattern)
check("LiveIntent.decide(" in controller, "planner questions are answered by LiveIntent")
print("PASS Live approval properties")
