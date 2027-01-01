import asyncio
import unittest

from freefall.providers.base import Message
from freefall.providers.chatgpt import TOOL_NAME, ChatGPTProvider


class FakeCodex:
    """A Codex turn that calls the tool and would then think for a long time."""

    closed = False

    def __init__(self, calls):
        self.calls, self.queue = calls, asyncio.Queue()
        self.requests, self.replies = [], []

    async def request(self, method, params, timeout=60):
        self.requests.append((method, params))
        if method == "thread/start":
            return {"thread": {"id": "t"}}
        if method == "turn/start":
            for i, lines in enumerate(self.calls):
                self.queue.put_nowait({"id": i, "method": "item/tool/call",
                                       "params": {"tool": TOOL_NAME, "callId": f"c{i}", "arguments": {"lines": lines}}})
            return {"turn": {"id": "u"}}
        return {}

    def subscribe(self, thread_id):
        return self.queue

    def unsubscribe(self, thread_id):
        pass

    async def reply(self, msg, result=None, error=None):
        self.replies.append(msg["id"])


class ChatGPTTurnTests(unittest.TestCase):
    def run_turn(self, calls):
        async def go():
            codex = FakeCodex(calls)
            provider = ChatGPTProvider(turn_timeout_s=2)

            async def client():
                return codex

            provider._client = client
            out = [str(x) async for x in provider.stream([Message("user", "open it")])]
            await asyncio.sleep(0)
            return codex, out

        return asyncio.run(go())

    def test_the_first_commands_end_the_turn(self):
        codex, out = self.run_turn([["press #2", "wait 1"]])
        self.assertEqual("".join(out), "press #2\nwait 1\n")
        self.assertEqual(codex.replies, [0])
        self.assertEqual(codex.requests[-1], ("turn/interrupt", {"threadId": "t", "turnId": "u"}))

    def test_an_empty_call_does_not(self):
        codex, out = self.run_turn([[], ["done"]])
        self.assertEqual("".join(out), "done\n")
        self.assertEqual(codex.replies, [0, 1])


if __name__ == "__main__":
    unittest.main()
