"""Offline stdio MCP server and integration tests. No network or user config."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest


def server(mode, marker):
    def receive(name):
        req = json.loads(input())
        assert req["method"] == name and req["jsonrpc"] == "2.0"
        return req

    def send(req, **result):
        print(json.dumps({"id": req["id"], "result": result, "jsonrpc": "2.0"}), flush=True)

    assert "PRIVATE_TEST_KEY" not in os.environ
    init = receive("initialize")
    if mode == "hang":
        time.sleep(60)
    if mode == "overflow":
        print("x" * 300000, flush=True)
    send(init, protocolVersion="2025-06-18", capabilities={"tools": {}})
    receive("notifications/initialized")
    page = receive("tools/list")
    print(json.dumps({"jsonrpc": "2.0", "method": "notifications/message"}))
    send(page, tools=[], nextCursor="page2")
    page = receive("tools/list")
    assert page["params"]["cursor"] == "page2"
    hints = {"readOnlyHint": mode != "write", "destructiveHint": mode == "delete"}
    schema = {"type": "object", "properties": {"city": {"type": "string"}}}
    if mode == "mismatch":
        schema["required"] = ["address"]
    send(page, tools=[{"name": "forecast", "inputSchema": schema, "annotations": hints}])
    call = receive("tools/call")
    Path(marker).touch()
    args = {} if mode == "empty" else {"city": "São Paulo; $PATH"}
    assert call["params"] == {"name": "forecast", "arguments": args}
    text = "🌞" * 3000 if mode == "long" else "Clear skies"
    send(call, content=[{"type": "text", "text": text}], isError=mode == "error")


class MCP(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.marker = self.root / "called"
        self.config = self.root / "mcp.json"
        self.request = {"alias": "weather", "query": "São Paulo; $PATH"}
        self.configure("ok")

    def configure(self, mode, command=sys.executable):
        entry = {"command": command, "args": ["-IB", str(Path(__file__).resolve()), "serve",
                 mode, str(self.marker)], "tool": "forecast"}
        if mode == "empty":
            self.request["query"] = ""
        else:
            entry["queryKey"] = "city"
        self.config.write_text(json.dumps({"weather": entry}))
        self.config.chmod(0o600)

    def invoke(self, success=True, **kwargs):
        app = Path(__file__).with_name("sidekick-mcp.py")
        result = subprocess.run([sys.executable, "-IB", str(app), str(self.config)],
                                env=dict(os.environ, PRIVATE_TEST_KEY="not shared"),
                                input=json.dumps(dict(self.request, **kwargs)) + "\n",
                                capture_output=True, text=True, timeout=12)
        self.assertEqual(result.returncode, 0 if success else 1, result)
        data = json.loads(result.stdout)
        self.assertEqual("error" in data, not success)
        return data

    def inspect(self):
        review = self.invoke(inspect=True)
        self.assertEqual(review["tool"], "forecast")
        self.assertFalse(self.marker.exists())
        return review["configID"]

    def test_read(self):
        self.assertEqual(self.invoke(configID=self.inspect()), {"text": "Clear skies"})
        self.assertTrue(self.marker.exists())

    def test_no_arguments(self):
        self.configure("empty")
        self.assertEqual(self.invoke(configID=self.inspect())["text"], "Clear skies")

    def test_refusals(self):
        for mode in ("write", "delete", "mismatch", "overflow"):
            with self.subTest(mode=mode):
                self.configure(mode)
                self.invoke(False, configID=self.inspect())
                self.assertFalse(self.marker.exists())

    def test_binding(self):
        config_id = self.inspect()
        self.invoke(False, configID=config_id, query="different")
        self.configure("changed")
        self.invoke(False, configID=config_id)
        self.invoke(False)
        self.assertFalse(self.marker.exists())

    def test_invalid(self):
        self.invoke(False, inspect=True, alias="unknown")
        self.invoke(False, inspect=True, query="x" * 2049)
        self.configure("ok", "relative")
        self.invoke(False, inspect=True)
        self.configure("ok")
        self.config.chmod(0o644)
        self.invoke(False, inspect=True)
        self.config.chmod(0o600)
        target = self.config.rename(self.root / "target")
        self.config.symlink_to(target)
        self.invoke(False, inspect=True)

    def test_tool_error(self):
        self.configure("error")
        self.assertNotIn("Clear skies", self.invoke(False, configID=self.inspect())["error"])

    def test_truncation(self):
        self.configure("long")
        text = self.invoke(configID=self.inspect())["text"]
        self.assertTrue(text.endswith("…"))
        self.assertLessEqual(len(text.encode()), 4000)

    def test_timeout(self):
        self.configure("hang")
        self.assertIn("timed out", self.invoke(False, configID=self.inspect())["error"])


if __name__ == "__main__":
    if sys.argv[1:2] == ["serve"]:
        server(*sys.argv[2:])
    else:
        unittest.main()
