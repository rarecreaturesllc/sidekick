"""The planner decides its next step on a settled screen.

0.2.41 live, on a real desktop: a stray click brought another app forward.
The first changed frame after it was captured 50 ms later and still showed
the old app in front. The settle wait ended on that frame, the next turn was
planned on it while the step_done check held the one local model worker, and
1.9 s later the turn pressed cmd+w, which closed a tab in the wrong app.

In-memory session, no model, app, capture or input.
"""
import asyncio
import unittest

from freefall.decide.base import Answer
from freefall.types import Frame
import test_sidekick_planner

_Planner = test_sidekick_planner.PlannerTests

BIG = [0, 0, 300, 160]  # most of the 320 x 180 fixture frame
SMALL = [10, 10, 8, 8]  # a caret, a counter or the pointer


class SettleTests(unittest.IsolatedAsyncioTestCase):
    fixture = _Planner.fixture  # Same in-memory session.

    def push(self, f, rect=BIG, changed=True):
        """A client frame as the session stores it: pixels, then metadata."""
        n = f.s.ring.seq + 1
        frame = f.s.ring.push(Frame(b"frame %d" % n, 320, 180, f.s.clock.now(), changed=changed))
        frame.meta.update(changed_rect=rect, meta_received=True)
        f.s.ring.notify()
        return frame

    async def later(self, f, *steps):
        """Push a frame after each (delay, rect) step."""
        for delay, rect in steps:
            await asyncio.sleep(delay)
            self.push(f, rect)

    async def quiet(self, f, *steps):
        first = self.push(f)
        feed = asyncio.create_task(self.later(f, *steps))
        loop = asyncio.get_running_loop()
        t0 = loop.time()
        await f.brain._quiet(first)
        took = loop.time() - t0
        feed.cancel()
        await asyncio.gather(feed, return_exceptions=True)
        return first, took

    async def test_waits_until_the_screen_stops_changing(self):
        f = self.fixture(settle_quiet_s=0.08, settle_max_s=1.0)
        # The reaction keeps arriving: each frame comes inside the quiet window of the one before.
        first, took = await self.quiet(f, (0.04, BIG), (0.04, BIG), (0.04, BIG))
        self.assertEqual(f.s.ring.newest().seq, first.seq + 3, "the turn must see the last frame of the reaction")
        self.assertGreaterEqual(took, 0.12 + 0.08 - 0.02)
        self.assertLess(took, 0.6)

    async def test_a_still_screen_costs_one_quiet_window(self):
        f = self.fixture(settle_quiet_s=0.08, settle_max_s=1.0)
        first, took = await self.quiet(f)
        self.assertEqual(f.s.ring.newest().seq, first.seq)
        self.assertGreaterEqual(took, 0.06)
        self.assertLess(took, 0.3)

    async def test_small_changes_do_not_hold_the_turn(self):
        f = self.fixture(settle_quiet_s=0.08, settle_max_s=1.0)
        # A caret blinks every 30 ms for a third of a second.
        first, took = await self.quiet(f, *[(0.03, SMALL)] * 10)
        self.assertLess(took, 0.2, "a caret or counter must not be waited out")
        # An unchanged heartbeat ([]) is no change either.
        f = self.fixture(settle_quiet_s=0.08, settle_max_s=1.0)
        first, took = await self.quiet(f, *[(0.03, [])] * 10)
        self.assertLess(took, 0.2)

    async def test_a_screen_that_never_rests_is_bounded(self):
        f = self.fixture(settle_quiet_s=0.08, settle_max_s=0.25)
        first, took = await self.quiet(f, *[(0.03, BIG)] * 30)
        self.assertGreaterEqual(took, 0.2)
        self.assertLess(took, 0.5, "a playing video must not stall the task")

    async def test_a_window_that_opens_counts_however_small(self):
        f = self.fixture(settle_quiet_s=0.08, settle_max_s=1.0)
        first = self.push(f)
        first.meta["windows"] = 2

        async def dialog():
            await asyncio.sleep(0.05)
            self.push(f, SMALL).meta["windows"] = 3  # a small dialog: one more window
            await asyncio.sleep(0.05)
            self.push(f, SMALL).meta["windows"] = 3

        feed = asyncio.create_task(dialog())
        loop = asyncio.get_running_loop()
        t0 = loop.time()
        await f.brain._quiet(first)
        took = loop.time() - t0
        await feed
        self.assertGreaterEqual(took, 0.05 + 0.08 - 0.02)

    async def test_off_and_stop(self):
        f = self.fixture(settle_quiet_s=0, settle_max_s=1.0)
        first, took = await self.quiet(f, (0.02, BIG))
        self.assertLess(took, 0.02)
        f = self.fixture(settle_quiet_s=0.5, settle_max_s=2.0)
        f.killswitch.trigger("test")
        first, took = await self.quiet(f, (0.02, BIG))
        self.assertLess(took, 0.05, "a stop never waits for the screen")

    async def test_settle_ends_on_the_settled_frame(self):
        f = self.fixture(settle_quiet_s=0.08, settle_max_s=1.0)
        b = f.brain
        b.cfg.app_response_timeout_s = 1.0
        b._last_dispatch_t = f.s.clock.now()
        feed = asyncio.create_task(self.later(f, (0.02, SMALL), (0.05, BIG), (0.05, BIG)))
        await b._settle()
        await feed
        self.assertEqual(f.s.ring.newest().seq, 4, "three frames after the fixture's first one")


class Verdicts:
    """A decider double: a slow step_done verdict, during which the screen changes."""

    name = "synthetic-verifier"

    def __init__(self, f, push, p=0.1):
        self.f, self.push, self.p, self.judged = f, push, p, []

    async def decide(self, questions, *, text, images):
        self.judged.append(images[-1].seq if images else None)
        await asyncio.sleep(0.03)
        self.push(self.f)  # the reaction to the last action arrives while the verdict runs
        await asyncio.sleep(0.01)
        return [Answer(q.name, "predicate", probability=self.p) for q in questions]


class SerialProviderTests(unittest.IsolatedAsyncioTestCase):
    fixture = _Planner.fixture
    push = SettleTests.push

    async def run_two_turns(self, serial, p=0.1):
        f = self.fixture('click 20 20\n', turns=2, settle_quiet_s=0, early_done_threshold=0.8)
        f.planned = []
        stream = f.stream

        async def recording(messages, images=(), **kwargs):
            f.planned.append(images[-1].seq if images else None)
            async for part in stream(messages, images=images, **kwargs):
                yield part

        f.stream = recording
        if serial:
            f.serial = True
        f.brain.decider = Verdicts(f, self.push, p)
        result = await f.brain.run("Open the sample")
        return f, result

    async def test_a_serial_provider_plans_after_the_verdict_on_the_newest_frame(self):
        f, result = await self.run_two_turns(serial=True)
        self.assertEqual(f.calls, 2)
        # Then the turn limit: the last screen is judged before the run is called unfinished.
        self.assertEqual(f.brain.decider.judged, [1, 2, 3])
        # Turn 2 saw the frame that arrived while step_done ran, not the one it judged.
        self.assertEqual(f.planned, [1, 2])

    async def test_an_overlapping_provider_plans_beside_the_verdict_as_before(self):
        f, result = await self.run_two_turns(serial=False)
        self.assertEqual(f.calls, 2)
        self.assertEqual(f.planned, [1, 1])

    async def test_a_serial_early_done_starts_no_planner_turn(self):
        f, result = await self.run_two_turns(serial=True, p=0.95)
        self.assertEqual((result.status, result.turns, f.calls), ("done", 1, 1))
        self.assertEqual(f.commands, ["click"])


del _Planner  # Borrow its fixture only; its tests run in their own module.

if __name__ == "__main__":
    unittest.main()
