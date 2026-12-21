"""Questions answered by the brain's own local model, with no tools.

Sidekick's Live questions ran in a second Python process that loaded the same
model as the planner. The two never fit in memory together, so a question
after a task, and a task after a question, each waited for a model to load.
This answers them from the brain that already holds the model: one WebSocket
per question at /v1/answer.

    app   -> {"type": "answer.hello", "data": {"owner_nonce", "owner_proof"}}
    brain -> {"type": "answer.ready", "data": {"owner_proof"}}
    app   -> {"type": "answer.request",
              "data": {"model", "system", "prompt", "maxTokens", "image"}}
    app   -> one binary message, the JPEG or PNG       (only when "image" is true)
    brain -> {"type": "answer.delta", "data": {"text"}}  (as the model writes)
    brain -> {"type": "answer.done", "data": {"text", "inputTokens",
              "outputTokens", "queueMS", "firstMS", "totalMS", "peakMiB"}}
          or {"type": "answer.error", "data": {"code"}}

Codes: invalid (the request or its picture), model (this brain does not hold
that local model), busy (another question is being answered), length (the
answer hit its limit), empty, inference (anything else).

The app proves the owner token before it sends a prompt and checks the
brain's proof before it sends one, as for a session. Closing the socket stops
the model. Only a local model answers: a brain that plans with a hosted
provider refuses, so a question's screenshot never leaves the Mac this way.
The model gets no tools and no system audio. Nothing of a prompt, a picture
or an answer is logged or put in an error: only counts and times.
"""

from __future__ import annotations

import asyncio
import io
import json
import os
import time

from websockets.exceptions import ConnectionClosed

from ..config import split_spec
from ..types import Frame, Message

PATH = "/v1/answer"
MAX_IMAGE = 6 * 1024 * 1024
MAX_PIXELS = 25_000_000
MAX_PROMPT = 32 * 1024  # system and prompt together, UTF-8 bytes
MAX_ANSWER = 32 * 1024
MAX_TOKENS = 1024
HELLO_TIMEOUT_S = 5.0
REQUEST_TIMEOUT_S = 10.0
# How long a question waits for the one before it to let go: the app hangs up
# on a question and asks the next at once, on another connection.
HANDOVER_S = 1.0
# Vendors whose model runs in this process. Never a hosted one.
LOCAL_VENDORS = frozenset({"mlx"})


class AnswerError(Exception):
    """A refusal with a code that is safe to send: never the cause's text."""

    def __init__(self, code: str):
        super().__init__(code)
        self.code = code


def validate(data) -> tuple[str, str, int, bool]:
    """(system, prompt, max tokens, expects a picture) or AnswerError("invalid")."""
    if not isinstance(data, dict):
        raise AnswerError("invalid")
    system, prompt, limit, image = data.get("system", ""), data.get("prompt"), data.get("maxTokens"), data.get("image")
    if (
        not isinstance(system, str)
        or not isinstance(prompt, str)
        or not prompt.strip()
        or len(system.encode()) + len(prompt.encode()) > MAX_PROMPT
        or type(limit) is not int
        or not 1 <= limit <= MAX_TOKENS
        or (image is not None and type(image) is not bool)
    ):
        raise AnswerError("invalid")
    return system, prompt, limit, image is True


def image_frame(raw) -> Frame:
    """The picture, checked and decoded once: JPEG or PNG. The model's own
    processor scales it to its token budget (about 960x620), so scaling and
    compressing it here first only cost time and detail."""
    if not isinstance(raw, (bytes, bytearray)) or not 0 < len(raw) <= MAX_IMAGE:
        raise AnswerError("invalid")
    try:
        from PIL import Image

        raw = bytes(raw)
        with Image.open(io.BytesIO(raw), formats=["JPEG", "PNG"]) as im:
            if im.width * im.height > MAX_PIXELS or getattr(im, "is_animated", False):
                raise AnswerError("invalid")
            im.draft("RGB", (1280, 960))  # a much larger JPEG decodes at a half or less, never below this
            pixels = im.convert("RGB")
            return Frame(raw, pixels.width, pixels.height, 0, meta={"pixels": pixels})
    except AnswerError:
        raise
    except Exception:
        raise AnswerError("invalid") from None


def same_model(asked, configured: str) -> bool:
    """The app names the model it chose; the brain answers only with that one."""
    if not isinstance(asked, str) or not asked or not configured:
        return False
    if asked == configured:
        return True
    return os.path.isabs(asked) and os.path.isabs(configured) and os.path.realpath(asked) == os.path.realpath(configured)


def make_provider(cfg):
    """The brain's provider for one answer. Replaced in tests."""
    from ..providers import get_provider

    return get_provider(cfg.provider, cfg)


def local_provider(cfg, asked):
    vendor, model = split_spec(cfg.provider)
    if vendor not in LOCAL_VENDORS or not same_model(asked, model):
        raise AnswerError("model")
    try:
        provider = make_provider(cfg)
    except Exception:
        raise AnswerError("model") from None
    # The planner may hear the Mac's audio; a question never does.
    provider.use_system_audio = False
    return provider


def _event(raw, kind: str) -> dict:
    if not isinstance(raw, str):
        raise AnswerError("invalid")
    try:
        msg = json.loads(raw)
    except ValueError:
        raise AnswerError("invalid") from None
    if not isinstance(msg, dict) or msg.get("type") != kind or not isinstance(msg.get("data"), dict):
        raise AnswerError("invalid")
    return msg["data"]


async def _send(ws, kind: str, **data) -> None:
    await ws.send(json.dumps({"type": kind, "data": data}, ensure_ascii=False))


def _ms(later, earlier):
    return None if later is None or earlier is None else max(0, int(1000 * (later - earlier)))


def _peak_mib():
    try:
        import mlx.core as mx

        return int(mx.get_peak_memory()) // 1048576
    except Exception:
        return None


async def _generate(ws, provider, system: str, prompt: str, frames, limit: int) -> dict:
    messages = [Message("system", system)] if system else []
    messages.append(Message("user", prompt))
    parts: list[str] = []
    size = 0
    stream = provider.stream(messages, images=frames, tools=(), max_tokens=limit)
    try:
        async for token in stream:
            text = str(token)
            size += len(text.encode())
            if size > MAX_ANSWER:
                raise AnswerError("length")
            parts.append(text)
            await _send(ws, "answer.delta", text=text)
    finally:
        # Stops the model when the socket closed or the answer ran too long.
        await stream.aclose()
    timing = provider.timing
    if getattr(timing, "truncated", False):
        raise AnswerError("length")
    text = "".join(parts).strip()
    if not text:
        raise AnswerError("empty")
    start = timing.request_start
    return {
        "text": text,
        "inputTokens": timing.input_tokens,
        "outputTokens": timing.output_tokens,
        "queueMS": _ms(timing.headers_at, start),
        "firstMS": _ms(timing.first_token_at, start),
        "totalMS": _ms(timing.done_at or time.monotonic(), start),
        "peakMiB": _peak_mib(),
    }


def _log(line: str) -> None:
    from .session import log

    log(line)


async def serve(hub, ws) -> None:
    """One question on one connection. Never raises for a bad client."""
    busy = None
    try:
        async with asyncio.timeout(HELLO_TIMEOUT_S):
            hello = _event(await ws.recv(), "answer.hello")
        proof = hub.owner_proof(hello)
        if proof is None and hub.owner_only:
            # The app's brain: another local process gets no answers from it.
            await ws.close(1008, "this brain serves only the app that started it")
            return
        await _send(ws, "answer.ready", owner_proof=proof)
        async with asyncio.timeout(REQUEST_TIMEOUT_S):
            request = _event(await ws.recv(), "answer.request")
            system, prompt, limit, pictured = validate(request)
            picture = await ws.recv() if pictured else None
        if hub.answering:
            await asyncio.wait({hub.answering}, timeout=HANDOVER_S)
        if hub.answering:
            raise AnswerError("busy")
        hub.answering = busy = asyncio.get_running_loop().create_future()
        provider = local_provider(hub.cfg, request.get("model"))
        frames = (await asyncio.to_thread(image_frame, picture),) if pictured else ()
        del picture, request
        job = asyncio.ensure_future(_generate(ws, provider, system, prompt, frames, limit))
        gone = asyncio.ensure_future(ws.wait_closed())
        try:
            await asyncio.wait({job, gone}, return_when=asyncio.FIRST_COMPLETED)
        finally:
            gone.cancel()
            if not job.done():
                # The app hung up (a new request, Stop, Live ended): stop the model.
                job.cancel()
                await asyncio.gather(job, return_exceptions=True)
                _log("answer: stopped by the app")
        if job.cancelled():
            return
        stats = job.result()
        _log(
            "answer: prompt_tokens={inputTokens} output_tokens={outputTokens} images={n} queue_ms={queueMS} "
            "first_ms={firstMS} total_ms={totalMS}".format(n=len(frames), **stats)
        )
        await _send(ws, "answer.done", **stats)
    except AnswerError as exc:
        _log(f"answer: refused ({exc.code})")
        await _refuse(ws, exc.code)
    except TimeoutError:
        await _refuse(ws, "invalid")
    except ConnectionClosed:
        pass
    except asyncio.CancelledError:
        raise
    except Exception as exc:
        # Its text may hold the prompt or the answer: the type only.
        _log(f"answer: failed ({type(exc).__name__})")
        await _refuse(ws, "inference")
    finally:
        if busy is not None:
            hub.answering = None
            busy.set_result(None)


async def _refuse(ws, code: str) -> None:
    try:
        await _send(ws, "answer.error", code=code)
    except ConnectionClosed:
        pass
