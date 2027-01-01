"""Front-app element lists, waits for text, additions to a running task and
small models' element lines. In-memory session, no model, app, capture or input."""
import asyncio
import json
import unittest
from unittest.mock import AsyncMock, patch

import test_sidekick_planner as planner
from freefall.commands import Command, Rejected, parse_line
from freefall.elements import LOCAL_ELEMENTS, ElementStore, parse_table
from freefall.server.dispatch import SessionBrain
from freefall.types import Frame


def payload(names, seq=1, table="t1", **more):
    return dict(table=table, frame_seq=seq, frame=[320, 180], elements=[
        dict(n=n, role="AXButton", title=name, x=10, y=10, w=20, h=10) for n, name in enumerate(names, 1)], **more)


class ParserTests(unittest.TestCase):
    table = parse_table(payload(["Save", "Search"]))

    def one(self, line, elements=True):
        return parse_line(line, width=320, height=180, elements=self.table if elements else None)

    def test_element_lines_small_models_write(self):
        for line in ["press #2", "press KEY[2]", "press KEY #2", "press [2]", "press [#2]", "press button 2",
                     "click KEY[2]", "click [2]", "click(#2)", 'press #2 "Search"', "press (2)"]:
            cmd = self.one(line)
            self.assertIsInstance(cmd, Command, line)
            self.assertEqual((cmd.verb, cmd.raw), ("el_press", "press #2"), line)
        for line in ['type #2 "a b"', 'type KEY[2] "a b"', 'type [2] "a b"', 'type field #2 "a b"', 'type [2]: "a b"']:
            self.assertEqual(self.one(line).raw, 'type #2 "a b"', line)

    def test_other_lines_keep_their_meaning(self):
        self.assertEqual(self.one("press 2").args["keys"], ["2"])
        self.assertEqual(self.one("press return").verb, "press")
        self.assertEqual(self.one("click 20 30").verb, "click")
        self.assertEqual(self.one("click(20, 30)").verb, "click")
        self.assertEqual(self.one('type "[2] things"').args["text"], "[2] things")
        for line in ["press #9", "press KEY[9]", "press #2 x2", 'press #2 "Save"', "press tab 2 times"]:
            got = self.one(line)
            self.assertFalse(isinstance(got, Command) and got.verb == "el_press", line)
        # No list this turn: an id means nothing.
        self.assertIsInstance(self.one("press KEY[2]", elements=False), Rejected)

    def test_wait_for_text(self):
        for line, want in [('wait for "Order placed"', ("Order placed", False, 15)),
                           ('wait until "Ready" 30', ("Ready", False, 30)),
                           ('wait gone "Loading…" 5 s', ("Loading…", True, 5)),
                           ('wait for "x" 5000 ms', ("x", False, 5)), ('wait for "x" 500', ("x", False, 60))]:
            cmd = self.one(line)
            self.assertEqual((cmd.verb, cmd.args["text"], cmd.args["gone"], cmd.args["s"]), ("wait_text", *want))
        self.assertEqual(self.one("wait 500").args, {"ms": 500})
        self.assertIsInstance(self.one('wait for ""'), Rejected)


class TableTests(unittest.TestCase):
    def test_a_short_list_keeps_what_matters(self):
        t = parse_table(payload([f"Item {i}" for i in range(100)]))
        t.elements[90]["title"] = "Shuffle library"
        t.elements[95]["layer"] = "menu"
        picked = t.pick(LOCAL_ELEMENTS, "shuffle my library")
        self.assertEqual(len(picked), LOCAL_ELEMENTS)
        self.assertEqual(picked, sorted(picked))
        self.assertLessEqual({1, 90, 95}, set(picked))
        self.assertEqual(len(t.lines(limit=LOCAL_ELEMENTS, task="shuffle")), LOCAL_ELEMENTS)
        self.assertIsNotNone(t.get(60))  # a line may still name one that was not listed

    def test_a_list_of_another_app_is_not_used(self):
        store = ElementStore()
        store.receive(payload(["Send"], app="Mail"))
        self.assertIsNone(store.for_frame(320, 180, "Safari"))
        self.assertIsNotNone(store.for_frame(320, 180, "Mail"))
        self.assertIsNotNone(store.for_frame(320, 180))


class RunTests(unittest.IsolatedAsyncioTestCase):
    fixture = planner.PlannerTests.fixture

    def session(self, *turns, names=("Save",), **kw):
        f = self.fixture(turns[0], turns=len(turns), wire=True, **kw)
        f.brain.elements = f.s.elements
        f.s.elements.receive(payload(names))
        f.contexts, plans = [], iter(turns)

        async def stream(messages, **_):
            f.calls += 1
            f.contexts.append(messages[-1].content)
            step = next(plans)
            for part in [step] if isinstance(step, str) else step:
                if callable(part):
                    part()
                    await asyncio.sleep(0)
                else:
                    yield part

        f.stream = stream
        f.brain._settle = AsyncMock(return_value=False)
        f.brain._verify_done = AsyncMock(return_value=0.9)
        return f

    async def test_tables_need_a_target_or_the_front_capability(self):
        f = self.fixture("")
        event = json.dumps(dict(type="ax.elements", data=payload(["Save"])))
        with self.assertRaisesRegex(ValueError, "target app"):
            await f.s.receive(event)
        f.s.capabilities = {"ax.elements.front"}
        await f.s.receive(event)
        self.assertEqual(len(f.s.elements.latest), 1)
        f.s.local = True
        self.assertFalse(f.s.reads_elements)

    async def test_the_planner_gets_the_list_and_presses_an_element(self):
        f = self.session("press KEY[1]\ndone \"saved\"\n")
        self.assertEqual((await f.brain.run("save it")).status, "done")
        self.assertIn('#1 button "Save"', f.contexts[0])
        self.assertEqual([c for c in f.commands if c != "done"], ["el_press"])

    @patch.dict("os.environ", SIDEKICK_ROUTED="1")
    async def test_an_element_press_is_one_click(self):
        f = self.session('press #1\npress #1\n', "press #1\n")
        f.name = "mlx:synthetic"
        f.s.current = f.s.tasks.add("Click Save", activate=True).id
        f.s.user_tasks.add(f.s.current)
        result = await SessionBrain.run(f.brain, "Click Save")
        self.assertEqual((result.status, f.calls, f.commands), ("unverified", 1, ["el_press"]))

    async def test_wait_holds_the_rest_of_the_turn(self):
        f = self.session('press #1\nwait for "Saved" 5\npress return\ndone "ok"\n')
        task = asyncio.create_task(f.brain.run("save, then confirm"))
        await asyncio.sleep(0.25)
        self.assertEqual([c for c in f.commands if c != "done"], ["el_press"])
        f.s.elements.receive(payload(["Saved"], 2, "t2"))
        self.assertEqual((await task).status, "done")
        self.assertEqual(f.commands, ["el_press", "press", "done"])
        self.assertNotIn("wait_text", f.commands)

    async def test_an_expired_wait_drops_the_rest(self):
        f = self.session('wait for "Saved" 1\npress return\ndone "ok"\n', 'done "gave up"\n')
        with patch("freefall.brain.loop.MAX_TEXT_WAITS_S", 0.2):
            await f.brain.run("x")
        self.assertEqual(f.commands, ["done"])
        self.assertIn("still not there", f.contexts[1])
        self.assertNotIn("The user interrupted", f.contexts[1])
        f = self.session('wait gone "Save" 1\npress return\n', 'done "x"\n')
        f.s.elements.clear()
        await f.brain.run("x")
        self.assertIn("gives no element list", f.contexts[1])

    async def test_an_addition_replaces_the_rest_of_the_turn(self):
        f = None

        def say():
            self.assertTrue(f.brain.steer("make it red"))

        f = self.session(["press #1\n", say, "press return\n"], 'press #1\ndone "red"\n')
        result = await f.brain.run("draw a circle")
        self.assertEqual(result.status, "done")
        self.assertEqual(f.calls, 2)
        self.assertNotIn("press", f.commands)
        self.assertIn("draw a circle\nThe user then said: make it red", f.contexts[1])
        self.assertIn("The user just said: 'make it red'", f.contexts[1])
        self.assertFalse(f.brain.steer("too late"))

    async def test_an_addition_during_the_final_check_keeps_the_task_open(self):
        f = self.session('press #1\ndone "circle"\n', 'done "red circle"\n')

        async def verify(summary):
            if f.calls == 1:
                f.brain.steer("make it red")
            return 0.9

        f.brain._verify_done = verify
        result = await f.brain.run("draw a circle")
        self.assertEqual((f.calls, result.status, result.summary), (2, "done", "red circle"))

    async def test_an_addition_before_the_run_is_part_of_the_task(self):
        f = self.session('done "ok"\n')
        self.assertTrue(f.brain.steer("in blue"))
        await f.brain.run("draw a circle")
        self.assertIn("The user then said: in blue", f.contexts[0])
        self.assertEqual(f.calls, 1)

    async def test_steer_event_says_whether_it_was_taken(self):
        f = self.session('done "ok"\n')
        event = json.dumps(dict(type="input.text.steer", data=dict(text="make it red")))
        await f.s.receive(event)
        self.assertEqual(f.events[-1]["data"], dict(ok=False, text="make it red"))
        f.s.steerable = f.brain
        await f.s.receive(event)
        self.assertTrue(f.events[-1]["data"]["ok"])
        for text in ("", " ", 5, "x" * 2001):
            with self.assertRaises(ValueError):
                await f.s.receive(json.dumps(dict(type="input.text.steer", data=dict(text=text))))

    async def test_the_app_can_keep_the_history_itself(self):
        s = self.fixture("").s
        t = s.tasks.add("one")
        await s.receive(json.dumps(dict(type="memory.set", data=dict(text="Earlier: x", history=False))))
        s.remember(t, "done")
        self.assertEqual(s.history, [])
        await s.receive(json.dumps(dict(type="memory.set", data=dict(text="Earlier: x"))))
        s.remember(t, "done")
        self.assertEqual(len(s.history), 1)


if __name__ == "__main__":
    unittest.main()
