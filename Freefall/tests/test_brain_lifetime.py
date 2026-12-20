"""0.2.41: one brain per Live session. Its model loads when the brain starts
(--warm), every app session on it proves the owner token afresh, and each
planner turn writes one timing line (counts and times only)."""

import asyncio
import json
import os
import socket
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from freefall import cli  # noqa: E402
from freefall.brain.loop import turn_timing_line  # noqa: E402
from freefall.providers.base import StreamTiming  # noqa: E402


class TurnTimingTests(unittest.TestCase):
    def test_a_local_turn_names_where_the_time_went(self):
        t = StreamTiming(request_start=10.0)
        t.headers_at, t.first_token_at, t.done_at = 10.5, 12.0, 12.75
        t.input_tokens, t.output_tokens, t.image_tokens, t.images = 1800, 40, 280, 1
        line = turn_timing_line(3, t, 410.4)
        self.assertEqual(
            line,
            "turn 3 timing: prompt_tokens=1800 image_tokens=280 images=1 output_tokens=40 "
            "queue_ms=500 prefill_ms=1500 gen_ms=750 step_done_check_ms=410",
        )

    def test_a_hosted_turn_or_an_early_done_has_gaps_not_errors(self):
        t = StreamTiming(request_start=1.0)
        t.first_token_at = 1.2
        self.assertIn("prefill_ms=200 gen_ms=- step_done_check_ms=-", turn_timing_line(1, t, None))
        self.assertEqual(turn_timing_line(2, None, 95), "turn 2 timing: no planner call step_done_check_ms=95")


class WarmFlagTests(unittest.TestCase):
    def test_serve_takes_warm(self):
        parser = cli.build_parser() if hasattr(cli, "build_parser") else None
        if parser is None:
            self.skipTest("no parser factory")
        args = parser.parse_args(["serve", "--warm", "--port", "1"])
        self.assertTrue(args.warm)
        self.assertFalse(parser.parse_args(["serve", "--port", "1"]).warm)

    def test_warm_at_start_loads_only_warm_vendors(self):
        from freefall import server

        calls = []

        class Fake:
            async def warm(self):
                calls.append("warm")

        import freefall.providers as providers

        original = providers.get_provider
        providers.get_provider = lambda spec, cfg=None: Fake()
        try:
            asyncio.run(server.warm_at_start(SimpleNamespace(provider="mlx:/models/x")))
            asyncio.run(server.warm_at_start(SimpleNamespace(provider="openrouter:a/b")))
        finally:
            providers.get_provider = original
        self.assertEqual(calls, ["warm"])


def _free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class SecondSessionTests(unittest.TestCase):
    """Two app sessions, one after the other, on one running brain."""

    def test_each_session_proves_the_owner_afresh_and_starts_clean(self):
        try:
            from websockets.asyncio.client import connect
        except ImportError:
            self.skipTest("websockets not installed")
        from freefall import server
        from freefall.config import Config

        token = "t" * 64
        N1, N2 = "a" * 32, "b" * 32
        port = _free_port()

        async def session(nonce, proof):
            async with connect(f"ws://127.0.0.1:{port}/v1/session") as ws:
                data = {"displays": [], "mode": "dry-run", "owner_nonce": nonce, "owner_proof": proof}
                await ws.send(json.dumps({"type": "session.create", "ts": 0, "data": data}))
                events = []
                try:
                    while True:
                        msg = json.loads(await asyncio.wait_for(ws.recv(), 3))
                        events.append(msg)
                        if msg["type"] == "computer.label.updated":
                            break
                except Exception as exc:
                    events.append({"type": "closed", "why": repr(exc)})
                return events

        async def main():
            os.environ["FREEFALL_OWNER_TOKEN"] = token
            cfg = Config()
            cfg.provider = "fake:demo"
            brain = asyncio.create_task(server.serve("127.0.0.1", port, cfg))
            for _ in range(100):
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                        break
                except OSError:
                    await asyncio.sleep(0.05)
            try:
                first = await session(N1, server.owner_proof(token, server.OWNER_APP_ROLE, N1))
                second = await session(N2, server.owner_proof(token, server.OWNER_APP_ROLE, N2))
                replay = await session(N1, server.owner_proof(token, server.OWNER_APP_ROLE, N1))
            finally:
                brain.cancel()
                await asyncio.gather(brain, return_exceptions=True)
            return first, second, replay

        first, second, replay = asyncio.run(main())
        for events, nonce in ((first, N1), (second, N2)):
            created = [e for e in events if e["type"] == "session.created"]
            self.assertEqual(len(created), 1, events)
            self.assertEqual(
                created[0]["data"]["owner_proof"], server.owner_proof(token, server.OWNER_BRAIN_ROLE, nonce)
            )
            self.assertFalse([e for e in events if e["type"].startswith("task")], events)
        self.assertNotEqual(first[0]["data"]["session"], second[0]["data"]["session"])
        # A used proof is good once: a replay gets no session.
        self.assertFalse([e for e in replay if e["type"] == "session.created"], replay)


if __name__ == "__main__":
    unittest.main()
