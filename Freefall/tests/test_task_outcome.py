"""How a planner task ends: done with evidence when the screen shows it, never
a replay of text or an action that may already have happened.

0.2.41 live: "play the song Yellow" was playing, two later redundant clicks
came too late for the screen they were planned on, and the task ended "command
failed or denied"; search results that loaded late ended "Check the result".

In-memory session, no model, app, capture or input.
"""
import asyncio
import unittest
from contextlib import nullcontext
from unittest.mock import patch

from freefall.act.executor import ExecResult
from freefall.brain.loop import UNCERTAIN_EFFECT
from freefall.brain.prompt import system_prompt
from freefall.commands import parse_line
from freefall.decide.base import Answer
from freefall.safety.gate import Verdict
from freefall.server.dispatch import PARTLY_POSTED, USER_ACTIVE, USER_ACTIVE_PARTIAL, SessionBrain, WireSink
from freefall.types import Frame
import test_sidekick_planner

_Planner = test_sidekick_planner.PlannerTests


class Judge:
    """step_done answers in order, the last one repeated."""

    name = "synthetic-verifier"

    def __init__(self, *ps, during=None):
        self.ps, self.asked, self.during = list(ps), 0, during

    async def decide(self, questions, *, text, images):
        p = self.ps[min(self.asked, len(self.ps) - 1)]
        self.asked += 1
        if self.during:
            self.during(self.asked)
        return [Answer(q.name, "predicate", probability=p) for q in questions]


class OutcomeTests(unittest.IsolatedAsyncioTestCase):
    fixture = _Planner.fixture

    def script(self, turns, outcomes, judge, *, change=True, task_turns=None):
        """One reply per turn. `outcomes`: the client's answer to each acting
        line (None: ok, else its ExecResult error, or (error, detail))."""
        f = self.fixture(turns=task_turns or len(turns), wire=True)
        f.brain.acting = nullcontext
        f.brain.decider = judge
        f.sent, f.prompts = [], []
        outcomes = iter(outcomes)

        async def stream(messages, **kwargs):
            f.prompts.append(messages[-1].content)
            yield turns[min(f.calls, len(turns) - 1)]
            f.calls += 1

        async def execute(cmd, frame):
            f.s.sent_cmd_id = f.s.cmd_id
            if cmd.verb == "done":
                return ExecResult(cmd)
            out = next(outcomes, None)
            error, detail = out if isinstance(out, tuple) else (out, None)
            if change or error:
                self.push(f)
            if error is None:
                f.sent.append(cmd.as_written)
            return ExecResult(cmd, error=error, detail=detail)

        f.stream, f.brain.executor.execute = stream, execute
        return f

    def push(self, f):
        n = f.s.ring.seq + 1
        f.s.ring.push(Frame(b"frame %d" % n, 320, 180, f.s.clock.now()))

    async def test_a_failed_redundant_click_after_the_task_worked_ends_done(self):
        for error in ("target_changed", "no acknowledgement"):
            judge = Judge(0.3, 0.95)  # playing, but the first verdict was not sure
            f = self.script(["click 40 75\n", "click 60 90\n"], [None, error], judge)
            result = await SessionBrain.run(f.brain, "play the song Yellow")
            self.assertEqual((result.status, result.error, f.sent), ("done", None, ["click 40 75"]), error)
            self.assertEqual(result.verified_p, 0.95)

    async def test_without_evidence_the_failure_stands(self):
        for judge in (Judge(0.3, 0.6), Judge(None)):
            f = self.script(["click 40 75\n", "click 60 90\n"], [None, "target_changed"], judge)
            result = await SessionBrain.run(f.brain, "play the song Yellow")
            self.assertEqual((result.status, result.summary), ("stopped", "command failed or denied"))

    async def test_nothing_that_ran_is_never_done(self):
        judge = Judge(0.99)
        f = self.script(["click 40 75\n"], ["target_changed"], judge)
        result = await SessionBrain.run(f.brain, "play the song Yellow")
        self.assertEqual((result.status, judge.asked), ("stopped", 0))

    async def test_a_safety_refusal_or_a_stop_is_never_turned_into_done(self):
        judge = Judge(0.3, 0.99)
        f = self.script(["click 40 75\n", "click 60 90\n"], [], judge)
        # The client's own refusals stand too.
        for error in ("protected_app", "mode_unavailable", "guide_mode: Guide never acts"):
            judge = Judge(0.3, 0.99)
            f = self.script(["click 40 75\n", "click 60 90\n"], [None, error], judge)
            result = await SessionBrain.run(f.brain, "open the draft")
            self.assertEqual((result.status, judge.asked), ("stopped", 1), error)
        judge = Judge(0.3, 0.99)
        f = self.script(["click 40 75\n", "click 60 90\n"], [], judge)
        verdicts = iter([Verdict("allow")])

        async def assess(*args, **kwargs):
            return next(verdicts, Verdict("deny", "sends"))

        f.brain.gate.assess = assess
        result = await SessionBrain.run(f.brain, "open the draft")
        self.assertEqual((result.status, judge.asked), ("stopped", 1))
        f = self.script(["click 40 75\n", "click 60 90\n"], [], Judge(0.99))
        f.brain.cfg.early_done_threshold = 0.8
        settle = f.brain._settle

        async def stop():
            f.brain.killswitch.trigger("user")
            return await settle()

        f.brain._settle = stop
        self.assertEqual((await SessionBrain.run(f.brain, "open the draft")).status, "stopped")

    async def test_a_stop_during_the_last_verdict_stands(self):
        judge = Judge(0.95)
        f = self.script(["click 40 75\n"], [], judge)
        judge.during = lambda n: f.brain.killswitch.trigger("user")
        result = await SessionBrain.run(f.brain, "open the album")
        self.assertNotEqual(result.status, "done")

    async def test_a_late_result_is_judged_once_it_shows(self):
        # Return, then results that load only while the verdict runs.
        judge = Judge(0.1, 0.9)
        f = self.script(['press return\ndone "Results shown"\n'], [], judge)
        judge.during = lambda n: self.push(f) if n == 1 else None
        result = await SessionBrain.run(f.brain, "search for Daft Punk")
        self.assertEqual((result.status, f.sent, judge.asked), ("done", ["press return"], 2))
        # The screen never moves on: one verdict, and it stays unverified.
        judge = Judge(0.1, 0.9)
        f = self.script(['press return\ndone "Results shown"\n'], [], judge)
        result = await SessionBrain.run(f.brain, "search for Daft Punk")
        self.assertEqual((result.status, judge.asked), ("unverified", 1))

    async def test_the_last_turn_is_judged_before_out_of_steps(self):
        judge = Judge(0.9)
        f = self.script(["click 40 75\n"], [], judge)
        self.assertEqual((await SessionBrain.run(f.brain, "open the album")).status, "done")
        f = self.script(["click 40 75\n"], [], Judge(0.5))
        self.assertEqual((await SessionBrain.run(f.brain, "open the album")).status, "max_turns")

    async def test_a_stale_click_tells_the_planner_it_may_write_done(self):
        judge = Judge(0.3, 0.4, 0.9)
        f = self.script(["click 40 75\n", "click 60 90\n", 'done "Playing"\n'], [None, "stale_target"], judge)
        result = await SessionBrain.run(f.brain, "play the song Yellow")
        self.assertEqual((result.status, f.sent), ("done", ["click 40 75"]))
        self.assertIn("if the task is already complete, write done", f.prompts[2])
        # The screen moved on after an action that worked: judged before the next plan.
        f = self.script(["click 40 75\n", "click 60 90\n", "click 70 90\n"], [None, "stale_target"], Judge(0.3, 0.9))
        f.serial = True  # one local model: the verdict comes first, with no planner turn beside it
        result = await SessionBrain.run(f.brain, "play the song Yellow")
        self.assertEqual((result.status, f.calls, f.sent), ("done", 2, ["click 40 75"]))

    async def test_typed_text_is_never_sent_twice(self):
        # The screen changes every turn, so the plain repeat streak never counts.
        plan = 'type "see you at 5"\npress return\n'
        f = self.script([plan], [], Judge(0.3), task_turns=6)
        result = await SessionBrain.run(f.brain, "tell Bob see you at 5")
        self.assertEqual(f.sent, ['type "see you at 5"', "press return"])
        self.assertEqual((result.status, f.calls), ("stuck", 3))
        self.assertIn("Your last turn already typed that text", f.prompts[2])
        # The same text in another field is another step.
        f = self.script(['click 40 75\ntype "500"\n', 'click 90 75\ntype "500"\n'], [], Judge(0.3))
        await SessionBrain.run(f.brain, "set width and height to 500")
        self.assertEqual(f.sent, ["click 40 75", 'type "500"', "click 90 75", 'type "500"'])

    async def test_text_the_user_cut_short_is_not_typed_again_whole(self):
        plan = 'type "hello world"\n'
        f = self.script([plan, plan, 'type "rld"\n'], [USER_ACTIVE_PARTIAL], Judge(0.3))
        await SessionBrain.run(f.brain, "write hello world")
        self.assertEqual(f.sent, ['type "rld"'])
        # Text that never ran at all is simply typed on the next turn.
        f = self.script([plan], ["stale_target"], Judge(0.3), task_turns=2)
        await SessionBrain.run(f.brain, "write hello world")
        self.assertEqual(f.sent, ['type "hello world"'])

    async def test_input_that_started_before_the_screen_changed_is_not_planned_again(self):
        f = self.script(["drag 10 10 90 90\n"], [("stale_target", PARTLY_POSTED)], Judge(0.3), task_turns=4)
        result = await SessionBrain.run(f.brain, "move the file")
        self.assertEqual((result.status, result.error, f.calls), ("unverified", UNCERTAIN_EFFECT, 1))
        for at, detail in ((3.5, PARTLY_POSTED), (None, None)):
            f = self.fixture(wire=True)
            f.s.modes, f.s.consent, f.s.cmd_id = ["drive"], True, "c_000000000001"

            async def request(*args, **kwargs):
                return {"ok": False, "error": "stale_target", "at": at}

            f.s.request = request
            res = await WireSink(f.s).execute(parse_line("press a"), f.s.ring.newest())
            self.assertEqual((res.error, res.detail), ("stale_target", detail))

    async def test_a_search_shortcut_is_pressed_once(self):
        # Each press toggles the box, so the screen changes every time.
        f = self.script(["press cmd+k\n", 'press cmd+k\ntype "Radiohead"\n'], [], Judge(0.3))
        f.brain.client_focus = lambda: {"role": "AXTextField", "title": "Search", "context": ""}
        await SessionBrain.run(f.brain, "search Spotify for Radiohead")
        self.assertEqual(f.sent, ["press cmd+k", 'type "Radiohead"'])
        f = self.script(["press cmd+l\n", "click 40 75\n", "press cmd+l\n"], [], Judge(0.3))
        await SessionBrain.run(f.brain, "compare the pages")
        self.assertEqual(f.sent, ["press cmd+l", "click 40 75", "press cmd+l"])
        f = self.script(["press cmd+w\n"], [], Judge(0.3), task_turns=3)
        await SessionBrain.run(f.brain, "close three tabs")
        self.assertEqual(f.sent, ["press cmd+w"] * 3)

    async def test_nothing_runs_after_a_skipped_type(self):
        # The user's click cut "hello world" short: Return must not send "hel".
        for lead in ("", "click 40 75\n"):
            plan = lead + 'type "hello world"\npress return\n'
            ran = [lead.strip()] if lead else []
            rest = 'type "lo world"\npress return\n'
            outcomes = [None] * len(ran) + [USER_ACTIVE_PARTIAL]
            f = self.script([plan, plan + 'done "Sent"\n', rest], outcomes, Judge(0.3))
            await SessionBrain.run(f.brain, "message Bob hello world and send it")
            self.assertEqual(f.sent, ran * 2 + rest.splitlines(), lead)
            self.assertIn("already typed that text", f.prompts[2])
        # Clicking the field first does not make the whole text safe again; replacing it does.
        whole = 'type "hello world"\npress return\n'
        for lead, sent in (("click 40 75\n", ["click 40 75"]), ("press cmd+a\n", ["press cmd+a", *whole.splitlines()])):
            f = self.script([whole, lead + whole], [USER_ACTIVE_PARTIAL], Judge(0.3))
            await SessionBrain.run(f.brain, "message Bob hello world and send it")
            self.assertEqual(f.sent, sent)

    async def test_a_paste_is_not_repeated_and_sent(self):
        plan = "press cmd+v\npress return\n"
        for outcome, sent in ((None, ["press cmd+v", "press return"]), (USER_ACTIVE_PARTIAL, [])):
            f = self.script([plan, plan], [outcome], Judge(0.3))
            await SessionBrain.run(f.brain, "paste it to Bob and send it")
            self.assertEqual(f.sent, sent)

    async def test_the_same_text_in_the_next_row_is_typed(self):
        for plan in ('type "0"\npress down\n', 'press tab\ntype "0"\n'):
            f = self.script([plan], [], Judge(0.3), task_turns=3)
            await SessionBrain.run(f.brain, "put 0 in the first three rows")
            self.assertEqual(f.sent, plan.splitlines() * 3)
        # A send is a send, whatever key follows or precedes it.
        for plan in ('type "hi"\npress return\npress down\n', 'type "hi"\npress tab\npress return\n'):
            f = self.script([plan], [], Judge(0.3), task_turns=2)
            await SessionBrain.run(f.brain, "tell Bob hi")
            self.assertEqual(f.sent, plan.splitlines())

    async def test_a_click_into_another_text_box_starts_a_new_text(self):
        plan = 'type "0"\nclick 40 75\n'
        for role, times in (("AXTextField", 2), ("AXButton", 1)):
            f = self.script([plan], [], Judge(0.3), task_turns=2)
            f.brain._hit = lambda x, y, role=role: {"role": role}
            await SessionBrain.run(f.brain, "put 0 in both boxes")
            self.assertEqual(f.sent, plan.splitlines() * times)

    async def test_a_search_shortcut_is_skipped_only_while_its_box_has_the_cursor(self):
        box = {"role": "AXTextField", "title": "Search", "context": ""}
        go = 'press cmd+l\ntype "news"\n'
        for focus, sent in (
            ([box, box], ["press cmd+l", 'type "news"']),
            ([box, {**box, "title": "Note"}], ["press cmd+l", "press cmd+l", 'type "news"']),
            ([None, None], ["press cmd+l", "press cmd+l", 'type "news"']),
        ):
            f = self.script(["press cmd+l\n", go], [], Judge(0.3))
            f.brain.client_focus = lambda f=f, focus=focus: focus[min(f.calls, 2) - 1]
            await SessionBrain.run(f.brain, "look up news")
            self.assertEqual(f.sent, sent)
        # The user clicked elsewhere and the type yielded: the box is focused again first.
        f = self.script([go, go], [None, USER_ACTIVE], Judge(0.3))
        f.brain.client_focus = lambda: box
        await SessionBrain.run(f.brain, "look up news")
        self.assertEqual(f.sent, ["press cmd+l", "press cmd+l", 'type "news"'])

    async def test_a_direct_click_ends_without_a_model_call(self):
        judge = Judge(0.99)
        with patch.dict("os.environ", SIDEKICK_ROUTED="1"):
            f = self.script(["click 90 125\n"], [], judge)
            f.name = "mlx:synthetic"
            f.s.current = f.s.tasks.add("Click Atlas", activate=True).id
            f.s.user_tasks.add(f.s.current)
            result = await SessionBrain.run(f.brain, "Click Atlas")
        self.assertEqual((result.status, judge.asked), ("unverified", 0))

    async def test_a_verdict_starts_its_clock_when_the_model_is_free(self):
        order = []
        judge = Judge(0.9, during=lambda n: order.append("verdict"))
        f = self.script(["click 40 75\n"], [], judge)

        async def free():
            await asyncio.sleep(0.01)
            order.append("free")

        f.free = free
        await SessionBrain.run(f.brain, "open the album")
        self.assertEqual(order, ["free", "verdict"])

    def test_the_mac_prompt_says_how_to_search_and_play(self):
        prompt = system_prompt("norm1000", platform="macos", app_client=True)
        self.assertIn("never press the same shortcut again", prompt)
        self.assertIn("not songs", prompt)
        self.assertNotIn("not songs", system_prompt(platform="windows", app_client=True))


class FrameCheckTests(unittest.IsolatedAsyncioTestCase):
    def test_a_cut_off_frame_is_still_refused(self):
        import io

        from PIL import Image

        from freefall.server.session import HEADER

        s = _Planner.fixture(self).s
        s.cfg.ring_size = 2
        buf = io.BytesIO()
        Image.effect_noise((640, 400), 40).convert("RGB").save(buf, "JPEG")
        s.media(HEADER.pack(1, 1.0, 2) + buf.getvalue())
        self.assertEqual((s.ring.newest().width, s.ring.newest().height), (640, 400))
        with self.assertRaises(OSError):
            s.media(HEADER.pack(1, 1.0, 3) + buf.getvalue()[: len(buf.getvalue()) // 2])


if __name__ == "__main__":
    unittest.main()
