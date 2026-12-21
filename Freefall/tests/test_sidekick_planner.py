"""Planner and client-state regressions. In-memory session, no model, app, capture or input."""
import asyncio
import json
import unittest
from contextlib import nullcontext
from itertools import product
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from freefall.act.events import HeldState
from freefall.act.executor import ExecResult
from freefall.brain.loop import MAX_YIELDED_TURNS, BrainConfig
from freefall.brain.prompt import system_prompt
from freefall.commands import Rejected, parse_line
from freefall.decide.local import LocalDecider
from freefall.safety.gate import Verdict
from freefall.safety.killswitch import KillSwitch
from freefall.server.dispatch import (
    USER_ACTIVE,
    USER_ACTIVE_NOTE,
    USER_ACTIVE_PARTIAL,
    USER_ACTIVE_PARTIAL_NOTE,
    SessionBrain,
    WireSink,
    single_click_request,
)
from freefall.server.session import Session, failure_message
from freefall.types import Frame


class Replay:
    name = "fixture"
    confirm = None

    def __init__(self, *parts):
        self.parts, self.calls, self.events, self.commands = parts, 0, [], []
        self.s = Session(SimpleNamespace(ring_size=2, max_seconds=5), ws=self)
        self.s.mode, self.s.platform = "drive", "macos"
        self.s.ring.push(Frame(b"synthetic", 320, 180, 1))
        self.held, self.killswitch = HeldState(), KillSwitch()

    async def send(self, event):
        self.events.append(json.loads(event))

    async def stream(self, *args, **kwargs):
        self.calls += 1
        for part in self.parts:
            yield part

    async def execute(self, cmd, frame):
        self.s.sent_cmd_id = self.s.cmd_id
        self.commands.append(cmd.verb)
        return ExecResult(cmd)

    def release_all(self):
        return []


class Gate:
    confirm = None

    def __init__(self):
        self.held = set()

    def mouse_held(self):
        return False

    async def assess(self, *args, **kwargs):
        return Verdict("allow")

    async def finalize(self, cmd, verdict):
        return verdict


class PlannerTests(unittest.IsolatedAsyncioTestCase):
    @patch.dict("os.environ", SIDEKICK_ROUTED="1")
    async def test_drive_does_not_offer_or_encode_planner_region_copies(self):
        f = self.fixture()
        s = f.s
        s.cmd_id = "c_000000000001"
        s.modes = ["drive"]
        s.consent = False
        with self.assertRaisesRegex(ValueError, "requires explicit app consent"):
            await WireSink(s).execute(parse_line("copy 0 0 20 20"), s.ring.newest())
        s.consent = True  # The test client approved Drive, never a clipboard replacement.
        for space in ("norm1000", "pixels"):
            for pointer in (True, False):
                prompt = system_prompt(space, platform="macos", app_client=True, pointer=pointer)
                self.assertNotIn("copy X Y W H", prompt)
                self.assertIn('open "Name"', prompt)
        with patch("freefall.server.dispatch.crop_png") as crop:
            for line in ("copy 0 0 20 20", "COPY 7 4 130 88", "copy 310 170 50 50"):
                result = await WireSink(s).execute(parse_line(line), s.ring.newest())
                self.assertEqual(result.error, "region_copy_disabled")
            crop.assert_not_called()
        self.assertFalse(f.events)
        with patch.dict("os.environ", SIDEKICK_ROUTED="0"):
            self.assertIn("copy X Y W H", system_prompt(platform="macos", app_client=True))

    def fixture(self, *parts, turns=1, wire=False, **mode):
        f = Replay(*parts)
        s = f.s
        self.addCleanup(s.tasks.close)
        # No settle wait unless a test asks for one (tests/test_settle.py).
        cfg = BrainConfig(max_turns=turns, dry_run=mode.pop("dry_run", False), app_client=True,
                          platform="macos", app_response_timeout_s=0, replan_check=False,
                          settle_quiet_s=mode.pop("settle_quiet_s", 0), **mode)
        sink = WireSink(s) if wire else f
        if wire:
            sink.execute = f.execute
        f.brain = SessionBrain(provider=f, decider=LocalDecider(), executor=sink, gate=Gate(), ring=s.ring,
                               clock=s.clock, config=cfg, tasks=s.tasks, printer=lambda _: None)
        f.brain.run = f.brain._run  # bypass only the operating-system acting lock
        return f

    def test_single_click_does_not_cover_sequences(self):
        for suffix in [" again", " and type", " then scroll", " twice", " three times", ", then up", " x2"]:
            self.assertFalse(single_click_request("Click the control" + suffix), suffix)
        for other in ["Choose one", "Select a project", "Double click Next", "Click each row", "Click"]:
            self.assertFalse(single_click_request(other), other)

    @patch.dict("os.environ", SIDEKICK_ROUTED="1")
    async def test_direct_click_ends_on_acknowledgement(self):
        for task in ["Click Atlas.", "Please click on the first item once.", "Single-click “File”"]:
            for first in ["click 90 125", "double 90 125", "click 90 125 right", "click 90 125 x2", "press return"]:
                stream = first + '\nclick 91 125\ndone "Done"\n'
                for parts in [(stream,), tuple(stream)]:
                    with self.subTest(task=task, first=first, split=len(parts) > 1):
                        f = self.fixture(*parts, turns=2, wire=True)
                        f.name = "mlx:synthetic"
                        f.s.current = f.s.tasks.add(task, activate=True).id
                        f.s.user_tasks.add(f.s.current)
                        result = await SessionBrain.run(f.brain, task)
                        self.assertEqual((result.status, f.calls), ("unverified", 1))
                        self.assertEqual(f.commands, ["click"] if first == "click 90 125" else [])

    @patch.dict("os.environ", SIDEKICK_ROUTED="1")
    async def test_choose_only_stops_an_initial_single_click(self):
        # Identical pixels do not disprove an acknowledged click. The model
        # may repeat the same control at new coordinates or try a new target.
        for task, first, expected in [
            ("Choose Browse.", "click 90 125", ["click"]),
            ("Under Albums on the right, pick Summer.", "click 90 125", ["click"]),
            ("Give the settings tab on the left a click.", "click 90 125", ["click"]),
            ("Use the zoom button at the bottom of the canvas.", "click 90 125", ["click"]),
            ("Reveal the workspace details using Show details.", "click 90 125", ["click"]),
            ("Please expand the project details via the View details button.", "click 90 125", ["click"]),
            ("Show details using Expand details.", "double 90 125", []),
            ("Show details using Show details then click Back", "click 90 125", ["click", "click", "done"]),
            ("Show all details using Show details", "click 90 125", ["click", "click", "done"]),
            ("Reveal details using Show details twice", "click 90 125", ["click", "click", "done"]),
            ("Place my cursor inside the title field.", "click 90 125", ["click"]),
            ("In recent albums, go with Morning light.", "double 90 125", []),
            ("Pick Summer and apply.", "click 90 125", ["click", "click", "done"]),
            ("Take me to Summer under Albums.", "click 90 125", ["click", "click", "done"]),
            ("Choose the Message box.", "click 90 125 x2", []),
            ("Choose Show Details.", "double 90 125", []),
            ("Choose an item from File", "click 90 125", ["click", "click", "done"]),
            ("Choose Browse and apply", "click 90 125", ["click", "click", "done"]),
            ("Choose Field notes", "press down", ["press", "click"]),
            ("Select the next word", "press down", ["press", "click", "done"]),
        ]:
            for point in ("91 125", "260 70"):
                with self.subTest(task=task, first=first, point=point):
                    f = self.fixture(f'{first}\nclick {point}\ndone "Done"\n', turns=1, wire=True)
                    f.name = "mlx:synthetic"
                    f.s.current = f.s.tasks.add(task, activate=True).id
                    f.s.user_tasks.add(f.s.current)
                    result = await SessionBrain.run(f.brain, task)
                    self.assertEqual(f.commands, expected)
                    if "done" not in expected:
                        self.assertEqual(result.status, "unverified")

    @patch.dict("os.environ", SIDEKICK_ROUTED="1")
    async def test_progress_alone_never_verifies_a_selection(self):
        progress = product(("say", "done"), ("Task started", "TASK STARTED!", "Task started: Choosing history."))
        replies = [(*pair, "unverified") for pair in progress]
        replies += [("say", q, "asked") for q in ("Task started?", "Which item?", "Task started: Which item?")]
        for task, setup, (verb, phrase, expected) in product(
            ("Choose history", "Under Recent, pick History."), (False, True), replies
        ):
            with self.subTest(task=task, setup=setup, verb=verb, phrase=phrase):
                prefix = f'task add "{task}"\ntask activate 1\n' if setup else ""
                f = self.fixture(prefix + f'{verb} "{phrase}"\n', wire=True)
                f.name = "mlx:synthetic"
                f.brain.acting = nullcontext
                f.s.current = f.s.tasks.add(task, activate=True).id
                f.s.user_tasks.add(f.s.current)
                with patch.object(f.brain, "_verify_done", return_value=1.0) as verify:
                    result = await SessionBrain.run(f.brain, task)
                    verify.assert_not_called()
                self.assertEqual((result.status, f.calls), (expected, 1))
                self.assertEqual(f.commands, (["task", "task"] if setup else []) + [verb])

    @patch.dict("os.environ", SIDEKICK_ROUTED="1")
    async def test_replanned_navigation_requires_a_previous_ack(self):
        # Same location and a small aim correction on a fresh planner turn.
        # A stale reply had a command ID too, but never posted the first click.
        for goal in ("Take me to Maple under Folders", "Reveal extra context using Show context"):
            for second, suffix, stale, stop in [
                ("click 86 72", "", False, True),
                ("click 93 73", "", False, True),
                ("double 86 72", "", False, True),
                ("click 86 72", "", True, False),
                ("click 86 72", " then click again", False, False),
                ("click 86 72", " twice", False, False),
                ("click 250 72", "", False, False),
                ("click 86 124", "", False, False),
            ]:
                title = goal + suffix
                with self.subTest(title=title, second=second, stale=stale):
                    f = self.fixture("click 86 72\n", wire=True, turns=2)
                    f.name = "mlx:synthetic"
                    f.brain.acting = nullcontext
                    f.s.current = f.s.tasks.add(title, activate=True).id
                    f.s.user_tasks.add(f.s.current)

                    async def reply(cmd, frame):
                        f.parts = (second + "\n",)
                        f.s.ring.push(Frame(b"updated", 320, 180, frame.t + 1))
                        if stale and f.calls == 1:
                            f.s.sent_cmd_id = f.s.cmd_id
                            return ExecResult(cmd, error="stale_target")
                        return await f.execute(cmd, frame)

                    f.brain.executor.execute = reply
                    result = await SessionBrain.run(f.brain, title)
                    self.assertEqual(f.calls, 2)
                    self.assertEqual(f.commands, ["click"] if stop or stale else ["click", "click"])
                    self.assertEqual(len(result.timings), 1 if stop else 2)
                    self.assertEqual(bool(result.timings[0].extra.get("bounded_click_ack")), stop)
                    if stop:
                        self.assertEqual(result.status, "unverified")
                        self.assertEqual(result.timings[0].extra["cmd_id"], f.s.sent_cmd_id)
                    if stale:
                        self.assertEqual(result.timings[0].extra["error"], "stale_target")

    async def test_unsupported_success_is_one_unverified_turn(self):
        for prefix in ("", 'type "sample"\n'):
            for end in ("", "\n"):
                with self.subTest(prefix=prefix, end=end):
                    f = self.fixture(prefix, 'done "Completed"' + end, turns=3)
                    task = f.s.tasks.add("Change the preview", activate=True)
                    f.s.user_tasks.add(task.id)
                    f.s.current = task.id
                    with patch("freefall.server.session.log"):
                        await f.s.plan(f.brain, task)
                    events = [e["data"] for e in f.events if e["type"] in ("task.updated", "error")]
                    self.assertEqual([e.get("code") or e.get("state") for e in events],
                                     ["active", "unverified", "stopped"])
                    self.assertEqual(events[0]["origin"], "user")
                    self.assertEqual(events[0]["task_id"], events[-1]["task_id"])
                    self.assertEqual(events[-1]["notes"][-1], "Not verified: Completed")
                    self.assertEqual(f.calls, 1)
                    self.assertEqual(f.commands, (["type"] if prefix else []) + ["done"])

    async def test_nonacting_terminal_states_preserved(self):
        for line, mode, expected in [('say "What next?"', {}, "asked"),
                                     ('done "Presented"', {"guide": True}, "done"),
                                     ('done "Simulation"', {"dry_run": True}, "done")]:
            f = self.fixture(line, **mode)
            self.assertEqual((await f.brain.run("Show preview")).status, expected)

    async def test_task_metadata_cannot_finish_the_running_request(self):
        for last, terminal in [('say "Which one?"', "done"), ('done "Complete"', "stopped")]:
            with self.subTest(last=last):
                f = self.fixture(wire=True)
                s = f.s
                parent = s.tasks.add("Choose a folder", activate=True)
                s.user_tasks.add(parent.id)
                s.current = parent.id
                child = s.tasks.add("Compare folders")
                f.parts = [f"task done {child.id}\ntask done {parent.id}\n{last}\n"]
                s.modes, s.consent = ["drive"], True
                del f.brain.executor.execute  # real WireSink, synthetic ACK
                snapshots = []

                async def request(*args, **kwargs):
                    snapshots.append(s.describe_mcp(s.tasks.get(parent.id))["outcome"])
                    return {"ok": True}

                s.request = request
                with patch("freefall.server.session.log"):
                    await s.plan(f.brain, parent)
                self.assertEqual(snapshots, [None] * 3)
                events = [e["data"] for e in f.events if e["type"] == "task.updated"]
                updates = [e for e in events if e["task_id"] == parent.id]
                self.assertEqual([e["state"] for e in updates], ["active", terminal])
                self.assertEqual(updates[-1].get("needs_input"), True if terminal == "done" else None)
                self.assertEqual([e["state"] for e in events if e["task_id"] == child.id],
                                 ["queued", "done"])

    async def test_live_question_stops_dependent_work(self):
        for first in ("", "click 85 72\n"):
            for text in ("Which field?", "Please specify a destination."):
                f = self.fixture(turns=2 if first else 1)
                replies = iter(([first] if first else []) + [f'say "{text}"\n'])

                async def stream(*args, **kwargs):
                    yield next(replies)

                f.stream = stream
                s = f.s
                task = s.tasks.add("Show a preview", activate=True)
                s.user_tasks.add(task.id)
                s.current = task.id
                await s.plan(f.brain, task)
                messages = [e["data"] for e in f.events if e["type"] == "task.updated"]
                self.assertEqual([m["state"] for m in messages], ["active", "done"])
                self.assertNotIn("needs_input", messages[0])
                self.assertIs(messages[-1]["needs_input"], True)
                self.assertEqual(s.describe_mcp(s.tasks.get(task.id))["outcome"], "needs_input")
                count = len(f.events)
                await s.publish_tasks()
                self.assertEqual(len(f.events), count)
                s.asked.discard(task.id)
                await s.publish_tasks()
                self.assertEqual(len(f.events), count + 1)
                self.assertNotIn("needs_input", f.events[-1]["data"])

    async def test_unavailable_element_never_submits_the_next_line(self):
        for verb in ("type", "focus", "click", "press", "point"):
            for casing in (str.lower, str.title, str.upper):
                for ref in ("#1", "#bad", "#9999999"):
                    line = f"{casing(verb)} {ref}"
                    with self.subTest(line=line):
                        f = self.fixture(line, "\npress return\n")
                        await f.brain.run("Select the requested item")
                        self.assertEqual(f.commands, [])
                        self.assertIsInstance(parse_line(line), Rejected)
        self.assertIsNone(parse_line("Focus on the left side"))
        self.assertEqual(parse_line('Type "#draft"').args["text"], "#draft")

    async def test_focus_report_replaces_optional_identity(self):
        for private in (False, True):
            for info in ({}, {"frontmost_bundle": "fixture.other"}, {"frontmost_app": "Other"},
                         {"frontmost_app": None}, {"frontmost_app": "Fixture"}):
                with self.subTest(private=private, info=info):
                    f = self.fixture()
                    if private:
                        f.s.target_app, f.s.capture_mode = "Fixture", "app"
                    for report in ({"frontmost_app": "Fixture", "frontmost_bundle": "fixture.old"}, info):
                        await f.s.receive(json.dumps({"type": "client.state", "data": {"held": [], **report}}))
                    self.assertEqual(f.brain.frontmost_app(), info.get("frontmost_app"))
                    self.assertEqual(f.s.state.get("frontmost_bundle"), info.get("frontmost_bundle"))

    @patch.dict("os.environ", SIDEKICK_ROUTED="1")
    async def test_click_receipt_is_not_completion(self):
        for title, lines, expected in [
            ("Click Atlas", "click 90 125\nclick 91 125", True),
            ("Choose Atlas", "click 90 125", True),
            ("Choose Atlas", "press down\nclick 90 125", False),
            ("Click Atlas", "double 90 125", False),
            ("Click Atlas", "click 90 125 right", False),
            ("Prepare a draft", 'done "Click sent. Check the result."', False),
        ]:
            with self.subTest(title=title, lines=lines):
                f = self.fixture(lines + "\n", wire=True)
                f.name = "mlx:synthetic"
                # Keep the normal SessionBrain routing. The sink only records the synthetic ACK.
                del f.brain.run
                f.brain.acting = nullcontext
                s = f.s
                task = s.tasks.add(title, activate=True)
                s.user_tasks.add(task.id)
                s.current = task.id
                with patch("freefall.server.session.log"):
                    await s.plan(f.brain, task)
                messages = [e["data"] for e in f.events if e["type"] in ("task.updated", "error")]
                self.assertEqual([m.get("state") or m.get("code") for m in messages],
                                 ["active", "unverified", "stopped"])
                self.assertNotIn("click_sent", messages[0])
                self.assertIs(messages[-1].get("click_sent"), True if expected else None)
                if expected:
                    self.assertEqual(f.commands, ["click"])

    @patch.dict("os.environ", SIDEKICK_ROUTED="1")
    async def test_click_receipt_survives_only_owned_task_bookkeeping(self):
        for prefix, owned in [
            ('task add "Check folder"', True),
            ("task activate 1", True),
            ('task add "Check folder"\ntask activate 1', True),
            ('task add "Check folder"\ntask activate 2', False),
            ('task add "Check folder"\ntask activate 2\ntask activate 1', False),
            ('task add "Check folder"\npress down', False),
        ]:
            for fault in ("", "stale", "denied", "right", "double"):
                with self.subTest(prefix=prefix, fault=fault):
                    click = {"right": "click 90 125 right", "double": "double 90 125"}.get(fault, "click 90 125")
                    f = self.fixture(f"{prefix}\n{click}\n", wire=True)
                    f.name = "mlx:synthetic"
                    del f.brain.run
                    f.brain.acting = nullcontext
                    s = f.s
                    parent = s.tasks.add("Choose Atlas", activate=True)
                    s.user_tasks.add(parent.id)
                    s.current = parent.id

                    async def execute(cmd, frame):
                        result = await f.execute(cmd, frame)
                        if cmd.verb == "click":
                            if fault == "stale":
                                s.sent_cmd_id = "c_000000000001"
                            elif fault == "denied":
                                return ExecResult(cmd, error="denied")
                        return result

                    f.brain.executor.execute = execute
                    with patch("freefall.server.session.log"):
                        await s.plan(f.brain, parent)
                    updates = [e["data"] for e in f.events if e["type"] == "task.updated"]
                    final = [u for u in updates if u["task_id"] == parent.id][-1]
                    self.assertEqual(final["state"], "stopped")
                    self.assertNotIn("needs_input", final)
                    expected = owned and not fault
                    self.assertEqual([u for u in updates if u.get("click_sent")], [final] if expected else [])
                    if expected:
                        self.assertEqual([verb for verb in f.commands if verb != "task"], ["click"])
                        self.assertIn("unverified", [e["data"]["code"] for e in f.events if e["type"] == "error"])

    async def test_yield_to_user_comes_only_from_session_create(self):
        for data, expected in [({}, False), ({"yield_to_user": False}, False), ({"yield_to_user": "yes"}, False),
                               ({"yield_to_user": True}, True)]:
            with self.subTest(data=data):
                s = self.fixture().s
                s.cfg = SimpleNamespace(provider="fake:demo", decider="local", stt="off")
                with patch("freefall.server.session.voice_stays_local", return_value=False):
                    await s.create({"modes": ["dry-run"], "mode": "dry-run", **data})
                self.assertIs(s.yields, expected)

    async def test_user_input_nack_hands_the_command_back_and_the_task_goes_on(self):
        # Sidekick Live yields: the user's input means "not run, look again".
        # Esc once (user-input with stop) stops the task only; Esc twice
        # (escape) stops the live session too. Any NACK from a client that
        # never asked to yield stops, as before.
        for yields, scope, stop_flag, stops in [(True, "user-input", None, False), (True, "user-input", True, True),
                                                (True, "escape", None, True), (True, "permission", None, True),
                                                (False, "user-input", None, True)]:
            with self.subTest(yields=yields, scope=scope, stop=stop_flag):
                s = self.fixture().s
                s.yields = yields
                s.cmd_id = "c_000000000007"
                reply = asyncio.create_task(s.request(s.cmd_id, "computer.commands", 5, cmds=[]))
                await asyncio.sleep(0)
                nack = {"scope": scope, "cmd_ids": ["c_000000000006", s.cmd_id], "released": []}
                if stop_flag is not None:
                    nack["stop"] = stop_flag
                with patch.object(s, "stop", AsyncMock()) as stop, patch.object(s, "live_stop", AsyncMock()) as live:
                    await s.receive(json.dumps({"type": "computer.input.nack", "data": nack}))
                self.assertEqual((stop.await_count, live.await_count), (int(stops), int(scope == "escape")))
                if stops:
                    reply.cancel()
                else:
                    self.assertEqual(await reply, {"cmd_id": s.cmd_id, "ok": False, "error": "user_active"})

    async def test_a_command_given_back_unrun_replans_on_a_fresh_frame(self):
        # One turn: the turn given back unrun is planned again without counting.
        f = self.fixture("press a\n", turns=1, wire=True)
        f.brain.acting = nullcontext
        prompts = []
        stream = f.stream

        def record(*args, **kwargs):
            prompts.append(str(args))
            return stream(*args, **kwargs)

        f.stream = record

        async def reply(cmd, frame):
            f.parts = ("press a\n",)
            f.s.ring.push(Frame(b"updated", 320, 180, frame.t + 1))
            if f.calls == 1:
                f.s.sent_cmd_id = f.s.cmd_id
                return ExecResult(cmd, error="user_active")
            return await f.execute(cmd, frame)

        f.brain.executor.execute = reply
        result = await SessionBrain.run(f.brain, "Press a")
        self.assertEqual(f.calls, 2)
        self.assertEqual(f.commands, ["press"])
        self.assertFalse(f.brain.killswitch.stopped)
        self.assertEqual(result.timings[0].extra["error"], "user_active")
        self.assertNotIn(USER_ACTIVE_NOTE, prompts[0])
        self.assertIn(USER_ACTIVE_NOTE, prompts[1])

    def yielding(self, errors, turns):
        """A one-line plan whose first len(errors) replies are those errors."""
        f = self.fixture("press a\n", turns=turns, wire=True)
        f.brain.acting = nullcontext
        prompts = []
        stream = f.stream

        def record(*args, **kwargs):
            prompts.append(str(args))
            return stream(*args, **kwargs)

        f.stream = record

        async def reply(cmd, frame):
            f.parts = ("press a\n",)
            f.s.ring.push(Frame(b"updated", 320, 180, frame.t + 1))
            if f.calls <= len(errors):
                f.s.sent_cmd_id = f.s.cmd_id
                return ExecResult(cmd, error=errors[f.calls - 1])
            return await f.execute(cmd, frame)

        f.brain.executor.execute = reply
        return f, prompts

    async def test_a_line_the_user_cut_short_counts_and_says_it_may_have_partly_run(self):
        f, prompts = self.yielding([USER_ACTIVE_PARTIAL], turns=2)
        result = await SessionBrain.run(f.brain, "Press a")
        self.assertEqual(f.calls, 2)
        self.assertEqual(result.timings[0].extra["error"], USER_ACTIVE_PARTIAL)
        self.assertIn(USER_ACTIVE_PARTIAL_NOTE, prompts[1])
        self.assertNotIn(USER_ACTIVE_NOTE, prompts[1])
        # It counted as a turn: with one turn there is no second plan.
        f, _ = self.yielding([USER_ACTIVE_PARTIAL], turns=1)
        result = await SessionBrain.run(f.brain, "Press a")
        self.assertEqual((f.calls, result.status), (1, "max_turns"))

    async def test_waiting_for_the_user_does_not_use_up_the_tasks_time(self):
        f, _ = self.yielding([USER_ACTIVE] * 5, turns=1)
        waits, reply, now = [], f.brain.executor.execute, [0.0]
        f.brain.clock = SimpleNamespace(now=lambda: now[0])
        f.brain.on_user_wait = waits.append

        async def slow(cmd, frame):
            now[0] += 50 if f.calls <= 5 else 0  # five waits: 250 s against a 120 s limit
            return await reply(cmd, frame)

        f.brain.executor.execute = slow
        result = await SessionBrain.run(f.brain, "Press a")
        self.assertEqual((f.calls, result.status), (6, "max_turns"))
        self.assertEqual(sum(waits), 250)

    async def test_turns_given_back_unrun_are_bounded_and_never_succeed(self):
        f, _ = self.yielding([USER_ACTIVE] * 50, turns=2)
        result = await SessionBrain.run(f.brain, "Press a")
        self.assertEqual(f.calls, MAX_YIELDED_TURNS + 1)
        self.assertEqual(result.status, "user_active")
        self.assertFalse(f.brain.killswitch.stopped)
        self.assertEqual(failure_message(result), "Task unfinished: waiting for you to pause took too long")
