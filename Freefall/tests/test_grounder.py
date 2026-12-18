"""Synthetic single-target model replies. No screen, provider connection or event."""
import unittest
from types import SimpleNamespace

from freefall.live.resolve import ProviderGrounder
from freefall.types import Frame


class GrounderTests(unittest.IsolatedAsyncioTestCase):
    async def test_only_one_untruncated_primary_click_is_evidence(self):
        frame = Frame(b"", 1280, 720, 0)
        for space in ("pixels", "norm1000"):
            expected = (640, 360) if space == "norm1000" else (500, 500)
            for text in ["click 500 500", "click 500 500 left x1", "click 500 500 right", "click 500 500 x2",
                         "double 500 500", "scroll 500 500 5 5", "inspect 500 500 5 5", "move 500 500",
                         'say "not found"', 'say "not found"\nclick 500 500', "click 500 500\nclick 12 13",
                         "click 500 500\npress return", "click 1281 500", "click 0 -1", "", "type 500 500"]:
                for truncated in (False, True):
                    async def stream(*args, **kwargs):
                        for piece in (text[:2], text[2:]):
                            yield piece

                    locator = ProviderGrounder.__new__(ProviderGrounder)
                    locator.provider = SimpleNamespace(coordinate_space=space, stream=stream,
                                                       timing=SimpleNamespace(truncated=truncated))
                    locator.calls = locator.input_tokens = locator.output_tokens = 0
                    good = not truncated and text in {"click 500 500", "click 500 500 left x1"}
                    with self.subTest(space=space, text=text, truncated=truncated):
                        self.assertEqual(await locator.locate("Reading", frame), expected if good else None)
