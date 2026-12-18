#!/usr/bin/python3
"""Build an isolated local queue fixture. Never import or run the source scheduler."""
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from zoneinfo import ZoneInfo


def seed_fixture(source, target):
    source = source.resolve(strict=True)
    target = target.resolve(strict=True)
    tmp = Path(tempfile.gettempdir()).resolve(strict=True)
    if target == tmp or not target.is_relative_to(tmp) or any(target.iterdir()):
        raise ValueError("An empty directory below the system temp folder is required.")
    if target.is_relative_to(source) or source.is_relative_to(target):
        raise ValueError("Test and production must be distinct.")
    os.umask(0o077)
    (target / "inbox").mkdir()
    names = [r["repo"] for r in json.loads((source / "inventory.json").read_bytes())
             if r["eligible"] and r.get("priority", True)]
    if len(names) != 9 or len(set(names)) != 9 or not all(
            re.fullmatch(r"[a-zA-Z0-9_][\w.-]*/[a-zA-Z0-9_][\w.-]*", name) for name in names):
        raise ValueError("Expected nine distinct inventory keys")
    # These are the reviewed user-supplied fixture versions. A test must
    # not execute arbitrary replacement Python from a writable directory.
    reviewed = {"night.py": "932b8bddf75b9bd2105745a0287b93a349d095ca0c369e5a50c7c80d2e1a739d",
                "test_manager.py": "8009d4137f1b8794c88f5613526f1348a2abad3f81cc1596bd120b08b6ac6683"}
    for file, expected in reviewed.items():
        data = (source / file).read_bytes()
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError("Review changed fixture scripts before executing")
        (target / file).write_bytes(data)
    (target / "inventory.json").write_text(json.dumps([
        dict(repo=name, branch="main", eligible=True, priority=True) for name in names]))
    start = datetime(2026, 12, 17, 20, 0, tzinfo=ZoneInfo("America/Denver"))
    (target / "clock").write_text(str(start.timestamp()))
    digest = hashlib.sha256((target / "night.py").read_bytes()).hexdigest()
    (target / "fixture.py").write_text(f"""
from pathlib import Path
import hashlib
import runpy
import time
fixture = Path(__file__).parent
if not (fixture / "synthetic").is_file():
    raise SystemExit("Missing test marker")
if hashlib.sha256((fixture / "night.py").read_bytes()).hexdigest() != "{digest}":
    raise SystemExit("Scheduler changed")
timestamp = float((fixture / "clock").read_text())
time.time = lambda: timestamp
runpy.run_path(str(fixture / "night.py"), run_name="__main__")
""")
    # No checkouts, files or Git history from the original projects are copied.
    env = dict(PATH="/usr/bin:/bin", LANG="en_US.UTF-8", GIT_CONFIG_GLOBAL="/dev/null",
               GIT_CONFIG_NOSYSTEM="1", GIT_ALLOW_PROTOCOL="file", GIT_TERMINAL_PROMPT="0")
    for index, name in enumerate(names):
        with tempfile.TemporaryDirectory(dir=target) as repo:
            def git(*args):
                subprocess.run(["/usr/bin/git", "-C", repo, "-c", "core.hooksPath=/dev/null",
                                "-c", "user.name=Fixture", "-c", "user.email=test@localhost",
                                *args], check=True, env=env, timeout=20)
            git("init", "-q", "-b", "main")
            (Path(repo) / "sample.txt").write_text(f"Synthetic project {index}\n")
            git("add", "sample.txt")
            git("commit", "-qm", "Synthetic starter")
            bundle = target / "seeds" / (name + ".bundle")
            bundle.parent.mkdir(parents=True, exist_ok=True)
            git("bundle", "create", str(bundle), "refs/heads/main")
    (target / "synthetic").write_text(digest)


if __name__ == "__main__":
    seed_fixture(Path(sys.argv[1]), Path(sys.argv[2]))
