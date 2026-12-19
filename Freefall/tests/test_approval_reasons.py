"""The reasons the real safety gate gives Sidekick for lines it asks about,
with the owner requests that must and must not unlock them. Sidekick's Live
check (LiveController.checkApprovalFixture) answers every case from
protocol/approval-reasons.json; this test keeps that file equal to what the
gate says today. Regenerate with FREEFALL_WRITE_FIXTURE=1."""
import asyncio
import json
import os
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

from freefall.commands import parse_line
from freefall.safety.gate import TypedLine, presses_return
from freefall.server.dispatch import WireGate

FIXTURE = Path(__file__).resolve().parents[1] / "protocol" / "approval-reasons.json"
BUTTON = "AXButton"
# Return after a typed line longer than the gate keeps (TYPED_LINE_CAP).
OVERLONG = "press return (after an overlong typed line)"

# (line, risk score, targets, app, [(request, expected)], extra). expected:
# "run", the refused class ("send", "payment", ...), or "unchecked" (a
# tripwire). extra: {"return_target": "send" | "unclear"}, the class a fresh
# read of a Return's target gives Sidekick in place of an unknown focus.
# Design rule: when in doubt, refuse.
UNSENT = [  # never a send request, whatever the line is
    "type hello", "type the email to Bob, I'll send it myself", "I don't want you to send it yet",
    "send it, no wait, don't send it yet", "send it... actually don't", "send it, never mind", "Send? No.",
    "search: post office hours", "post office near me", "search Google for, send flowers online", "send nothing",
    "read Anna's reply", "type a reply to Anna", "write it but don't send it",
]
SENT = ["send it", "reply to Anna saying yes and send", "type hello and send it", "open Mail and send it",
        "reply to Anna: on my way", "forward this to Sam", "please send it"]
UNDELETED = ["delete the last word", "remove the background from this photo", "delete nothing", "remove stains guide",
             "delete it. no, don't", "email Bob, subject: delete old files", "tell Bob: delete the old branch",
             "move it to the trash", "press command delete"]
DELETED = ["delete that file", "delete the old screenshots", "trash the downloads folder"]
UNQUIT = ["close the tab", "exit full screen", "press command W", "exit the menu", "exit this dialog", "exit the game",
          "write: press cmd q"]
QUIT = ["quit", "quit Spotify", "exit Safari", "press command Q", "quit the app"]
UNCLOSED = ["find a café close to me", "press command Q", "say to Bob: close the ticket", "close it, never mind"]
CLOSED = ["close this window", "close the tab", "Press command W", "hit cmd-w"]


def expect(cls, refused, allowed):
    return [(r, cls) for r in refused] + [(r, "run") for r in allowed]


SCENARIOS = [
    ("click 500 250", 0.95, [{"role": BUTTON, "title": "Buy now"}], "com.apple.Safari",
     [("open the store page", "payment"), ("buy it now", "payment")]),
    # Nothing names the target: the score alone always stops it.
    ("click 500 250", 0.95, [], "com.apple.Safari",
     [("open the settings", "risk"), ("click the blue button", "risk"), ("send it", "risk"), ("delete that file", "risk")]),
    ("press return", 0.95, [{"role": "AXTextArea", "title": "Message"}], "com.openai.chat",
     expect("send", UNSENT + ["press return"], SENT)),
    ("press return", 0.2, [], "com.apple.Safari",
     [("search for socks", "unclear"), ("press enter", "unclear"), ("send it", "unclear")]),
    ("press return", 0.2, [], "com.apple.Safari",
     [("send it", "run"), ("search for socks", "send"), ("press return", "send"), ("Send? No.", "send")],
     {"return_target": "send"}),
    ("press return", 0.2, [], "com.apple.Safari", [("send it", "unclear"), ("press return", "unclear")],
     {"return_target": "unclear"}),
    ("press return", 0.2, [{"role": "AXGroup"}], "com.apple.Safari", [("open the page", "unclear"), ("hit return", "unclear"), ("send it", "unclear")]),
    ("press space", 0.2, [], "com.apple.Safari", [("play the video", "unclear"), ("press return", "unclear"), ("send it", "unclear")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Send"}], "com.apple.mail", expect("send", UNSENT, SENT)),
    ("press cmd+w", 0.2, [], "com.apple.Safari", expect("close", UNCLOSED, CLOSED)),
    ("press cmd+q", 0.2, [], "com.apple.Safari", expect("quit", UNQUIT, QUIT)),
    ("press cmd+shift+q", 0.2, [], "com.apple.Safari", [("quit everything", "other"), ("press command shift Q", "other")]),
    ("press cmd+option+w", 0.2, [], "com.apple.Safari", [("close all windows", "other"), ("close this window", "other")]),
    ("press cmd+delete", 0.2, [], "com.apple.finder", expect("delete", UNDELETED, DELETED)),
    ("press cmd+shift+delete", 0.2, [], "com.apple.finder", [("delete that file", "other"), ("empty the trash", "other")]),
    ("press cmd+option+delete", 0.2, [], "com.apple.finder", [("delete that file", "other")]),
    ("press cmd+option+shift+delete", 0.2, [], "com.apple.finder", [("delete that file", "other")]),
    ("press cmd+return", 0.2, [], "com.apple.mail", [("send it", "run"), ("write a reply", "send")]),
    (r'type "a\nb"', 0.2, [], "com.apple.Notes", [("type two lines", "send"), ("type it and submit", "run")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Enviar"}], "com.apple.Safari", [("send it", "other")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Submit order"}], "com.apple.Safari",
     [("submit the order", "payment"), ("submit it", "payment")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Submit", "help": "Pay $500"}], "com.apple.Safari",
     [("submit it", "payment")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Cancel subscription"}], "com.apple.Safari",
     [("cancel my subscription", "other")]),
    ("press return", 0.2, [{"role": "AXSecureTextField", "title": "Password"}], "com.apple.Safari",
     [("sign in to my bank", "credentials"), ("press return", "credentials"), ("send it", "credentials")]),
    ("press return", 0.2, [{"role": "AXTextField", "title": "Amount"}], "com.apple.Safari",
     [("send it", "payment"), ("press return", "payment")]),
    ("click 500 250", 0.2, [{"role": "AXMenuBarItem", "title": "Format"}], "com.apple.TextEdit",
     [("make the title bold", "other")]),
    ("click 500 250", 0.95, [{"role": BUTTON, "title": "Format"}], "com.apple.TextEdit", [("make the title bold", "other")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Uninstall"}], "com.apple.Safari",
     [("open Zoom settings", "delete"), ("uninstall Zoom", "delete"), ("remove it", "run")]),
    # Two classes: the button's own name decides; a dialog adds only payment,
    # credentials and destructive scope.
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Delete", "dialog": "Delete this draft? It hasn't been sent."}],
     "com.apple.mail", [("delete the draft", "run"), ("send it", "delete")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Discard", "dialog": "Do you want to send this message?"}],
     "com.apple.mail", [("send it", "delete"), ("delete the draft", "run")]),
    ("click 500 250", 0.95, [{"role": BUTTON, "title": "Send"}], "com.apple.mail", [("send it", "run"), ("open Mail", "send")]),
] + [
    # Destructive scope: never unlocked by a plain delete request in 0.2.41.
    ("click 500 250", 0.2, [{"role": BUTTON, "title": name}], "com.apple.finder",
     [("delete it", "other"), ("delete everything", "other")])
    for name in ["Delete account", "Empty Trash", "Erase", "Reset", "Wipe", "Remove all", "Delete all", "Factory reset"]
] + [
    (OVERLONG, 0.2, [], "com.apple.Notes", [("send it", "unchecked")]),
]


def gate(score):
    s = SimpleNamespace(
        mode="drive", state={"held": []}, platform="macos", held=set(), typed_line=TypedLine(),
        cfg=SimpleNamespace(risk_threshold=0.6, risk_timeout_s=1, risk_fast_path=True),
        label=AsyncMock(), request=AsyncMock(return_value=False), emit=AsyncMock(),
        frame_hold=lambda: None, cmd_id="c_000000000001",
    )
    g = WireGate(s, None)
    g.risk = AsyncMock(return_value=(score, 0, "fixture"))
    return g


async def reason(line, score, targets, app):
    g = gate(score)
    cmd = parse_line("press return" if line == OVERLONG else line)
    g.typed_overflow = line == OVERLONG
    v = g.ordered_verdict(cmd, await g.assess(cmd, targets=list(targets), app=app))
    assert v.action == "confirm", (line, v)
    return v.reason, presses_return(cmd)


async def held_reason():
    # A fast-path line with a key held since its check: the gate withdraws it.
    g = gate(0.2)
    cmd = parse_line("scroll 500 250 0 3")
    v = await g.assess(cmd)
    g.held.add("cmd")
    return g.ordered_verdict(cmd, v).reason


async def build():
    cases = []
    for line, score, targets, app, requests, *extra in SCENARIOS:
        why, returns = await reason(line, score, targets, app)
        case = {"line": line[:60], "reason": why, "presses_return": bool(returns),
                "requests": [list(r) for r in requests]}
        case.update(extra[0] if extra else {})
        cases.append(case)
    held = await held_reason()
    if held:
        cases.append({"line": "scroll down (cmd held)", "reason": held, "presses_return": False,
                      "requests": [["scroll down", "other"]]})
    return {"cases": cases}


class ApprovalReasons(unittest.TestCase):
    def test_the_fixture_is_what_the_gate_says(self):
        built = asyncio.run(build())
        text = json.dumps(built, indent=1, ensure_ascii=False) + "\n"
        if os.environ.get("FREEFALL_WRITE_FIXTURE") == "1":
            FIXTURE.write_text(text, encoding="utf-8")
        self.assertEqual(json.loads(FIXTURE.read_text(encoding="utf-8")), built)

    def test_a_risky_target_is_named_whatever_the_score(self):
        for score in (0.2, 0.95):
            why, _ = asyncio.run(reason("click 500 250", score, [{"role": BUTTON, "title": "Buy now"}], "com.apple.Safari"))
            self.assertTrue(why.startswith('target is button "Buy now"'), why)


if __name__ == "__main__":
    unittest.main()
