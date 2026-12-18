"""Inert local Sidekick planner benchmark. No screen, microphone or executor."""
import argparse
import asyncio
import io
import json
import math
import os
from pathlib import Path
import random
import sys
import time

os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")
os.environ.pop("SIDEKICK_AUDIO_PATH", None)
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Freefall" / "src"))

from PIL import Image, ImageDraw, ImageFont
from freefall.brain.prompt import build_context, system_prompt
from freefall.commands import Command, coordinate_space, parse_all
from freefall.elements import parse_table
from freefall.live.resolve import ProviderGrounder
from freefall.providers.mlx_local import MLXProvider
from freefall.types import Frame, Message


def scene(rng, index):
    w, h = [(1120, 670), (564, 840), (800, 600), (1280, 520), (720, 720), (1024, 768)][index % 6]
    dark = index % 4 in (1, 2)
    scale = 1 + (index // 3) % 2
    ink, fill, panel, paper = (("#f1f5f9", "#38475a", "#1b2532", "#10151e") if dark
                               else ("#1d2940", "#d9e3f0", "#ffffff", "#e8edf5"))
    image = Image.new("RGB", (w * scale, h * scale), paper)
    draw = ImageDraw.Draw(image)
    font = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", rng.randint(14, 18) * scale)

    def box(x, y, width, height, color, label):
        draw.rounded_rectangle((x * scale, y * scale, (x + width) * scale - 1, (y + height) * scale - 1),
                               radius=7 * scale, fill=color)
        if label:
            draw.text(((x + width / 2) * scale, (y + height / 2) * scale), label, fill=ink, font=font, anchor="mm")

    left, top = rng.randint(16, w // 9), rng.randint(16, h // 9)
    width, height = w - left - rng.randint(18, w // 9), h - top - rng.randint(18, h // 8)
    box(left, top, width, height, panel, "")
    draw.text(((left + 20) * scale, (top + 24) * scale), "Notebook   /   Workspace", fill=ink, font=font)
    columns = 2 if width < 600 else 3
    labels = rng.sample("Outline Preview Details Sort Reading List Layout Topics Tags Summary Columns Zoom".split(), 6)
    elements = []
    for i, label in enumerate(labels):
        bw, bh = rng.randint(111, 134), rng.randint(29, 48)
        col, row = i % columns, i // columns
        x = left + int((col + rng.uniform(.37, .63)) * width / columns) - bw // 2
        y = top + 68 + int((row + rng.uniform(.23, .78)) * (height - 68) / (6 // columns)) - bh // 2
        box(x, y, bw, bh, fill, label)
        elements.append(dict(n=i + 1, title=label, role="AXButton", x=x, y=y, w=bw, h=bh))
    buf = io.BytesIO()
    image.resize((w, h), Image.Resampling.LANCZOS).save(buf, "JPEG", quality=85)
    table = parse_table(dict(table="fixture", frame_seq=0, frame=[w, h], elements=elements))
    return Frame(buf.getvalue(), w, h, 0), table, rng.choice(elements)


def compact_scene(rng, index):
    """Dense toolbar, side navigation or dialog. Small labels and tight gaps."""
    w, h = rng.randint(782, 1280), rng.randint(476, 892)
    dark = index % 2
    bg, ink, fill = ("#191b21", "white", "#393e48") if dark else ("#f6f7fb", "#293347", "#dee4ef")
    image = Image.new("RGB", (w, h), bg)
    draw = ImageDraw.Draw(image)
    font = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", rng.randint(12, 15))
    labels = rng.sample("Pacific Indian Atlantic Arctic Baltic Adriatic Aegean Tasman Bering Red Coral Southern".split(), 8)
    elements = []
    style = index % 3
    margin = rng.randint(20, 60)
    origin = rng.randint(65, h - 8 * 39)
    for i, label in enumerate(labels):
        if style == 0:
            x, y = (w - 736) // 2 + i * 92, margin
        elif style == 1:
            x, y = (margin if dark else w - margin - 88), origin + i * 39
        else:
            x, y = w - margin - 379 + (i % 4) * 96, h - margin - 70 + (i // 4) * 37
        bw, bh = 88, rng.randint(24, 31)
        draw.rounded_rectangle((x, y, x + bw - 1, y + bh - 1), radius=5, fill=fill)
        draw.text((x + bw / 2, y + bh / 2), label, font=font, fill=ink, anchor="mm")
        elements.append(dict(n=i + 1, title=label, role="AXButton", x=x, y=y, w=bw, h=bh))
    buf = io.BytesIO()
    image.save(buf, "JPEG", quality=rng.choice([65, 75, 90]))
    table = parse_table(dict(table="compact", frame_seq=0, frame=[w, h], elements=elements))
    return Frame(buf.getvalue(), w, h, 0), table, rng.choice(elements)


def score(items, target):
    actions = items[:-1] if items and isinstance(items[-1], Command) and items[-1].verb == "done" else items
    if len(actions) != 1 or not isinstance(actions[0], Command):
        return "invalid", None
    cmd, args = actions[0], actions[0].args
    if cmd.verb == "el_press":
        return ("hit-id" if args["el"] == target["n"] else "wrong-id"), None
    if cmd.verb != "click" or args["button"] != "left" or args["count"] != 1:
        return "unexpected", None
    dx, dy = args["x"] - target["x"], args["y"] - target["y"]
    hit = 0 <= dx < target["w"] and 0 <= dy < target["h"]
    return ("hit-xy" if hit else "miss-xy"), round(math.hypot(dx - target["w"] / 2, dy - target["h"] / 2), 2)


async def main(args):
    rng = random.Random(args.seed)
    model = MLXProvider(args.model)
    start = time.monotonic()
    await model.warm()
    print(json.dumps(dict(load_s=round(time.monotonic() - start, 3), seed=args.seed)))
    arms = ["pixels", "norm1000", "accessibility"]
    if args.compact:
        grounder = ProviderGrounder("mlx:" + args.model, None)
        arms = ["pixels", "auto", "accessibility", "grounder"]
    for index in range(args.count):
        frame, table, target = (compact_scene if args.compact else scene)(rng, index)
        for arm in arms[index % len(arms):] + arms[:index % len(arms)]:
            space = coordinate_space(model) if arm in ("auto", "grounder") or (args.compact and arm == "accessibility") else (
                "norm1000" if arm == "norm1000" else "pixels")
            ax = table if arm == "accessibility" else None
            system = system_prompt(space, platform="macos", app_client=True, elements=bool(ax), draw=False)
            task = (f'Please select "{target["title"]}".' if args.compact else f'Click the "{target["title"]}" button once.')
            context = build_context(task=task, frame=frame, turn=1, max_turns=4, held="none", confirmed=[],
                                    feedback=[], space=space, elements=ax.lines(space) if ax else None)
            start = time.monotonic()
            messages = [Message("system", system), Message("user", context)]
            if arm == "grounder":
                point = await grounder.locate(target["title"], frame)
                reply = "click %s %s" % point if point else ""
                space = "pixels"  # locate already converted the point
                truncated = grounder.provider.timing.truncated
            else:
                reply = "".join([s async for s in model.stream(messages, images=[frame], tools=(), max_tokens=48)])
                truncated = model.timing.truncated
            ms = round(1000 * (time.monotonic() - start), 1)
            items = parse_all(reply, width=frame.width, height=frame.height, space=space, elements=ax)
            result, error = ("truncated", None) if truncated else score(items, target)
            print(json.dumps(dict(scene=index, size=[frame.width, frame.height], arm=arm, target=target, reply=reply,
                                  ms=ms, result=result, error=error, truncated=truncated)), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", help="Absolute directory of a downloaded Gemma 4 MLX model")
    parser.add_argument("--seed", type=int, default=1729)
    parser.add_argument("--count", type=int, default=12)
    parser.add_argument("--compact", action="store_true", help="Include the single-target grounder on dense layouts")
    asyncio.run(main(parser.parse_args()))
