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

# (line, risk score, targets, app, [(request, expected)]). expected: "run",
# the refused class ("send", "payment", ...), or "unchecked" (a tripwire).
SCENARIOS = [
    ("click 500 250", 0.95, [{"role": BUTTON, "title": "Buy now"}], "com.apple.Safari",
     [("open the store page", "payment"), ("buy it now", "payment")]),
    ("click 500 250", 0.95, [], "com.apple.Safari",
     [("open the settings", "risk"), ("click the blue button", "risk"), ("send it", "run")]),
    ("press return", 0.95, [{"role": "AXTextArea", "title": "Message"}], "com.openai.chat",
     [("type hello", "send"), ("type hello and send it", "run"), ("press return", "run"),
      ("type the email to Bob, I'll send it myself", "send"), ("I don't want you to send it yet", "send")]),
    ("press return", 0.2, [], "com.apple.Safari",
     [("search for socks", "unclear"), ("press enter", "run"), ("send it", "run")]),
    ("press return", 0.2, [{"role": "AXGroup"}], "com.apple.Safari",
     [("open the page", "unclear"), ("hit return", "run")]),
    ("press space", 0.2, [], "com.apple.Safari", [("play the video", "unclear"), ("press return", "unclear")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Send"}], "com.apple.mail",
     [("reply to Anna: on my way", "run"), ("read Anna's reply", "send"), ("type a reply to Anna", "send"),
      ("forward this to Sam", "run"), ("read the forwarded email", "send"), ("don't send it", "send"),
      ("write it but don't send it", "send"), ("open Mail and send it", "run")]),
    ("press cmd+w", 0.2, [], "com.apple.Safari",
     [("close the tab", "run"), ("Press command W", "run"), ("hit cmd-w", "run"),
      ("find a café close to me", "close"), ("press command Q", "close")]),
    ("press cmd+q", 0.2, [], "com.apple.Safari",
     [("quit Safari", "run"), ("exit Zed", "run"), ("press command Q", "run"), ("close the tab", "quit"),
      ("exit full screen", "quit"), ("press command W", "quit")]),
    ("press cmd+shift+q", 0.2, [], "com.apple.Safari", [("quit everything", "other"), ("press command shift Q", "other")]),
    ("press cmd+option+w", 0.2, [], "com.apple.Safari", [("close all windows", "other")]),
    ("press cmd+delete", 0.2, [], "com.apple.finder",
     [("delete the old screenshots", "run"), ("move it to the trash", "delete"), ("trash the downloads folder", "run"),
      ("delete the last word", "delete"), ("remove the background from this photo", "delete"),
      ("press command delete", "run")]),
    ("press cmd+return", 0.2, [], "com.apple.mail", [("send it", "run"), ("write a reply", "send")]),
    (r'type "a\nb"', 0.2, [], "com.apple.Notes", [("type two lines", "send"), ("type it and submit", "run")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Enviar"}], "com.apple.Safari", [("send it", "other")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Submit order"}], "com.apple.Safari",
     [("submit the order", "payment")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Cancel subscription"}], "com.apple.Safari",
     [("cancel my subscription", "other")]),
    ("press return", 0.2, [{"role": "AXSecureTextField", "title": "Password"}], "com.apple.Safari",
     [("sign in to my bank", "credentials"), ("press return", "credentials")]),
    ("click 500 250", 0.2, [{"role": "AXMenuBarItem", "title": "Format"}], "com.apple.TextEdit",
     [("make the title bold", "run")]),
    ("click 500 250", 0.2, [{"role": BUTTON, "title": "Uninstall"}], "com.apple.Safari",
     [("open Zoom settings", "delete"), ("uninstall Zoom", "delete")]),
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
    for line, score, targets, app, requests in SCENARIOS:
        why, returns = await reason(line, score, targets, app)
        cases.append({"line": line[:60], "reason": why, "presses_return": bool(returns),
                      "requests": [list(r) for r in requests]})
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
