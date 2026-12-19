"""Offline spoken command checks. Exercise the wire grammar without a client."""
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock

from freefall.commands import Command, parse_line
from freefall.instant import InstantError, match, plan


class SpokenCommands(unittest.TestCase):
    def assert_single(self, phrase, expected, app=None, platform="macos"):
        intent = match(phrase, app=app, platform=platform)
        self.assertIsNotNone(intent, phrase)
        lines = plan(intent, 1280, 720)
        self.assertEqual(lines, [expected], phrase)
        self.assertIsInstance(parse_line(lines[0]), Command)

    def test_open(self):
        for phrase, name in (
            ("Open Spotify.", "Spotify"),
            ("Open up Spotify!", "Spotify"),
            ("Hey Sidekick, open up the Safari app.", "Safari"),
            ("Can you open Safari?", "Safari"),
            ("Go to Spotify.", "Spotify"),
            ("Switch to Safari", "Safari"),
            ("Open up my system settings.", "System Settings"),
            ("Go to System Preferences", "System Settings"),
            ("Open up Calendar.", "Calendar"),
            ("Open my Documents folder.", "Documents"),
            ("Go to the Downloads folder.", "Downloads"),
            ("Open up the download folder.", "Downloads"),
            ("Open up example.com.", "https://example.com"),
        ):
            with self.subTest(phrase=phrase):
                self.assert_single(phrase, f'open "{name}"')

    def test_focus_once_in_browser(self):
        for phrase in (
            "Click on the URL.", "Click the U.R.L. bar!", "Click in the address bar.",
            "Go to the URL bar", "Focus the location bar", "Please select the U R L field.",
            "Open the address bar.", "Could you click on the URL bar?",
        ):
            with self.subTest(phrase=phrase):
                self.assert_single(phrase, "press cmd+l", app="Safari")
                self.assert_single(phrase, "press control+l", app="Firefox", platform="windows")
                for app in (None, "Notes", "Spotify"):
                    self.assertIsNone(match(phrase, platform="macos", app=app))
        self.assert_single("type open up!", 'type "open up"')
        self.assert_single('type "click on the URL bar"', 'type "click on the URL bar"')

    def test_defer_to_planner(self):
        for phrase in (
            "Open up Spotify and play Radiohead.", "Open Spotify. Play Radiohead.",
            "Go to Spotify and pull up the Radiohead radio station.",
            "Click on the URL and go to a folder.", "Open the folder.",
            "Go to the folder.", "Click the address.", "Open up my System Settings then mute.",
            "Open Safari and click on the URL bar.", "Go to the next paragraph.",
        ):
            with self.subTest(phrase=phrase):
                self.assertIsNone(match(phrase, app="Safari", platform="macos"))

    def test_link_validation(self):
        with self.assertRaises(InstantError):
            plan(match("Open up file:///etc/hosts"), 1280, 720)


class ReturnChecks(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        from freefall.server.dispatch import WireGate
        from freefall.safety.gate import TypedLine

        session = SimpleNamespace(
            mode="drive", state={"held": []}, platform="macos", held=set(), typed_line=TypedLine(),
            cfg=SimpleNamespace(risk_threshold=0.6, risk_timeout_s=1, risk_fast_path=True),
            label=AsyncMock(), request=AsyncMock(return_value=False), emit=AsyncMock(),
            frame_hold=lambda: None, cmd_id="c_000000000001",
        )
        self.gate = WireGate(session, None)
        self.gate.risk = AsyncMock(return_value=(0.1, 0, "fixture"))
        self.cmd = parse_line("press return")

    async def test_only_low_risk_plain_return_can_request_focus_refresh(self):
        from freefall.safety.gate import Verdict

        gate, cmd = self.gate, self.cmd
        unknown = await gate.assess(cmd)
        self.assertTrue(gate.recheck_return(cmd, unknown))
        for line in ["press cmd+return", "press shift+return", "press space", "hold return", 'type "text"']:
            self.assertFalse(gate.recheck_return(parse_line(line), unknown))
        for risk in [None, float("nan"), -1, True, 0.6, 1, float("inf")]:
            self.assertFalse(gate.recheck_return(cmd, Verdict("confirm", unknown.reason, risk)))
        for action in ["deny", "allow"]:
            self.assertFalse(gate.recheck_return(cmd, Verdict(action, unknown.reason, 0.1)))
        self.assertFalse(gate.recheck_return(cmd, Verdict("confirm", "risk", 0.1)))
        for state in [{}, {"held": None}, {"held": ""}, {"held": ["cmd"]}, {"held": ["mouse"]},
                      {"held": [], "ax_focus": {"role": "AXButton"}}]:
            gate.s.state = state
            self.assertFalse(gate.recheck_return(cmd, unknown))
        gate.s.state = {"held": []}
        gate.typed_overflow = True
        self.assertFalse(gate.recheck_return(cmd, unknown))
        gate.typed_overflow = False
        gate.s.mode = "background"
        self.assertFalse(gate.recheck_return(cmd, unknown))

    async def test_typed_spaces_on_unknown_focus_get_a_manual_recheck(self):
        # "write the word hello forty times" right after a click: no focus
        # report yet. The host may check afresh that a text input has focus.
        gate = self.gate
        typed = parse_line('type "hello hello"')
        unknown = await gate.assess(typed)
        self.assertEqual([dict(p) for p in unknown.parts], [{"kind": "focus_unknown", "rule": "typed"}])
        self.assertTrue(gate.recheck_typing(typed, unknown))
        self.assertFalse(gate.recheck_return(typed, unknown))
        await gate.finalize(typed, unknown)
        self.assertIs(gate.s.request.await_args.kwargs["recheck_return"], False)  # never routine
        # A line break, a Tab before a space, a press of Space, or
        # anything held: no recheck.
        for line in [r'type "a\nb"', r'type "a\tb c"', "press space"]:
            cmd = parse_line(line)
            v = await gate.assess(cmd)
            self.assertFalse(gate.recheck_typing(cmd, v), line)
        for state in [{"held": ["cmd"]}, {"held": [], "ax_focus": {"role": "AXButton"}}]:
            gate.s.state = state
            self.assertFalse(gate.recheck_typing(typed, unknown))
        gate.s.state = {"held": []}
        gate.held.add("cmd")
        self.assertFalse(gate.recheck_typing(typed, await gate.assess(typed)))
        gate.held.clear()
        gate.s.mode = "background"
        self.assertFalse(gate.recheck_typing(typed, unknown))

    async def test_unverified_targets_keep_manual_review(self):
        gate = self.gate
        search = {"role": "AXSearchField", "title": "Search"}
        editor = {"role": "AXTextArea", "title": "Document"}
        for target in [search, {"role": "AXTextField", "title": "Address and search bar"},
                       {"role": "AXComboBox", "id": "urlbar-input"}, {"role": "AXSecureTextField"},
                       {"role": "Unknown"}, {"role": "AXGroup"}, {"role": "AXRow", "title": "Delete"},
                       {"role": "AXButton", "title": "Send"}, {"role": "AXTextArea", "title": "Message"}]:
            for line in ["press return", "press shift+return", "hold return"]:
                cmd = parse_line(line)
                for app, targets in [("com.apple.Safari", [target]), ("com.apple.Music", [target]),
                                     ("com.apple.TextEdit", [editor, target])]:
                    with self.subTest(line=line, app=app, target=target):
                        gate.s.request.reset_mock()
                        result = await gate.finalize(cmd, await gate.assess(cmd, targets=targets, app=app))
                        self.assertEqual(result.action, "deny")
                        gate.s.request.assert_awaited_once()
                        self.assertIs(gate.s.request.await_args.kwargs["recheck_return"], False)
        self.assertEqual((await gate.assess(self.cmd, targets=[editor], app="com.apple.TextEdit")).action, "allow")
        gate.s.request.return_value = True
        media = await gate.assess(self.cmd, targets=[{"role": "AXRow"}], app="com.apple.Music")
        self.assertEqual((await gate.finalize(self.cmd, media)).action, "allow")
        self.assertIs(gate.s.request.await_args.kwargs["recheck_return"], False)
        await gate.finalize(self.cmd, await gate.assess(self.cmd))
        self.assertIs(gate.s.request.await_args.kwargs["recheck_return"], True)
        await gate.finalize(parse_line("press space"), await gate.assess(parse_line("press space")))
        self.assertNotIn("recheck_return", gate.s.request.await_args.kwargs)

    async def test_the_reason_reaches_sidekick_before_the_question(self):
        # Sidekick answers with no prompt from the gate's reason, sent as
        # computer.safety.finished (outcome confirm, same cmd_id) first.
        gate, order = self.gate, []
        gate.s.emit = AsyncMock(side_effect=lambda *a, **k: order.append(("emit", a, k)))
        gate.s.request = AsyncMock(side_effect=lambda *a, **k: order.append(("request", a, k)) or True)
        cmd = parse_line("press cmd+w")
        await gate.finalize(cmd, await gate.assess(cmd))
        self.assertEqual([o[0] for o in order], ["emit", "request"])
        (_, args, kw), (_, rargs, rkw) = order
        self.assertEqual((args[0], kw["outcome"], kw["cmd_id"]), ("computer.safety.finished", "confirm", rkw["cmd_id"]))
        self.assertTrue(kw["reason"].startswith("quits or closes"))
        self.assertEqual(rargs[1], "confirm.request")
        # Structured parts, and the line for diagnostics without its text.
        self.assertEqual(kw["parts"], [{"kind": "key", "rule": "closes", "keys": ["cmd", "w"]}])
        self.assertEqual(kw["command"], "press cmd+w")
        order.clear()
        typed = parse_line('type "my secret note"')
        await gate.finalize(typed, await gate.assess(typed))
        kw = order[0][2]
        self.assertEqual(kw["command"], "type")
        self.assertNotIn("secret", str(kw["parts"]) + kw["command"])

    async def test_a_typed_line_tripwire_is_not_masked_by_a_return_that_asks(self):
        gate, cmd = self.gate, self.cmd
        gate.typed_overflow = True
        once = gate.ordered_verdict(cmd, await gate.assess(cmd))
        self.assertEqual(once.action, "confirm")
        self.assertIn("the focused element is unknown", once.reason)
        self.assertIn("too long to check", once.reason)
        self.assertEqual(gate.ordered_verdict(cmd, once).reason, once.reason)  # idempotent

    def test_reason_strings_sidekick_matches(self):
        from freefall.safety import gate

        with open(gate.__file__, encoding="utf-8") as f:
            source = f.read()
        self.assertIn("escape codes", gate.ESCAPED_REASON)
        self.assertEqual(gate.CLOSE_REASON, "quits or closes")
        for text in ["starts another Freefall agent", "too long to check", "no usable risk score",
                     '"deletes: ', '"sends: ', "multiline text presses Return", "where Return may send"]:
            self.assertIn(text.strip('"'), source, text)


if __name__ == "__main__":
    unittest.main()
