"""0.2.41: Live questions are answered by the brain that already holds the
planner's model (server/answer.py), not by a second process that loads the
same model again. Owner-only like a session, local model only, no tools, no
system audio, one at a time, and closing the socket stops the model."""

import asyncio
import io
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from freefall import server  # noqa: E402
from freefall.providers.base import StreamTiming  # noqa: E402
from freefall.server import answer  # noqa: E402

TOKEN = "t" * 64


class Scripted:
    """A local model double: streams `pieces`, records what it was asked and
    whether its stream was closed before the end."""

    def __init__(self, pieces=("Two ", "windows."), delay=0.0, truncated=False, fail=None):
        self.pieces, self.delay, self.truncated, self.fail = list(pieces), delay, truncated, fail
        self.calls = []
        self.sent = 0
        self.finished = False
        self.closed_early = False
        self.use_system_audio = True
        self.timing = StreamTiming()

    async def stream(self, messages, *, images=(), tools=(), max_tokens=800):
        self.timing = timing = StreamTiming()
        self.calls.append({"messages": messages, "images": list(images), "tools": tuple(tools), "max": max_tokens})
        try:
            timing.mark_headers()
            if self.fail is not None:
                raise self.fail
            for piece in self.pieces:
                if self.delay:
                    await asyncio.sleep(self.delay)
                timing.mark_token()
                self.sent += 1
                yield piece
            timing.input_tokens, timing.output_tokens, timing.truncated = 300, len(self.pieces), self.truncated
            self.finished = True
        finally:
            self.closed_early = not self.finished
            timing.mark_done()


def png(width=40, height=20):
    from PIL import Image

    buf = io.BytesIO()
    Image.new("RGB", (width, height), (10, 120, 200)).save(buf, "PNG")
    return buf.getvalue()


class Brain:
    """A hub on a loopback port with a scripted local model."""

    def __init__(self, provider=None, spec="mlx:/models/gemma", token=TOKEN):
        self.provider = provider or Scripted()
        self.hub = server.Hub(SimpleNamespace(provider=spec), owner_token=token)
        self.token = token
        self.made = 0
        self._nonce = 0

    async def __aenter__(self):
        from websockets.asyncio.server import serve

        def make(cfg):
            self.made += 1
            return self.provider

        self._make = answer.make_provider
        answer.make_provider = make
        self._logged = []
        self._log = answer._log
        answer._log = self._logged.append
        self._server = await serve(self.hub.websocket, "127.0.0.1", 0, max_size=8 << 20)
        self.port = self._server.sockets[0].getsockname()[1]
        return self

    async def __aexit__(self, *exc):
        answer.make_provider = self._make
        answer._log = self._log
        self._server.close()
        await self._server.wait_closed()

    def hello(self, nonce=None):
        if nonce is None:
            self._nonce += 1
            nonce = f"{self._nonce:032d}"
        data = {"owner_nonce": nonce}
        if self.token:
            data["owner_proof"] = server.owner_proof(self.token, server.OWNER_APP_ROLE, nonce)
        return nonce, json.dumps({"type": "answer.hello", "data": data})

    def connect(self, path=answer.PATH):
        from websockets.asyncio.client import connect

        return connect(f"ws://127.0.0.1:{self.port}{path}")

    async def ask(self, request=None, picture=None, hello=None):
        """Every event the brain sent for one question, and how it ended."""
        request = {"model": "/models/gemma", "system": "Be brief.", "prompt": "What is open?", "maxTokens": 64,
                   **(request or {})}
        events = []
        async with self.connect() as ws:
            nonce, first = self.hello()
            await ws.send(hello or first)
            try:
                ready = json.loads(await asyncio.wait_for(ws.recv(), 3))
                events.append(ready)
                if ready["type"] != "answer.ready":
                    return events
                await ws.send(json.dumps({"type": "answer.request", "data": request}))
                if picture is not None:
                    await ws.send(picture)
                while True:
                    msg = json.loads(await asyncio.wait_for(ws.recv(), 3))
                    events.append(msg)
                    if msg["type"] in ("answer.done", "answer.error"):
                        break
            except Exception as exc:
                events.append({"type": "closed", "why": type(exc).__name__})
        return events


def run(coro):
    return asyncio.run(coro)


class ValidateTests(unittest.TestCase):
    def test_limits(self):
        ok = {"system": "s", "prompt": "p", "maxTokens": 384}
        self.assertEqual(answer.validate(ok), ("s", "p", 384, False))
        self.assertEqual(answer.validate({**ok, "image": True})[3], True)
        self.assertEqual(answer.validate({"prompt": "p", "maxTokens": 1})[0], "")
        for bad in (
            None,
            [],
            {**ok, "prompt": "  "},
            {**ok, "prompt": 3},
            {**ok, "system": None},
            {**ok, "maxTokens": 0},
            {**ok, "maxTokens": 1025},
            {**ok, "maxTokens": 12.0},
            {**ok, "maxTokens": True},
            {**ok, "image": "yes"},
            {**ok, "image": 1},
            {**ok, "prompt": "é" * (answer.MAX_PROMPT // 2)},
        ):
            with self.assertRaises(answer.AnswerError, msg=repr(bad)[:60]) as raised:
                answer.validate(bad)
            self.assertEqual(raised.exception.code, "invalid")

    def test_only_the_model_the_app_chose(self):
        self.assertTrue(answer.same_model("/models/gemma", "/models/gemma"))
        self.assertTrue(answer.same_model("/models/x/../gemma", "/models/gemma"))
        for asked in (None, "", 3, "/models/other", "gemma"):
            self.assertFalse(answer.same_model(asked, "/models/gemma"), repr(asked))

    def test_a_hosted_provider_never_answers(self):
        made = []
        original, answer.make_provider = answer.make_provider, lambda cfg: made.append(cfg) or Scripted()
        try:
            for spec in ("openrouter:google/gemini", "anthropic:claude", "fake:demo", "openai-compatible:/models/gemma"):
                with self.assertRaises(answer.AnswerError) as raised:
                    answer.local_provider(SimpleNamespace(provider=spec), split(spec))
                self.assertEqual(raised.exception.code, "model")
            self.assertEqual(made, [])
            provider = answer.local_provider(SimpleNamespace(provider="mlx:/models/gemma"), "/models/gemma")
            self.assertFalse(provider.use_system_audio)
            with self.assertRaises(answer.AnswerError):
                answer.local_provider(SimpleNamespace(provider="mlx:/models/gemma"), "/models/other")
        finally:
            answer.make_provider = original

    def test_pictures(self):
        frame = answer.image_frame(png(40, 20))
        self.assertEqual((frame.width, frame.height), (40, 20))
        big = answer.image_frame(png(2600, 1300))
        self.assertLessEqual(big.width, 1280)
        self.assertLessEqual(big.height, 960)
        self.assertEqual(big.jpeg[:2], b"\xff\xd8")
        for bad in (b"", b"not a picture", "text", None, b"\x00" * (answer.MAX_IMAGE + 1)):
            with self.assertRaises(answer.AnswerError):
                answer.image_frame(bad)


def split(spec):
    return spec.partition(":")[2]


class AnswerTests(unittest.TestCase):
    def test_a_question_streams_and_ends_with_the_whole_answer(self):
        async def main():
            async with Brain() as b:
                return b, await b.ask()

        b, events = run(main())
        kinds = [e["type"] for e in events]
        self.assertEqual(kinds, ["answer.ready", "answer.delta", "answer.delta", "answer.done"], events)
        self.assertEqual("".join(e["data"]["text"] for e in events if e["type"] == "answer.delta"), "Two windows.")
        done = events[-1]["data"]
        self.assertEqual(done["text"], "Two windows.")
        self.assertEqual((done["inputTokens"], done["outputTokens"]), (300, 2))
        for key in ("queueMS", "firstMS", "totalMS"):
            self.assertIsInstance(done[key], int, key)
        call = b.provider.calls[0]
        self.assertEqual([(m.role, m.content) for m in call["messages"]],
                         [("system", "Be brief."), ("user", "What is open?")])
        self.assertEqual((call["images"], call["tools"], call["max"]), ([], (), 64))
        # A question never hears the Mac's audio, and the hub is free again.
        self.assertFalse(b.provider.use_system_audio)
        self.assertFalse(b.hub.answering)
        # The log has counts and times, never the words.
        self.assertTrue(b._logged and all("windows" not in line and "open" not in line for line in b._logged), b._logged)

    def test_the_brain_proves_itself_before_it_gets_a_prompt(self):
        async def main():
            async with Brain() as b:
                async with b.connect() as ws:
                    nonce, hello = b.hello()
                    await ws.send(hello)
                    ready = json.loads(await asyncio.wait_for(ws.recv(), 3))
                return b, nonce, ready

        b, nonce, ready = run(main())
        self.assertEqual(ready["type"], "answer.ready")
        self.assertEqual(ready["data"]["owner_proof"], server.owner_proof(TOKEN, server.OWNER_BRAIN_ROLE, nonce))
        self.assertEqual(b.provider.calls, [])

    def test_no_proof_no_answer(self):
        async def main():
            async with Brain() as b:
                stranger = await b.ask(hello=json.dumps({"type": "answer.hello", "data": {}}))
                wrong = await b.ask(hello=json.dumps(
                    {"type": "answer.hello", "data": {"owner_nonce": "n" * 32, "owner_proof": "0" * 64}}))
                nonce, hello = b.hello("r" * 32)
                first = await b.ask(hello=hello)
                replay = await b.ask(hello=hello)
                return b, stranger, wrong, first, replay

        b, stranger, wrong, first, replay = run(main())
        for events in (stranger, wrong, replay):
            self.assertEqual([e["type"] for e in events], ["closed"], events)
        self.assertEqual(first[-1]["type"], "answer.done")
        self.assertEqual(len(b.provider.calls), 1)

    def test_a_brain_started_by_hand_answers_without_a_token(self):
        async def main():
            async with Brain(token=None) as b:
                return await b.ask()

        events = run(main())
        self.assertIsNone(events[0]["data"]["owner_proof"])
        self.assertEqual(events[-1]["type"], "answer.done")

    def test_a_picture_goes_to_the_model_as_one_frame(self):
        async def main():
            async with Brain() as b:
                good = await b.ask({"image": True}, picture=png(64, 32))
                bad = await b.ask({"image": True}, picture=b"not a picture")
                text = await b.ask({"image": True}, picture="a text message")
                return b, good, bad, text

        b, good, bad, text = run(main())
        self.assertEqual(good[-1]["type"], "answer.done", good)
        frames = b.provider.calls[0]["images"]
        self.assertEqual([(f.width, f.height) for f in frames], [(64, 32)])
        for events in (bad, text):
            self.assertEqual(events[-1], {"type": "answer.error", "data": {"code": "invalid"}}, events)
        self.assertEqual(len(b.provider.calls), 1)
        self.assertFalse(b.hub.answering)

    def test_refusals_carry_a_code_and_nothing_else(self):
        async def main():
            out = {}
            async with Brain(spec="openrouter:google/gemini") as b:
                out["hosted"] = (await b.ask(), b.made)
            async with Brain() as b:
                out["other"] = (await b.ask({"model": "/models/other"}), b.made)
                out["invalid"] = (await b.ask({"maxTokens": 5000}), b.made)
            async with Brain(Scripted(truncated=True)) as b:
                out["length"] = (await b.ask(), b.made)
            async with Brain(Scripted(pieces=[" ", "\n"])) as b:
                out["empty"] = (await b.ask(), b.made)
            async with Brain(Scripted(pieces=["x" * 20000, "y" * 20000])) as b:
                out["long"] = (await b.ask(), b.made)
            async with Brain(Scripted(fail=RuntimeError("the secret prompt text"))) as b:
                out["inference"] = (await b.ask(), b.made)
                out["log"] = list(b._logged)
            return out

        out = run(main())
        for name, code, made in (("hosted", "model", 0), ("other", "model", 0), ("invalid", "invalid", 0),
                                 ("length", "length", 1), ("empty", "empty", 1), ("long", "length", 1),
                                 ("inference", "inference", 1)):
            events, count = out[name]
            self.assertEqual(events[-1], {"type": "answer.error", "data": {"code": code}}, (name, events))
            self.assertEqual(count, made, name)
        self.assertFalse(any("secret" in line for line in out["log"]), out["log"])
        self.assertNotIn("secret", json.dumps(out["inference"][0]))

    def test_hanging_up_stops_the_model_and_the_next_question_is_answered(self):
        async def main():
            slow = Scripted(pieces=["word "] * 200, delay=0.02)
            async with Brain(slow) as b:
                async with b.connect() as ws:
                    await ws.send(b.hello()[1])
                    await ws.recv()
                    await ws.send(json.dumps({"type": "answer.request", "data": {
                        "model": "/models/gemma", "prompt": "Describe everything.", "maxTokens": 512}}))
                    first = json.loads(await asyncio.wait_for(ws.recv(), 3))
                for _ in range(100):
                    if not b.hub.answering:
                        break
                    await asyncio.sleep(0.01)
                sent = slow.sent
                await asyncio.sleep(0.1)
                state = (first["type"], slow.closed_early, slow.sent == sent, b.hub.answering)
                slow.pieces, slow.delay, slow.finished = ["Done."], 0, False
                return state, sent, await b.ask(), list(b._logged)

        state, sent, again, logged = run(main())
        self.assertEqual(state, ("answer.delta", True, True, False))
        self.assertLess(sent, 200)
        self.assertEqual(again[-1]["data"]["text"], "Done.")
        self.assertIn("answer: stopped by the app", logged)

    def test_one_question_at_a_time(self):
        async def main():
            slow = Scripted(pieces=["a ", "b ", "c"], delay=0.15)
            async with Brain(slow) as b:
                first = asyncio.create_task(b.ask())
                for _ in range(100):
                    if b.hub.answering:
                        break
                    await asyncio.sleep(0.01)
                second = await b.ask()
                return await first, second, len(slow.calls)

        first, second, calls = run(main())
        self.assertEqual(first[-1]["type"], "answer.done", first)
        self.assertEqual(second[-1], {"type": "answer.error", "data": {"code": "busy"}})
        self.assertEqual(calls, 1)

    def test_a_silent_client_is_dropped_and_other_paths_are_still_refused(self):
        async def main():
            original = answer.HELLO_TIMEOUT_S
            answer.HELLO_TIMEOUT_S = 0.1
            try:
                async with Brain() as b:
                    async with b.connect() as ws:
                        silent = json.loads(await asyncio.wait_for(ws.recv(), 3))
                    async with b.connect("/v1/nothing") as ws:
                        try:
                            await asyncio.wait_for(ws.recv(), 3)
                            other = "open"
                        except Exception as exc:
                            other = type(exc).__name__
                    return silent, other, await b.ask()
            finally:
                answer.HELLO_TIMEOUT_S = original

        silent, other, after = run(main())
        self.assertEqual(silent, {"type": "answer.error", "data": {"code": "invalid"}})
        self.assertNotEqual(other, "open")
        self.assertEqual(after[-1]["type"], "answer.done")


class AudioSwitchTests(unittest.TestCase):
    def test_the_local_provider_can_leave_system_audio_out(self):
        import freefall.providers.mlx_local as mlx_local

        self.assertTrue(mlx_local.MLXProvider.use_system_audio)
        calls = []
        original = mlx_local._system_audio
        mlx_local._system_audio = lambda: calls.append("read") or None
        try:
            provider = object.__new__(mlx_local.MLXProvider)
            provider.supports_audio_in = True
            provider.path = "/models/gemma"
            stop = __import__("threading").Event()
            stop.set()  # stop right after the audio decision: no model is loaded here
            provider._generate([], (), 8, StreamTiming(), stop, lambda item: None)
            self.assertEqual(calls, ["read"])
            provider.use_system_audio = False
            provider._generate([], (), 8, StreamTiming(), stop, lambda item: None)
            self.assertEqual(calls, ["read"])
        finally:
            mlx_local._system_audio = original


if __name__ == "__main__":
    unittest.main()
