"""Synthetic action acknowledgements and follow-up plans, no operating-system input."""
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
