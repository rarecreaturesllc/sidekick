"""Offline spoken command checks. Exercise the wire grammar without a client."""
import unittest

from freefall.commands import Command, parse_line
from freefall.instant import InstantError, match, plan


class SpokenCommands(unittest.TestCase):
    def assert_single(self, phrase, expected, app=None, platform="macos"):
        intent = match(phrase, app=app, platform=platform)
        self.assertIsNotNone(intent, phrase)
        lines = plan(intent, 1280, 720)
        self.assertEqual(lines, [expected], phrase)
        self.assertIsInstance(parse_line(lines[0]), Command)

    def test_open(self):
        for phrase, name in (
            ("Open Spotify.", "Spotify"),
            ("Open up Spotify!", "Spotify"),
            ("Hey Sidekick, open up the Safari app.", "Safari"),
            ("Can you open Safari?", "Safari"),
            ("Go to Spotify.", "Spotify"),
            ("Switch to Safari", "Safari"),
            ("Open up my system settings.", "System Settings"),
            ("Go to System Preferences", "System Settings"),
            ("Open up Calendar.", "Calendar"),
            ("Open my Documents folder.", "Documents"),
            ("Go to the Downloads folder.", "Downloads"),
            ("Open up the download folder.", "Downloads"),
            ("Open up example.com.", "https://example.com"),
        ):
            with self.subTest(phrase=phrase):
                self.assert_single(phrase, f'open "{name}"')

    def test_focus_once_in_browser(self):
        for phrase in (
            "Click on the URL.", "Click the U.R.L. bar!", "Click in the address bar.",
            "Go to the URL bar", "Focus the location bar", "Please select the U R L field.",
            "Open the address bar.", "Could you click on the URL bar?",
        ):
            with self.subTest(phrase=phrase):
                self.assert_single(phrase, "press cmd+l", app="Safari")
                self.assert_single(phrase, "press control+l", app="Firefox", platform="windows")
                for app in (None, "Notes", "Spotify"):
                    self.assertIsNone(match(phrase, platform="macos", app=app))
        self.assert_single("type open up!", 'type "open up"')
        self.assert_single('type "click on the URL bar"', 'type "click on the URL bar"')

    def test_defer_to_planner(self):
        for phrase in (
            "Open up Spotify and play Radiohead.", "Open Spotify. Play Radiohead.",
            "Go to Spotify and pull up the Radiohead radio station.",
            "Click on the URL and go to a folder.", "Open the folder.",
            "Go to the folder.", "Click the address.", "Open up my System Settings then mute.",
            "Open Safari and click on the URL bar.", "Go to the next paragraph.",
        ):
            with self.subTest(phrase=phrase):
                self.assertIsNone(match(phrase, app="Safari", platform="macos"))

    def test_link_validation(self):
        with self.assertRaises(InstantError):
            plan(match("Open up file:///etc/hosts"), 1280, 720)


if __name__ == "__main__":
    unittest.main()
