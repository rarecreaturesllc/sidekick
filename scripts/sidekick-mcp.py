"""One explicitly selected read-only MCP tool, over local stdio.

The config grants permission to execute trusted local software as this user.
Annotations are an extra check, not a sandbox. Never take a command, tool
name, or arguments other than one string value from the Live request.
"""
import hashlib
import json
import os
import re
import signal
import stat
import subprocess
import sys

VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26")
MAX_LINE = 256 * 1024


class Refused(Exception):
    pass


def require(ok, reason="Invalid MCP response."):
    if not ok:
        raise Refused(reason)


def read_config(path, alias, query):
    require(os.path.isabs(path), "Invalid MCP config path.")
    try:
        fd = os.open(path, os.O_NOFOLLOW | os.O_RDONLY | os.O_NONBLOCK)
    except OSError:
        raise Refused("Create mcp.json in Application Support/Sidekick as a private file (chmod 600).") from None
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
                and stat.S_IMODE(info.st_mode) == 0o600,
                "MCP config must be a private file owned by you (chmod 600).")
        data = handle.read(65537)
    require(len(data) <= 65536, "MCP config too large.")
    config = json.loads(data)
    require(isinstance(config, dict) and alias in config, "Unknown MCP alias.")
    entry = config[alias]
    require(isinstance(entry, dict) and set(entry) <= {"command", "args", "tool", "queryKey"},
            "Invalid MCP config.")
    command, args = entry.get("command"), entry.get("args", [])
    tool, key = entry.get("tool"), entry.get("queryKey")
    require(isinstance(command, str) and os.path.isabs(command)
            and isinstance(args, list) and all(isinstance(a, str) for a in args)
            and isinstance(tool, str) and re.fullmatch("[a-zA-Z0-9_.-]{1,128}", tool)
            and (key is None or isinstance(key, str) and key),
            "Invalid MCP config.")
    command = os.path.realpath(command)
    executable = os.stat(command)
    require(command.isprintable() and stat.S_ISREG(executable.st_mode) and executable.st_uid in {0, os.getuid()}
            and not executable.st_mode & 0o022 and os.access(command, os.X_OK),
            "Choose a trusted private or system executable.")
    identity = [alias, query, command, executable.st_dev, executable.st_ino, executable.st_ctime_ns]
    config_id = hashlib.sha256(data + json.dumps(identity).encode()).hexdigest()
    return [command, *args], tool, key, config_id


class Client:
    def __init__(self, process):
        self.process = process
        self.serial = 0

    def send(self, obj):
        raw = json.dumps(dict(obj, jsonrpc="2.0"), allow_nan=False).encode() + b"\n"
        require(len(raw) <= MAX_LINE)
        self.process.stdin.write(raw)
        self.process.stdin.flush()

    def request(self, method, **params):
        self.serial += 1
        self.send(dict(id=self.serial, method=method, params=params))
        for _ in range(32):
            line = self.process.stdout.readline(MAX_LINE + 1)
            require(len(line) <= MAX_LINE and line.endswith(b"\n"))
            obj = json.loads(line)
            require(isinstance(obj, dict) and obj.get("jsonrpc") == "2.0")
            if "method" in obj:
                if "id" in obj:
                    reply = ({"result": {}} if obj["method"] == "ping" else
                             {"error": {"code": -32601, "message": "Unsupported"}})
                    self.send(dict(reply, id=obj["id"]))
                continue
            require(type(obj.get("id")) is int and obj["id"] == self.serial
                    and "error" not in obj and isinstance(obj.get("result"), dict))
            return obj["result"]
        raise Refused("Too many MCP messages.")

    def find(self, name):
        page = {}
        for _ in range(8):
            result = self.request("tools/list", **page)
            require(isinstance(result.get("tools"), list))
            for tool in result["tools"]:
                if tool.get("name") == name:
                    return tool
            cursor = result.get("nextCursor")
            if not cursor:
                break
            require(isinstance(cursor, str))
            page = {"cursor": cursor}
        raise Refused("Configured MCP tool unavailable.")

    def query(self, name, key, value):
        init = self.request("initialize", protocolVersion=VERSIONS[0], capabilities={},
                            clientInfo={"name": "Sidekick", "version": "1.0"})
        require(init.get("protocolVersion") in VERSIONS
                and isinstance(init["capabilities"].get("tools"), dict),
                "Unsupported MCP server.")
        self.send({"method": "notifications/initialized"})
        tool = self.find(name)
        hints = tool.get("annotations", {})
        require(hints.get("readOnlyHint") is True and hints.get("destructiveHint", False) is False,
                "MCP tool is not marked read-only.")
        schema = tool["inputSchema"]
        args = {key: value} if key else {}
        require(schema.get("type") == "object" and set(schema.get("required", ())) <= args.keys()
                and (not key or schema["properties"][key]["type"] == "string"),
                "MCP input schema changed.")
        result = self.request("tools/call", name=name, arguments=args)
        require(result.get("isError", False) is False, "MCP tool failed.")
        text = "\n".join(part["text"] for part in result["content"] if part["type"] == "text")
        text = "".join(c for c in text if c.isprintable() or c in "\n\t").strip()
        require(text, "MCP tool returned no text.")
        raw = text.encode()
        return text if len(raw) <= 4000 else raw[:3997].decode("utf-8", "ignore") + "…"


class Interruption:
    """The time limit or a cancel, raised once so cleanup always finishes.

    While the server is being spawned the signal is held: raising inside
    Popen would lose the new process and leave it running.
    """
    def __init__(self):
        self.held = False
        self.reason = None

    def __call__(self, sig, _frame):
        if self.reason is None:
            self.reason = "MCP request timed out." if sig == signal.SIGALRM else "Cancelled."
            if not self.held:
                raise Refused(self.reason)

    def release(self):
        self.held = False
        require(self.reason is None, self.reason)


def run(path):
    interrupt = Interruption()
    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGALRM, interrupt)
    signal.alarm(8)
    data = json.loads(sys.stdin.buffer.readline(16384))
    alias, query = data["alias"], data.get("query", "")
    require(isinstance(alias, str) and re.fullmatch("[a-z][a-z0-9_-]{0,31}", alias)
            and isinstance(query, str) and len(query.encode()) <= 2048, "Invalid MCP request.")
    argv, name, key, config_id = read_config(path, alias, query)
    require(bool(key) == bool(query.strip()), "MCP query does not match configured inputs.")
    if data.get("inspect") is True:
        return {"command": argv[0], "tool": name, "configID": config_id}
    require(data.get("configID") == config_id, "Review the MCP configuration again.")
    interrupt.held = True
    proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, cwd="/", start_new_session=True,
                            env={"PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"})
    try:
        interrupt.release()
        return {"text": Client(proc).query(name, key, query)}
    finally:
        interrupt.held = True
        signal.alarm(0)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait(timeout=1)
        proc.stdin.close()
        proc.stdout.close()


if __name__ == "__main__":
    try:
        print(json.dumps(run(sys.argv[1]), ensure_ascii=False))
    except Exception as exc:
        print(json.dumps({"error": str(exc) if isinstance(exc, Refused) else "MCP request failed."}))
        sys.exit(1)
