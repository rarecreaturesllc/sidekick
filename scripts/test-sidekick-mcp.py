"""Offline stdio MCP server and integration tests. No network or user config."""
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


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
    if mode == "group":
        Path(marker).write_text(str(os.getpid()))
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

    def test_cancelled_server_stops(self):
        # Two signals in a row must not skip the cleanup.
        self.configure("group")
        request = json.dumps(dict(self.request, configID=self.inspect())) + "\n"
        app = Path(__file__).with_name("sidekick-mcp.py")
        process = subprocess.Popen([sys.executable, "-IB", str(app), str(self.config)],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        process.stdin.write(request)
        process.stdin.flush()
        while not (self.marker.exists() and self.marker.read_text()):
            time.sleep(0.02)
        process.terminate()
        process.terminate()
        self.assertIn("Cancelled", json.loads(process.communicate(timeout=5)[0])["error"])
        with self.assertRaises(ProcessLookupError):
            os.kill(int(self.marker.read_text()), 0)

    def test_signal_during_spawn(self):
        # A signal while the server starts waits until its process is known.
        spec = importlib.util.spec_from_file_location("bridge", Path(__file__).with_name("sidekick-mcp.py"))
        bridge = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(bridge)
        started = []

        class Spawn(subprocess.Popen):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                started.append(self)
                os.kill(os.getpid(), signal.SIGTERM)

        config_id = self.inspect()
        request = io.BytesIO((json.dumps(dict(self.request, configID=config_id)) + "\n").encode())
        saved = signal.getsignal(signal.SIGTERM), signal.getsignal(signal.SIGALRM)
        self.addCleanup(signal.signal, signal.SIGTERM, saved[0])
        self.addCleanup(signal.signal, signal.SIGALRM, saved[1])
        self.addCleanup(signal.alarm, 0)
        with mock.patch.object(bridge.subprocess, "Popen", Spawn), \
                mock.patch.object(bridge.sys, "stdin", mock.Mock(buffer=request)):
            with self.assertRaisesRegex(bridge.Refused, "Cancelled"):
                bridge.run(str(self.config))
        self.addCleanup(started[0].stdin.close)
        self.addCleanup(started[0].stdout.close)
        self.assertEqual(started[0].returncode, -signal.SIGKILL)

    def test_missing_config(self):
        self.config.unlink()
        self.assertIn("mcp.json", self.invoke(False, inspect=True)["error"])


if __name__ == "__main__":
    if sys.argv[1:2] == ["serve"]:
        server(*sys.argv[2:])
    else:
        unittest.main()
