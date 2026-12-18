"""Local coordinate contracts. No model load, capture, input or network."""
import unittest

from freefall.brain.prompt import build_context, system_prompt
from freefall.commands import Command, Rejected, coordinate_space, grid_to_px, parse_all
from freefall.elements import parse_table
from freefall.providers.mlx_local import MLXProvider
from freefall.types import Frame


class PlannerCoordinates(unittest.TestCase):
    def test_local_gemma_uses_grid_only_when_auto(self):
        provider = MLXProvider.__new__(MLXProvider)
        self.assertEqual(coordinate_space(provider, "auto"), "norm1000")
        self.assertEqual(coordinate_space(provider, "pixels"), "pixels")
        self.assertEqual(coordinate_space(object()), "pixels")

    def test_every_frame_size_and_grid_coordinate(self):
        # Every interior bin is [k * size / 1000, (k+1) * size / 1000).
        # Its start belongs in the containing pixel. The closed upper
        # endpoint touches the last pixel, even on frames wider than 1000.
        for size in range(1, 1281):
            actual = [grid_to_px(k, size) for k in range(1001)]
            expected = [k * size // 1000 for k in range(1000)] + [size - 1]
            if actual != expected:
                k = next(k for k in range(1001) if actual[k] != expected[k])
                self.fail(f"grid {k} on {size}px produced {actual[k]}, expected {expected[k]}")

    def test_parser_preserves_element_identity_and_scroll_amounts(self):
        for w, h in [(1280, 520), (633, 811), (1, 1), (800, 600), (1024, 768)]:
            table = parse_table(dict(table="case", frame_seq=0, frame=[w, h],
                                    elements=[dict(n=7, role="AXButton", title="Topics", x=w-1, y=h-1, w=1, h=1)]))
            for space in ("pixels", "norm1000"):
                frame = Frame(b"", w, h, 0)
                context = build_context(task="Open Topics", frame=frame, turn=1, max_turns=3, held="none",
                                        confirmed=[], feedback=[], cursor_px=(w-1, h-1), space=space,
                                        elements=table.lines(space))
                self.assertEqual("0-1000 grid" in system_prompt(space), space == "norm1000")
                self.assertEqual("0-1000 grid" in context, space == "norm1000")
                x, y = (1000, 1000) if space == "norm1000" else (w-1, h-1)
                text = f"press #7\nclick {x} {y}\nscroll {x} {y} -5 21\nclick {x+1} {y}"
                press, click, scroll, bad = parse_all(text, width=w, height=h, space=space, elements=table)
                self.assertEqual(press.args["el"], 7)
                self.assertEqual(press.args["table"], "case")
                self.assertIsInstance(bad, Rejected)
                for cmd in (click, scroll):
                    self.assertIsInstance(cmd, Command)
                    self.assertEqual((cmd.args["x"], cmd.args["y"]), (w-1, h-1))
                self.assertEqual((scroll.args["dx"], scroll.args["dy"]), (-5, 21))
