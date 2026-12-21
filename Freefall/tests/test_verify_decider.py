"""A Drive task that the planner finishes can be verified from the screen.

The local decider abstains on step_done, so before local+verify every Drive
"done" ended as "unverified" and Sidekick reported "Task unfinished".
"""
import json
import unittest
from unittest.mock import patch

from freefall.decide import get_decider
from freefall.decide.local import LocalDecider
from freefall.decide.structured import StructuredDecider
from freefall.decide.verify import VerifyingDecider
from freefall.types import Frame
import test_sidekick_planner

_Planner = test_sidekick_planner.PlannerTests


class Verdict:
    """A vision provider double that replies with a fixed step_done verdict."""

    name = "mlx:synthetic-verifier"

    def __init__(self, reply):
        self.reply, self.images = reply, []

    async def stream(self, messages, images=(), **kwargs):
        self.images.append(list(images))
        yield self.reply


def verdict(p):
    return json.dumps({"answers": [{"name": "step_done", "type": "predicate", "probability": p}]})


class VerifyDeciderTests(unittest.IsolatedAsyncioTestCase):
    fixture = _Planner.fixture  # Same in-memory session; no model, app, capture or input.

    async def run_done(self, reply, *, prefix='type "sample"\n'):
        f = self.fixture(prefix, 'done "Completed"\n', turns=3)
        # The verifier needs evidence after the edit, not the initial frame.
        execute = f.execute

        async def update(cmd, frame):
            result = await execute(cmd, frame)
            if cmd.verb == "type":
                f.s.ring.push(Frame(b"updated", 320, 180, frame.t + 1))
            return result

        f.execute = update
        provider = Verdict(reply)
        f.brain.decider = VerifyingDecider(LocalDecider(), StructuredDecider(provider))
        task = f.s.tasks.add("Change the preview", activate=True)
        f.s.user_tasks.add(task.id)
        f.s.current = task.id
        with patch("freefall.server.session.log"):
            await f.s.plan(f.brain, task)
        events = [e["data"] for e in f.events if e["type"] in ("task.updated", "error")]
        return f, provider, [e.get("code") or e.get("state") for e in events]

    async def test_confident_visual_verdict_reports_done(self):
        f, provider, states = await self.run_done(verdict(0.95))
        self.assertIn("done", states)
        self.assertNotIn("unverified", states)
        self.assertTrue(provider.images and provider.images[-1], "verifier must receive the newest frame")
        self.assertEqual(provider.images[-1][-1].seq, 2)

    async def test_negative_or_malformed_verdict_never_reports_done(self):
        for reply in (verdict(0.05), "YES", "", '{"answers": []}'):
            with self.subTest(reply=reply):
                f, provider, states = await self.run_done(reply)
                self.assertNotIn("done", states)

    async def test_only_step_done_reaches_the_verifier(self):
        provider = Verdict(verdict(0.9))
        d = VerifyingDecider(LocalDecider(), StructuredDecider(provider))
        from freefall.decide import base as dq
        qs = [dq.step_done()]
        others = [q for q in (getattr(dq, n)() for n in ("needs_replan",) if hasattr(dq, n))]
        out = await d.decide(others + qs, text="t", images=[object()])
        self.assertEqual(out[-1].probability, 0.9)
        self.assertEqual(len(provider.images), 1)
        # No frame: abstain like the local decider, never call the model.
        out = await d.decide(qs, text="t", images=[])
        self.assertIsNone(out[0].probability)
        self.assertEqual(len(provider.images), 1)

    def test_registry_spec(self):
        with patch("freefall.providers.get_provider", return_value=Verdict("")):
            d = get_decider("local+verify:mlx:/models/gemma")
        self.assertIsInstance(d, VerifyingDecider)


del _Planner  # Borrow its fixture only; its tests run in their own module.

if __name__ == "__main__":
    unittest.main()
