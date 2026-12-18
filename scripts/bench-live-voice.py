#!/usr/bin/env python3
"""Opt-in synthetic speech benchmark using the existing local Swift dependencies."""
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
RELEASE = ROOT / ".build/release"
WRAPPERS = ROOT / ".build/checkouts/FluidAudio/Sources"
SOURCES = ROOT / "Sources"


def main():
    if len(sys.argv) != 1:
        sys.exit("Run without arguments. This benchmark accepts no input audio.")
    objects = [RELEASE / (name + ".o") for name in ("FluidAudio", "FastClusterWrapper", "MachTaskSelfWrapper")]
    if any(not obj.is_file() for obj in objects) or not (RELEASE / "FluidAudio.swiftmodule").is_dir():
        sys.exit("No local Sidekick release objects. Skipping without downloading or rebuilding dependencies.")
    with TemporaryDirectory(dir=ROOT / ".build", prefix="bench-voice-") as directory:
        exe = Path(directory) / "fixture"
        subprocess.run([
            "swiftc", "-O", "-parse-as-library", "-swift-version", "5",
            "-target", "arm64-apple-macosx26.0", "-I", RELEASE,
            "-I", WRAPPERS / "FastClusterWrapper/include",
            "-I", WRAPPERS / "MachTaskSelfWrapper/include",
            SOURCES / "Speech.swift", SOURCES / "FillerRemoval.swift",
            SOURCES / "LiveRoute.swift", *sorted(SOURCES.glob("LiveGrammar*.swift")),
            ROOT / "Tests/LiveVoiceBenchmark.swift", *objects, "-lc++", "-o", exe,
        ], check=True, cwd=ROOT)
        subprocess.run([exe], check=True, cwd=directory)


if __name__ == "__main__":
    main()
