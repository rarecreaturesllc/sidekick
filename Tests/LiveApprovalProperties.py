"""Live asks no "Allow this Live action?" question: source properties of the
native drive path and the planner path. Offline, read-only."""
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
for name in ["Run trusted project code?", "Resume this objective?", 'accept: previous == nil ? "Send test"']:
    check(any(name in text for text in every.values()), "kept review: " + name)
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
# The planner path: no box, no modal, no ask(). Every answer is LiveIntent's.
check(all("Allow this Live action?" not in text for text in every.values()), "the box is gone from Sources/")
check(all('addButton(withTitle: "Allow once")' not in text for text in every.values()), "no Allow once button")
check("func ask(_ request:" not in controller, "ask() is gone")
approval = section(controller, "    session.events.approval = {", "    session.events.reviewReturn")
returns = section(controller, "  private func reviewReturn(", "  func stop()")
for name, part in [("approval", approval), ("reviewReturn", returns)]:
    for pattern in [r"NSAlert", r"runModal", r"NSApp\.activate", r"(?<![A-Za-z])ask\("]:
        check(re.search(pattern, part) is None, name + " has no " + pattern)
check("decide(request" in approval, "planner lines are answered by LiveIntent")
check("LiveIntent.decide(" in controller, "planner questions are answered by LiveIntent")
check(returns.index("ReturnTarget.read(app: app") < returns.index("guard let target, current()")
      < returns.index("let automatic = classify && target.routine") < returns.index("decide(request, routine: automatic")
      < returns.index("returnNames: target.names, returnDialog: target.dialog") < returns.index("target.stillFocused"),
      "a Return is classed from a fresh read and its focus checked again before the key")
# One send per message he asks for: checked where every planner line is
# answered, given back only when the client or the brain says it never ran.
answer = section(controller, "  private func decide(_ request: ConfirmRequest", "  private func askedAbout")
check("if decision == .run, !routine {" in answer and "sendApproved.take(" in answer, "sends are counted in decide()")
check(controller.count("sendApproved = LiveSends()") == 2 and "quitApproved = false\n    sendApproved = LiveSends()" in controller,
      "the send count starts again with each request only")
check(controller.count("sendApproved.giveBack(") == 2 and re.search(
    r"if LiveSends\.unrun\([^{]*\{\s*self\.sendApproved\.giveBack\(command\.cmd_id\)", controller) is not None,
      "a send is given back only unrun")
# System Settings is an app like any other; passwords stay out of reach.
catalog = every["LiveNativeCatalog.swift"]
protected = section(catalog, "  static let protectedApps: Set<String> = [", "]\n")
check("com.apple.systempreferences" not in protected, "System Settings is not protected")
for app in ["com.apple.Passwords", "com.apple.keychainaccess", "com.apple.SecurityAgent", "com.apple.loginwindow"]:
    check(app in protected, "protected: " + app)
check("static let plannerRefused = protectedApps" in catalog, "planner and native protection scopes match")
# A card number is never typed natively either, checked before anything else.
insert = section(every["LiveNativeInput.swift"], "  func insert(_ text: String, replacing: Bool", "let target = try await front(run)")
check("if LiveIntent.cardNumber(text) { throw" in insert, "native typing refuses a card number")

print("PASS Live approval properties")
