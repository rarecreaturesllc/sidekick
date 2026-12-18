"""Only synthetic JPEGs. No capture, input or application access."""
from dataclasses import replace
from io import BytesIO
import unittest

from PIL import Image, ImageDraw
from freefall.commands import Command
from freefall.server.dispatch import stale
from freefall.types import Frame, DisplayGeometry


def picture(x=0, y=0):
    im = Image.new("RGB", (400, 250), "white")
    if x or y:
        ImageDraw.Draw(im).rectangle([x, y, x+10, y+10], fill="black")
    out = BytesIO()
    im.save(out, "JPEG", quality=85)
    return out.getvalue()


class FrameFreshness(unittest.TestCase):
    def test_same_window_new_button_and_remapped_display(self):
        geom = DisplayGeometry(7, -800, 20, 800, 500)
        first = Frame(picture(), 400, 250, 1, display=geom)
        for verb in ["click", "double", "drag", "scroll", "move", "inspect"]:
            args = dict(x1=10, y1=20, x2=300, y2=180) if verb == "drag" else dict(x=10, y=20)
            action = Command(verb, args, verb)
            for label, changed, relevant in [
                ("under pointer", dict(jpeg=picture(10,20)), True),
                ("drop only", dict(jpeg=picture(300,180)), verb == "drag"),
                ("distant", dict(jpeg=picture(380,220)), False),
                ("heartbeat", dict(changed=False), False),
                ("resize", dict(width=401), True),
                ("crop moved", dict(meta={"region": [24, 31, 400, 250]}), True),
                ("driver scale changed", dict(meta={"scale": 2}), True),
                ("capture resumed", dict(meta={"hold_generation": 1}), True),
                ("missing pixels", dict(jpeg=b""), True),
                ("display", dict(meta={"display": 2}), True),
                ("same size shifted", dict(display=replace(geom, x=-780)), True),
                ("same size rescaled", dict(display=replace(geom, scale=1)), True),
            ]:
                for delay in (0, .001, 1.499, 1.5, 1.501, 20):
                    latest = replace(first, t=1+delay, seq=2, **changed)
                    with self.subTest(verb=verb, change=label, age=delay):
                        self.assertEqual(stale(action, first, latest, 1+delay), relevant and verb != "inspect")


    def test_missing_frame_is_not_permission_for_a_click(self):
        first = Frame(picture(), 400, 250, 1)
        self.assertTrue(stale(Command("click", {"x": 8, "y": 9}, "click 8 9"), first, None, 1))
        self.assertFalse(stale(Command("inspect", {}, "inspect"), first, None, 1))
