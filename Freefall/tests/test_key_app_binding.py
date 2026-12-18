"""0.2.41 incident: the planner pressed cmd+w with the wrong app in front.
The client refuses a destructive key while the app the task names is not
in front (`wrong_app`); the planner is told to bring that app forward with
`open`, in Drive too, and each turn says which app is in front."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from freefall.server.dispatch import recoverable  # noqa: E402


class WrongAppTests(unittest.TestCase):
    def test_wrong_app_is_recoverable_in_drive_with_an_open_hint(self):
        hint = recoverable("wrong_app", "drive")
        self.assertIsNotNone(hint)
        self.assertIn('open "App name"', hint)
        self.assertIn("never a click", hint)

    def test_other_refusals_still_stop_a_drive_task(self):
        self.assertIsNone(recoverable("open_not_found", "drive"))
        self.assertIsNotNone(recoverable("open_not_found", "background"))
        self.assertIsNone(recoverable(None, "drive"))


class FrontmostContextTests(unittest.TestCase):
    def test_each_turn_names_the_frontmost_app(self):
        from freefall.brain.prompt import build_context
        from freefall.providers.base import Frame

        frame = Frame(jpeg=b"", width=100, height=50, t=1.0, seq=3)
        args = dict(task="Close the Finder window", frame=frame, turn=2, max_turns=10, held="none",
                    confirmed=[], feedback=[])
        self.assertIn("Frontmost app: Zed", build_context(**args, front_app="Zed").splitlines())
        self.assertNotIn("Frontmost app", build_context(**args))


if __name__ == "__main__":
    unittest.main()
