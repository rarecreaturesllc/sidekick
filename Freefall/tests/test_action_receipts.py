"""Synthetic action acknowledgements and follow-up plans, no operating-system input."""
from dataclasses import replace
import unittest
from unittest.mock import AsyncMock

from freefall.safety.gate import Verdict
from freefall.types import Frame
import test_sidekick_planner


class ActionReceiptTests(unittest.IsolatedAsyncioTestCase):
    fixture = test_sidekick_planner.PlannerTests.fixture

    async def test_no_replay_after_ambiguous_effect(self):
        for action in ('type "private value"', "press return", "press cmd+v", "press cmd+w", "press delete"):
            for ending in ("", 'done "Complete"\n'):
                with self.subTest(action=action, ending=ending):
                    f = self.fixture(action + "\n" + ending, turns=3)
                    result = await f.brain.run("Update the document")
                    self.assertEqual((result.status, f.calls), ("unverified", 1))
                    self.assertNotIn("private value", result.error)
                    self.assertEqual(f.commands[0], action.split()[0])

    async def test_confirmed_click_is_not_replanned_even_when_gate_converts_confirm_to_allow(self):
        f = self.fixture("click 40 75\n", turns=3)
        f.brain.gate.assess = AsyncMock(return_value=Verdict("confirm"))

        async def allow(cmd, verdict):
            verdict.action = "allow"
            return verdict

        f.brain.gate.finalize = allow
        result = await f.brain.run("Apply change")
        self.assertEqual((result.status, f.calls, f.commands), ("unverified", 1, ["click"]))

    async def test_check_after_changed_screen(self):
        for probability, status in [(0.01, "unverified"), (0.99, "done")]:
            f = self.fixture('type "draft"\ndone "Updated"\n', turns=3, wire=True)

            async def execute(cmd, frame):
                if cmd.verb == "type":
                    f.s.ring.push(Frame(b"updated", 320, 180, frame.t + 1))
                return await f.execute(cmd, frame)

            f.brain.executor.execute = execute
            f.brain._verify_done = AsyncMock(return_value=probability)
            result = await f.brain.run("Update the document")
            self.assertEqual((result.status, f.calls), (status, 1))
            f.brain._verify_done.assert_awaited_once()

    async def test_unconfirmed_click_replans_without_replaying_same_control(self):
        for point, expected in [("41 75", ["click"]), ("220 130", ["click", "click", "done"])]:
            f = self.fixture("click 40 75\n", turns=3, wire=True)

            async def execute(cmd, frame):
                if f.calls == 1:
                    f.parts = (f'click {point}\ndone "Ready"\n',)
                else:
                    f.s.ring.push(Frame(b"ready", 320, 180, frame.t + 1))
                return await f.execute(cmd, frame)

            f.brain.executor.execute = execute
            f.brain._verify_done = AsyncMock(return_value=1)
            result = await f.brain.run("Locate project")
            self.assertEqual((f.calls, f.commands), (2, expected))
            self.assertEqual(result.status, "done" if "done" in expected else "unverified")

    async def test_an_uncertain_toggle_or_new_item_is_not_sent_again(self):
        # Nothing visible changed: a second copy could pause again or open two.
        for action in ("press space", "press cmd+t", "press cmd+n", "press cmd+shift+t"):
            with self.subTest(action=action):
                f = self.fixture(action + "\n", turns=3)
                f.brain.frontmost_app = lambda: "Spotify"
                result = await f.brain.run("Pause the music")
                self.assertEqual((result.status, f.calls, f.commands), ("unverified", 1, ["press"]))

    async def test_keys_that_only_move_still_replan(self):
        for action in ("press down", "press space"):  # Space scrolls a page
            f = self.fixture(action + "\n", turns=2)
            f.brain.frontmost_app = lambda: "Safari"
            await f.brain.run("Go down")
            self.assertEqual(f.calls, 2, action)

    async def replay(self, front, *turns, elements=None, p=None, refused=None):
        """Each turn's lines; every action changes the screen."""
        f = self.fixture(turns[0], turns=len(turns), wire=True)
        plans = iter(turns)

        def stream(*args, **kwargs):
            f.parts = (next(plans),)
            if elements:
                name = elements[f.calls]
                f.brain._hit = lambda x, y: {"role": "AXButton", "title": name, "label": name,
                                             "x": x // 100 * 100, "y": 60, "w": 60, "h": 40}
            return original(*args, **kwargs)

        original, f.stream = f.stream, stream

        async def execute(cmd, frame):
            f.s.ring.push(Frame(b"after %d" % len(f.commands), 320, 180, frame.t + 1))
            res = await f.execute(cmd, frame)
            return replace(res, error=refused) if refused and len(f.commands) == 1 else res

        f.brain.executor.execute = execute
        f.brain.frontmost_app = lambda: front
        f.brain._verify_done = AsyncMock(return_value=p)
        return f, await f.brain.run("Pause the music")

    async def test_a_play_pause_is_not_toggled_back(self):
        space = "press space\n"
        for front, turns, presses in [("Spotify", (space, space), 1), ("Safari", (space, space), 2),
                                      ("Spotify", ('open "Spotify"\n' + space, space), 1),
                                      ("Safari", ('open "Spotify"\n' + space, space), 1),
                                      ("Spotify", (space, "press cmd+f\n", space), 2),
                                      ("Safari", ('open "Spotify"\n', "click 200 75\n", space, space), 2)]:
            with self.subTest(front=front, turns=turns):
                f, result = await self.replay(front, *turns)
                self.assertEqual(f.commands.count("press"), presses)
                if front == "Spotify":
                    self.assertEqual(result.status, "unverified")

    async def test_a_play_button_is_not_clicked_back(self):
        for second, names, clicks in [("click 40 75\n", ("Play", "Pause"), 1), ("click 42 75\n", ("Play", "Pause"), 1),
                                      ("click 200 75\n", ("Pause", "Play"), 2),
                                      ("click 200 75\n", ("Play", "Play"), 2), ("click 40 75\n", ("Next", "Next"), 2)]:
            with self.subTest(second=second, names=names):
                f, _ = await self.replay("Safari", "click 40 75\n", second, elements=names)
                self.assertEqual(f.commands.count("click"), clicks)

    async def test_a_new_tab_goes_on_but_is_not_opened_twice(self):
        f, _ = await self.replay("Safari", "press cmd+t\n", "press cmd+t\n")
        self.assertEqual(f.commands.count("press"), 1)
        f, _ = await self.replay("Safari", 'open "Safari"\npress cmd+t\n', "press cmd+t\n")
        self.assertEqual(f.commands.count("press"), 1)
        # A second note is a new step: its text never lands in the first one.
        f, _ = await self.replay("Notes", 'press cmd+n\ntype "milk"\n', 'press cmd+n\ntype "eggs"\n')
        self.assertEqual(f.commands, ["press", "type", "press", "type"])
        # One that never ran opened nothing: it is sent again before the text.
        f, _ = await self.replay("Notes", "press cmd+n\n", 'press cmd+n\ntype "milk"\n', refused="stale_target")
        self.assertEqual(f.commands, ["press", "press", "type"])
        # It opened, and more is to be done: a doubted "done" does not end the task.
        f, _ = await self.replay("Safari", 'press cmd+t\ndone "Opened"\n', "press cmd+l\n", p=0.1)
        self.assertEqual(f.commands.count("press"), 2)
