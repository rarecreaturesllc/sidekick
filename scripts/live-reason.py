"""Offline, tool-free, single-model reasoning over bounded local requests."""

import asyncio
import base64
import ctypes
import io
import json
import os
from pathlib import Path
import sys
import threading
import time

os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")
os.environ.pop("SIDEKICK_AUDIO_PATH", None)

MAX_LINE = 9 * 1024 * 1024
MAX_IMAGE = 6 * 1024 * 1024
MAX_PROMPT = 32 * 1024
MAX_ANSWER = 32 * 1024


def private_cache():
    """Keep Metal's compiled shaders in Sidekick's own folder, the only cache a
    confined model may use (model-sandbox.sb). Call before MLX is imported."""
    if name := os.environ.pop("SIDEKICK_MODEL_CACHE", None):
        try:
            ctypes.CDLL(None)._set_user_dir_suffix(name.encode())
        except AttributeError:
            pass  # not in this macOS: starts are slower, nothing else changes


def image_frame(encoded):
    from PIL import Image
    from freefall.providers.base import Frame

    raw = base64.b64decode(encoded, validate=True)
    if not (0 < len(raw) <= MAX_IMAGE):
        raise ValueError("image size")
    with Image.open(io.BytesIO(raw), formats=["JPEG", "PNG"]) as im:
        if im.width * im.height > 25_000_000 or getattr(im, "is_animated", False):
            raise ValueError("image dimensions")
        if im.width > 1280 or im.height > 960:
            im.thumbnail((1280, 960), Image.Resampling.LANCZOS)
            buf = io.BytesIO()
            im.convert("RGB").save(buf, "JPEG", quality=90)
            raw = buf.getvalue()
        return Frame(raw, im.width, im.height, 0)


async def generate(model, request, responses=None):
    import mlx.core as mx
    from freefall.providers.base import Message

    system, prompt, limit = request["system"], request["prompt"], request["maxTokens"]
    if (not isinstance(system, str) or not isinstance(prompt, str) or not prompt.strip()
            or len(system.encode()) + len(prompt.encode()) > MAX_PROMPT
            or type(limit) is not int or not 1 <= limit <= 1024):
        raise ValueError("invalid request")
    messages = [Message("system", system)] if system else []
    messages.append(Message("user", prompt))
    frames = [image_frame(request["image"])] if request.get("image") is not None else ()
    parts = []
    size = 0
    async for token in model.stream(messages, images=frames, tools=(), max_tokens=limit):
        size += len(token.encode())
        if size > MAX_ANSWER:
            raise ValueError("model output too long")
        parts.append(token)
        if token and responses is not None and request.get("stream") is True:
            print(json.dumps({"delta": token}, ensure_ascii=False), file=responses, flush=True)
    timing = model.timing
    text = "".join(parts).strip()
    if timing.truncated:
        return {"error": "length"}
    if not text:
        return {"error": "empty"}
    return {
        "text": text,
        "inputTokens": timing.input_tokens,
        "outputTokens": timing.output_tokens,
        "peakMiB": mx.get_peak_memory() // 1048576,
        "firstMS": int(1000 * (timing.first_token_at - timing.request_start)) if timing.first_token_at else None,
        "totalMS": int(1000 * (timing.done_at - timing.request_start)),
    }


async def serve(directory, requests, responses):
    from freefall.providers.mlx_local import MLXProvider

    model = MLXProvider(str(directory))
    if "--warm" in sys.argv:
        # Prime the vision path with generated pixels, never a desktop capture.
        # If a request is already waiting, prefer it to a synthetic prefill.
        import select
        try:
            await model.warm()
            if not select.select([requests], [], [], 0)[0]:
                from PIL import Image
                from freefall.providers.base import Frame, Message
                buf = io.BytesIO()
                Image.new("RGB", (1280, 720), "gray").save(buf, "JPEG")
                frame = Frame(buf.getvalue(), 1280, 720, 0)
                async for _ in model.stream([Message("user", "Color?")], images=[frame], tools=(), max_tokens=1):
                    pass
        except Exception:
            # A real request still gets the normal error and retry handling.
            pass
    while True:
        line = requests.readline(MAX_LINE + 1)
        if not line or len(line) > MAX_LINE or not line.endswith(b"\n"):
            return
        try:
            response = await generate(model, json.loads(line), responses)
        except Exception:
            # Exception strings can contain user data. Never send them to the
            # parent or write them to a log.
            response = {"error": "inference"}
        print(json.dumps(response, ensure_ascii=False), file=responses, flush=True)
        del line, response


def watch_parent(parent):
    while parent != 1 and os.getppid() == parent:
        time.sleep(1)
    os._exit(0)


if __name__ == "__main__":
    private_cache()
    threading.Thread(target=watch_parent, args=(os.getppid(),), daemon=True).start()
    # Native MLX imports and dependencies never share the JSON pipe.
    with os.fdopen(os.dup(1), "w", encoding="utf-8") as pipe:
        os.dup2(2, 1)
        asyncio.run(serve(Path(sys.argv[1]), sys.stdin.buffer, pipe))
