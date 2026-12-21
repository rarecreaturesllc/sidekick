"""Compile the current lifecycle decisions against inert Swift dependencies."""
from pathlib import Path
import subprocess
import tempfile

fixture = Path(__file__).resolve().with_suffix(".swift")
source = fixture.read_text(encoding="utf8")


def insert(tag, file, start, end="\n  }"):
    global source
    text = (fixture.parents[1] / "Sources" / (file + ".swift")).read_text(encoding="utf8")
    marker = "// @" + tag
    if text.count(start) != 1 or source.count(marker) != 1:
        raise ValueError(f"Review extraction of {file}.{tag}")
    i = text.index(start)
    j = text.index(end, i) + len(end)
    source = source.replace(marker, text[i:j])


insert("refresh", "LiveController", "private static let downloadNotice")
insert("start", "Sidekick", "private func startListening()")
insert("ending", "LiveController", "enum PlannerEnding {")
insert("tracking", "LiveController", "let failureCode = String(", "      failureStreak = (key, verb, code, count)\n    }")
insert("limits", "LiveController", "static func endsTurn(")
insert("pause", "LiveDrive", "func waitForUserPause(")
insert("sends", "LiveController", "struct LiveSends {", "\n}\n")
insert("replies", "CompanionController", "func reply(_ text: String)", "    response.orderFrontRegardless()\n  }")
insert("limit", "Speech", "static let maximumSeconds =", "\n")
insert("elapsed", "Design", "private func elapsed(")
with tempfile.TemporaryDirectory() as tmp:
    script = Path(tmp) / fixture.name
    script.write_text(source, encoding="utf8")
    exe = Path(tmp) / "lifecycle"
    subprocess.run(["swiftc", "-parse-as-library", script, fixture.parents[1] / "Sources/LiveIntent.swift", "-o", exe], check=True)
    subprocess.run([exe], check=True)
