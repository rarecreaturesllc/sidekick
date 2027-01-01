"""Per-run bridge from the streaming planner to an acknowledging client."""

import base64
import math
import os
import re
import uuid
from contextlib import suppress
from io import BytesIO

from PIL import Image
from .. import draw
from ..act.quartz import DryRunBackend
from ..act.executor import Executor, ExecResult
from ..brain.loop import STOPPED_BEFORE_SEND, UNCERTAIN_EFFECT, Brain
from ..clock import ActionTiming
from ..commands import COORD_VERBS, ELEMENT_REF_VERBS, GUIDE_VERBS, MUTATING, POINTER, Command, describe_command, parse_line
from ..elements import _clean_text
from ..platforms import resolve_platform
from ..act.keys import normalize_key
from ..safety.gate import MODIFIER_KEYS, SafetyGate, _unside, presses_return, typed_spaces_only
from ..tasks.routines import Recording


def redacted(cmd) -> str:
    """The line for a host's diagnostics without anything typed or pasted
    and without coordinates: its verb, the keys it presses or holds, the
    element number it acts on. `press cmd+w`, `type`, `el_click #12`."""
    out = [cmd.verb]
    keys = cmd.args.get("keys")
    if isinstance(keys, list):
        out.append("+".join(str(k) for k in keys))
    elif isinstance(cmd.args.get("key"), str):
        out.append(cmd.args["key"])
    n = cmd.args.get("el")
    if isinstance(n, int) and not isinstance(n, bool):
        out.append(f"#{n}")
    return " ".join(out)[:80]


def target(cmd, frame):
    if cmd.verb in ELEMENT_REF_VERBS:
        el = cmd.args["element"]
        return dict(x=el["x"] + el["w"] // 2, y=el["y"] + el["h"] // 2, display=frame.meta.get("display", 0))
    if cmd.verb not in COORD_VERBS:
        return None
    a = cmd.args
    return dict(
        x=a.get("x", a.get("x1")),
        y=a.get("y", a.get("y1")),
        display=frame.meta.get("display", 0),
    )


CLIPBOARD_NOTICE = "I copied a picture to your clipboard. It replaced what you had copied before."

# A client that yields to the user (session.create yield_to_user) did not run
# a line because the user was using the mouse or keyboard: nothing was posted,
# the task goes on from a fresh look at the screen (session.user_active).
# USER_ACTIVE_PARTIAL: the user's input stopped a line after it had posted
# part of its input, so it may have partly happened.
USER_ACTIVE = "user_active"
USER_ACTIVE_PARTIAL = "user_active_partial"
USER_ACTIVE_NOTE = (
    "The user was using the mouse or keyboard, so that line did not run at all; look at the screen again and continue."
)
USER_ACTIVE_PARTIAL_NOTE = (
    "The user started using the mouse or keyboard while that line ran, so it stopped part way and may have partly "
    "happened; check the screen before repeating any of it."
)

# Windows Drive types one character per SendInput call with a 15 ms pause
# (keys.rs TYPE_GAP_MS, public #939, #1129): 1,000 characters take about 15 s,
# inside the 30 s the brain waits for a command. A longer line is refused here
# before it gets a command id, and the model is told to split it.
WINDOWS_DRIVE_TYPE_CHARS = 1_000


def type_too_long(cmd: Command, mode: str, platform: str | None) -> str | None:
    """The refusal for a Windows Drive `type` line over
    WINDOWS_DRIVE_TYPE_CHARS characters, else None."""
    if cmd.verb != "type" or mode != "drive" or resolve_platform(platform) != "windows":
        return None
    n = len(cmd.args.get("text", ""))
    if n <= WINDOWS_DRIVE_TYPE_CHARS:
        return None
    return (
        f"type of {n} characters refused: Windows Drive types at most {WINDOWS_DRIVE_TYPE_CHARS} "
        f"characters in one type line. Nothing was typed. Split the text into type lines of at most "
        f"{WINDOWS_DRIVE_TYPE_CHARS} characters each."
    )


def crop_png(frame, a):
    """`copy X Y W H`: that region of `frame` as a base64 PNG with its size,
    clipped to the frame, or None when nothing of it is inside."""
    try:
        img = Image.open(BytesIO(frame.jpeg))
        box = (max(0, a["x"]), max(0, a["y"]), min(img.width, a["x"] + a["w"]), min(img.height, a["y"] + a["h"]))
        if box[2] - box[0] < 2 or box[3] - box[1] < 2:
            return None
        crop = img.crop(box).convert("RGB")
        buf = BytesIO()
        crop.save(buf, "PNG")
    except Exception:
        return None
    return dict(png=base64.b64encode(buf.getvalue()).decode("ascii"), width=crop.width, height=crop.height)


# Coordinate lines that post no input and read the turn's own frame (the
# brain crops inspect's zoom from it before the client runs the line): a
# screen that changed since cannot make them act on the wrong thing.
READS_ITS_FRAME = frozenset({"inspect"})


def stale(cmd, frame, latest, now):
    if cmd.verb in ELEMENT_REF_VERBS:
        return False  # the client re-reads the element itself before acting
    if cmd.verb in READS_ITS_FRAME:
        return False  # posts no input; its zoom comes from the turn's own frame (public #938)
    point = target(cmd, frame)
    if not point or latest is frame or (cmd.verb not in POINTER and now - frame.t <= 1.5):
        return False
    # A fast response can still target a replaced button or a remapped crop.
    # Pixel equality alone cannot show the display stayed in the same place.
    if latest is None or (frame.width, frame.height, frame.display) != (latest.width, latest.height, latest.display):
        return True
    if any(frame.meta.get(k) != latest.meta.get(k) for k in ("display", "region", "scale", "hold_generation")):
        return True
    if frame.jpeg == latest.jpeg:
        return False
    x, y = point["x"], point["y"]
    u, v = cmd.args.get("x2", x), cmd.args.get("y2", y)
    box = (min(x, u) - 8, min(y, v) - 8, max(x, u) + 9, max(y, v) + 9)

    def pixels(f):
        with Image.open(BytesIO(f.jpeg)) as im:
            return im.crop(box).tobytes()

    try:
        return pixels(frame) != pixels(latest)
    except (OSError, ValueError):
        return True


def _reported_name(name: str) -> str:
    """A client's held-key name as the gate names it: mouse_left -> mouse,
    ctrl -> control, alt -> option, win -> cmd, rightctrl -> control. A name
    normalize_key does not know stays as sent, lowercased."""
    k = name.strip().lower()
    if k.startswith("mouse"):
        return "mouse"
    return _unside(normalize_key(k) or k)


class WireGate(SafetyGate):
    def __init__(self, session, decider):
        self.s = session
        cfg = session.cfg
        live = session.mode != "dry-run"
        super().__init__(
            decider,
            live=live,
            confirm=self.ask,
            threshold=cfg.risk_threshold,
            timeout_s=cfg.risk_timeout_s,
            # risk_check = "off" only applies to dry runs. In background and
            # drive mode, sends, deletes, purchases, payments and credentials
            # are always risk-checked, whatever the config file says; they ask
            # first unless the user turned confirmations off in the app.
            mode=cfg.risk_check if not live else "mutating",
            confirmations=getattr(session, "confirmations", True),
            platform=getattr(session, "platform", None),
            fast_path=cfg.risk_fast_path,
        )

        self.held = session.held
        self.line = session.typed_line

    def reported_held(self) -> set[str]:
        """Keys the client says are down (client.state `held`), named as the
        gate names them (mouse_left is the mouse). The Windows and Linux
        clients send ctrl, alt and win, the gate's rules say control, option
        and cmd, so each name goes through normalize_key and loses its side
        (rightctrl is control). A report the gate cannot read counts as every
        modifier held."""
        names = self.s.state.get("held", [])
        if not isinstance(names, list) or not all(isinstance(k, str) for k in names):
            return set(MODIFIER_KEYS)
        return {_reported_name(k) for k in names}

    # The gate's own held set holds only keys it approved; the client
    # reports what is really down. After a desync (a reconnect with cmd
    # still down, the set cleared on Paused or Listening) either can miss a
    # key, so a key either one holds counts: `press delete` under a reported
    # cmd asks like `press cmd+delete`.
    def held_keys(self, held=()):
        return super().held_keys(set(held) | self.reported_held())

    def mouse_held(self, held=()):
        return super().mouse_held(set(held) | self.reported_held())

    def recheck_return(self, cmd, verdict):
        # Only a missing focus report can be resolved by a fresh client read.
        # Never infer this permission from a string supplied by the planner.
        return (
            self.s.mode == "drive" and self.platform == "macos" and self.confirmations
            and verdict.action == "confirm" and verdict.reason == "the focused element is unknown"
            and type(verdict.risk) in (int, float) and 0 <= verdict.risk < self.threshold <= 1
            and self.s.state.get("held") == [] and self.s.frame_hold() is None
            and "ax_focus" not in self.s.state
            and cmd.verb == "press" and cmd.args.get("keys") == ["return"]
            and not self.held_keys() and not self.mouse_held()
            and self.line_check(cmd) is None
        )

    def recheck_typing(self, cmd, verdict):
        # Typed text whose only press is a space, on an unknown focus: the
        # host checks afresh that a text input has focus (a space typed
        # there is text) and the client checks it again before the first
        # key. Never routine, never for Return, Tab or a line break.
        return (
            self.s.mode == "drive" and self.platform == "macos" and self.confirmations
            and verdict.action == "confirm" and verdict.reason == "the focused element is unknown"
            and [dict(p) for p in verdict.parts] == [{"kind": "focus_unknown", "rule": "typed"}]
            and type(verdict.risk) in (int, float) and 0 <= verdict.risk < self.threshold <= 1
            and self.s.state.get("held") == [] and self.s.frame_hold() is None
            and "ax_focus" not in self.s.state
            and typed_spaces_only(cmd) and not self.chords()
            and not self.held_keys() and not self.mouse_held()
            and self.line_check(cmd) is None
        )

    async def ask(self, cmd, verdict):
        s = self.s
        key = uuid.uuid4().hex
        await s.label("Waiting for you")
        # A floor on the target names what the line lands on: `press space
        # (button "Delete selected")`, `press #2 (button "OK" in dialog ...)`.
        target = (
            verdict.reason.removeprefix("target is ")
            if verdict.reason.startswith("target is ")
            else (verdict.reason if verdict.reason.startswith("the focused element") else "")
        )
        what = f"{cmd.raw} ({target})" if target else describe_command(cmd)
        approved = await s.request(
            key,
            "confirm.request",
            60,
            confirm_id=key,
            cmd_id=s.cmd_id,
            summary=what + (" (held: " + ", ".join(sorted(self.held)) + ")" if self.held else ""),
            countdown_s=60,
            # False marks a Return that *requires* local review. Omit for
            # unrelated commands so the client never parses the summary.
            **({"recheck_return": self.recheck_return(cmd, verdict)}
               if self.platform == "macos" and s.mode == "drive" and presses_return(cmd)
               else {"recheck_return": False} if self.recheck_typing(cmd, verdict) else {}),
        )
        await s.label("Working")
        return approved is True

    async def finalize(self, cmd, v):
        v = self.ordered_verdict(cmd, v)
        s = self.s
        await s.emit(
            "computer.safety.finished",
            cmd_id=s.cmd_id,
            outcome="block" if v.action == "deny" else v.action,
            risk=v.risk,
            reason=v.reason,
            # Structured, for a host that answers without a prompt, and the
            # line without its text, for that host's diagnostics.
            **({"parts": list(v.parts), "command": redacted(cmd)} if v.action == "confirm" else {}),
        )
        return await super().finalize(cmd, v)


class DryRunOnly(ValueError):
    """A scripted (fake:) planner asked to act outside dry-run."""

    MESSAGE = (
        "The Demo model is scripted and runs in dry-run only. "
        "Switch to Dry-run, or pick a real model for Background or Drive."
    )

    def __init__(self, message: str = MESSAGE):
        super().__init__(message)


# How the apps name each keyed vendor (Settings > Models).
VENDOR_NAMES = {
    "openrouter": "OpenRouter",
    "openai": "OpenAI",
    "anthropic": "Anthropic",
    "gemini": "Gemini",
    "deepseek": "DeepSeek",
    "vercel": "Vercel AI Gateway",
    "typesafe": "Typesafe",
}


class MissingKey(ValueError):
    """The chosen model needs an API key that is not set (code `missing_key`).

    The message leads with "No key for <provider>." so it survives the Mac
    overlay's 40 characters."""

    def __init__(self, vendor: str, env: str, platform: str | None = None):
        """`platform`: the client's, from session.create (the Mac app sends none)."""
        self.vendor, self.env = vendor, env
        name = VENDOR_NAMES.get(vendor, vendor)
        if os.environ.get("FREEFALL_APP_KEYS") is not None:
            # Freefall.app started this brain (cli.APP_KEYS_ENV) and strips
            # inherited keys from it: a variable would never reach it.
            super().__init__(f"No key for {name}. Paste it in Settings > Models.")
        elif platform == "windows":
            # The Windows client has no settings screen. The brain keeps the
            # user's environment, and setx keeps the key for every later start.
            super().__init__(f"No key for {name}. Run setx {env} <your key> in a terminal, then start Freefall again.")
        elif platform == "linux":
            super().__init__(f"No key for {name}. Run export {env}=<your key>, then start Freefall from that terminal.")
        else:
            super().__init__(f"No key for {name}. Add it in Settings > Models, or export {env}=<your key>.")


SCRIPTED_VENDORS = {"fake"}


def scripted(spec: str | None) -> bool:
    """True for providers that replay a fixed script instead of looking at the screen."""
    return (spec or "").partition(":")[0].strip().lower() in SCRIPTED_VENDORS


class WireSink(Executor):
    def __init__(self, session, scripted=False):
        super().__init__(DryRunBackend(), session.clock)
        self.s = session
        # Set when a scripted planner drives this sink: its lines never leave dry-run.
        self.scripted = scripted
        self.clipboard_said = False
        # The brain's stop check (SessionBrain sets it): asked again after the
        # last await before a line is posted.
        self.stopping = lambda: False
        self.releasing = lambda: False

    async def execute(self, cmd, frame):
        s = self.s
        if self.scripted and not s.scripted_ok(s.mode):
            return ExecResult(cmd, error="dry_run_only")
        if s.mode == "guide" and cmd.verb not in GUIDE_VERBS:
            # The brain refuses these first; this holds even if a caller skips it.
            return ExecResult(cmd, error="guide_mode: Guide never acts")
        if cmd.verb == "say":
            await s.emit("say", text=cmd.args["text"])
        if cmd.verb == "task":
            await s.publish_tasks()
        if s.local:
            s.sent_cmd_id = s.cmd_id  # runs here, in the brain: not withdrawn
            res = await super().execute(cmd, frame)
            if cmd.verb == "scroll" and res.error is None:
                s.last_scroll = (s.clock.now(), cmd.args["dx"], cmd.args["dy"])
            return res
        s.validate_mode(s.mode)
        if stale(cmd, frame, s.ring.newest(), s.clock.now()):
            return ExecResult(cmd, error="stale_target")
        if cmd.verb == "inspect":
            await s.emit("ink.draw", shape="rect", params=cmd.args, color="#4285ff", ttl_ms=1200)
        item = dict(
            cmd_id=s.cmd_id,
            line=cmd.raw,
            seq=frame.seq,
            frame_seq=frame.seq,
            mode=s.mode,
        )
        if point := target(cmd, frame):
            item["target"] = point
        if cmd.verb == "copy":
            if s.mode == "drive" and os.environ.get("SIDEKICK_ROUTED") == "1":
                # A guessed rectangle is not authorization to replace the clipboard.
                return ExecResult(cmd, error="region_copy_disabled")
            # The picture is cut from the frame the model looked at, so it is
            # exactly what it asked for and nothing the client did not send.
            image = crop_png(frame, cmd.args)
            if image is None:
                return ExecResult(cmd, error="bad_command: nothing to copy in that region")
            item["image"] = image
        if cmd.verb in ELEMENT_REF_VERBS:
            if cmd.args.get("table") is None:
                return ExecResult(cmd, error="no element table")
            # The client resolves #N in this table and re-reads the element.
            item["element"] = dict(table=cmd.args["table"], n=cmd.args["el"])
            if cmd.args.get("ax_only"):
                # The line took the gate's fast path: no click or keys at the
                # element's centre if AX focus fails (ax_focus_failed).
                item["ax_only"] = True
        decided = s.clock.now()
        await s.label("Working")
        if self.stopping():
            # A stop or interrupt landed while the label went out: post nothing.
            return ExecResult(cmd, error=STOPPED_BEFORE_SEND)
        if cmd.verb != "release" and not self.releasing() and s.frame_hold(frame) is not None:
            # A hold can arrive during the gate, confirmation or label. Even
            # after recovery this line still belongs to its pre-hold frame.
            return ExecResult(cmd, error=s.held_message())
        s.sent_cmd_id = s.cmd_id
        reply = await s.request(s.cmd_id, "computer.commands", 30, cmds=[item])
        if not reply or reply.get("ok") is not True:
            observed = (reply or {}).get("observed")
            detail = observed.get("detail") if isinstance(observed, dict) else None
            return ExecResult(
                cmd,
                error=(reply or {}).get("error") or "no acknowledgement",
                detail=PARTLY_POSTED if (reply or {}).get("error") == "stale_target" and _number(reply.get("at"))
                else detail if detail in CLIENT_DETAILS else None,
            )
        if cmd.verb in MUTATING:
            acked = s.clock.now()
            s.acted.append((acked, cmd.verb, cmd.raw))
            s.action_times.append(
                dict(
                    line=cmd.raw,
                    frame_t=frame.t,
                    decided_t=decided,
                    posted_t=client_to_session(reply.get("at"), s.ring.newest()),
                    acked_t=acked,
                )
            )
        if cmd.verb == "copy" and s.mode != "dry-run" and not self.clipboard_said:
            # The picture replaced whatever the user had copied: say so, once per task.
            self.clipboard_said = True
            await s.emit("say", text=CLIPBOARD_NOTICE)
        if cmd.verb == "scroll":  # "again" / "a little more" repeat it (instant.py)
            s.last_scroll = (s.clock.now(), cmd.args["dx"], cmd.args["dy"])
        at = reply.get("at")
        client_t = (
            float(at) if isinstance(at, (int, float)) and not isinstance(at, bool) and math.isfinite(at) else None
        )
        result = ExecResult(cmd, posted_t=s.clock.now(), posted_client_t=client_t)
        observed = reply.get("observed")
        if cmd.verb == "open" and s.mode == "drive" and isinstance(observed, dict):
            display = observed.get("opened_app")
            if isinstance(display, str) and display.isprintable() and len(display) <= 256:
                result.opened_app = display
        return result


# Client refusals the planner can work around. Nothing was posted for any of
# them, so another turn is safe. A safety denial, a failed post or anything
# unknown still stops the task, and so does every refusal in Drive mode, where
# the real pointer and keyboard are in play.
RECOVERY_HINTS = {
    "no_target_app": 'no app is receiving input yet. Write open "App name" for the app you need, or click '
    "inside one of its windows first; system-wide shortcuts such as Spotlight do not work here.",
    "open_not_found": "no app or folder has that name on this computer. Use the exact app name, or do the job "
    "in an app that is already open.",
    "off_target_app": "this session is limited to one app, so another app or a folder cannot be opened. Do the "
    "task inside the shared app, or tell the user with say what you need them to share.",
    "element_disabled": "that element is disabled right now. Look at the screenshot for what must happen first.",
    "off_target_element": "that element is not in the app you are working in. Use the elements listed this turn.",
    "background_focus": "focusing that element would bring its app to the front, which Background mode never "
    "does. Click it by its position, or type into it with type #N; if it really needs focus, say so with say "
    "and ask the user to switch to Drive mode.",
    "wrong_app": "that key closes, quits, deletes or submits, and the app the task names is not in front. Bring "
    'it forward with open "App name" (never a click), then press the key on the next turn, when you can see '
    "that app in front.",
    "own_window": "one of Sidekick's own panels covers that point, and the screenshot does not show it. Reach the "
    "same thing another way: the keyboard, or a point well away from there.",
}
# observed.detail codes a client refusal may carry (ExecResult.detail).
CLIENT_DETAILS = {"front_changed"}
# A stale_target the client reports with a post time: its input had started
# (a drag, or text) when the screen changed, so it may have partly happened.
PARTLY_POSTED = "partly_posted"
# Refusals the planner can recover from in Drive too: the client posted nothing.
DRIVE_RECOVERABLE = {"wrong_app", "own_window", "element_disabled", "off_target_element"}
# Failures that only say a line missed its target or could not be confirmed.
# What ran before may still have finished the task, so the screen is judged
# (Brain._judge_unfinished). Every other code is a refusal and stands.
MISSED = {
    "target_changed", "off_target_element", "ax_focus_failed", "insertion_unverified", "replacement_unverified",
    "selection_unverified", "no acknowledgement",
}
MAX_RECOVERIES = 2  # refusals in a row before the task stops
FOCUS_REPORT_LAG_S = 1.2  # a client.state this long after a focus move reflects it


def _cmd_serial(cmd_id) -> int:
    """c_000000000012 -> 12; 0 for anything else (no command run yet)."""
    if isinstance(cmd_id, str) and cmd_id.startswith("c_") and cmd_id[2:].isdigit() and len(cmd_id) <= 24:
        return int(cmd_id[2:])
    return 0


def recoverable(error, mode):
    """The planner hint for a client refusal it may recover from, else None."""
    if not isinstance(error, str):
        return None
    code = error.split(":")[0].strip()
    if mode not in ("background", "dry-run") and code not in DRIVE_RECOVERABLE:
        return None
    return RECOVERY_HINTS.get(code)


def _number(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def client_to_session(at, frame):
    """A client-clock time on the session clock, offset by the newest frame
    (its client timestamp vs when it reached the brain; on loopback the
    upload time, a few ms, is the error). None without both."""
    client_ts = frame.meta.get("client_ts") if frame is not None else None
    if not isinstance(at, (int, float)) or not isinstance(client_ts, (int, float)):
        return None
    return at + (frame.t - client_ts)


def single_click_request(task: str) -> bool:
    """Restrict a short, direct click request. Never grants input permission."""
    text = task.strip().casefold().rstrip(".!")
    m = re.fullmatch(r"(?:please )?(?:single[- ])?click (?:on )?([\w '\"“”’-]{1,96})", text)
    return bool(m and _single_target(m[1].removesuffix(" once")))


_CHOICE_MODIFIERS = frozenset("""
    the a an any either neither some several few many more pair couple half dozen both none
    one four five six seven eight nine ten eleven twelve first last next previous best random
    if unless when once not no never except without for from in on by per via using through
    menu dropdown list range options items files choose select apply confirm submit send delete
    remove erase clear trash cancel undo save close open press scroll
""".split())


def direct_choice_request(task: str) -> bool:
    """Restrict short named choices only. Do not interpret paths, conditions or compound requests."""
    text = task.strip().casefold().rstrip(".!").removesuffix(" once")
    m = re.fullmatch(r"(?:please )?choose (?:the )?([a-z]{1,32}(?: [a-z]{1,32})?)", text)
    if m:
        return _single_target(m[1]) and _CHOICE_MODIFIERS.isdisjoint(m[1].split())

    # A location can qualify one named control. Do not infer completion of
    # navigation, shortcuts or compound tasks from a pointer receipt.
    name = r"([a-z]{1,32}(?: [a-z]{1,32})?)"
    side = r"(?: on the (?:left|right))?"
    place = rf"(?:(?:under|in|near|by|down by) (?:the )?{name}{side}, )?"
    text = text.removeprefix("please ")
    match = (
        re.fullmatch(rf"{place}(?:pick|choose|go with) (?:the )?{name}", text)
        or re.fullmatch(rf"give (?:the )?{name}{side} a click", text)
        or re.fullmatch(rf"use (?:the )?{name} button(?: at the (?:top|bottom) of the {name})?", text)
        # A details disclosure can move after the first click. Clicking
        # again at a new position can toggle it closed or hit another item.
        or re.fullmatch(r"(?:reveal|show|expand) (?:the )?((?:[a-z]{1,32} )?details) "
                        r"(?:using|via) (?:the )?(?:show|view|expand) details(?: button)?", text)
        or re.fullmatch(rf"(?:place|put) (?:my |the )?cursor (?:in|inside) (?:the )?{name} (?:box|field)", text)
    )
    return _named_slots(match)


def named_navigation(task: str) -> bool:
    """One named destination or disclosure qualified by its location or control."""
    text = task.strip().casefold().rstrip(".!").removeprefix("please ")
    slot = r"(?:the )?([a-z]{1,32}(?: [a-z]{1,32})?)"
    return _named_slots(
        re.fullmatch(rf"(?:take me|go|navigate) to {slot} (?:under|in) {slot}", text)
        or re.fullmatch(rf"(?:reveal|show|expand) {slot} (?:using|via) {slot}", text)
    )


def _named_slots(match) -> bool:
    if not match:
        return False
    words = " ".join(match.groups("")).split()
    return (_single_target(" ".join(words)) and _CHOICE_MODIFIERS.isdisjoint(words)
            and not {"up", "out", "apart", "off", "pick", "tap", "use", "give", "please", "under",
                     "with", "circumstances", "only", "later", "instead", "now", "once"}.intersection(words))


def _single_target(label: str) -> bool:
    return bool(label.strip()) and not re.search(
        r"\b(?:and|then|or|also|plus|followed|before|after|until|while|each|all|both|every|repeat|"
        r"twice|thrice|again|times|double|triple|multiple|another|two|three|x\d+|\d+x|click)\b", label
    )


class SessionBrain(Brain):
    _named_navigation = False
    _navigation_receipt = None
    _pending_click = None
    _single_click = False
    _direct_choice = False
    recording: Recording | None = None
    _recoveries = 0
    stops_on_refused_line = False  # _dispatch below stops or recovers on each line

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        if isinstance(self.executor, WireSink):
            self.executor.stopping = self._stopping
            self.executor.releasing = lambda: self._releasing

    def frontmost_app(self):
        """The client's last report (client.state); None in Private mode when
        another app is in front, or before the first report."""
        name = self.executor.s.state.get("frontmost_app")
        return name if isinstance(name, str) else None

    def notes_app(self):
        """The target app when the session has one (input goes only there),
        else the app the client reports in front."""
        return self.executor.s.target_app or self.frontmost_app()

    def clicks_keep_app(self):
        """Keys go to the target's process whatever a click hits: Background
        mode with a target app, or Private capture (Drive posts keys to the
        target's pid there). In Drive with Screen capture, or without a
        target, keys follow the app in front or the app last pointed at, and a
        click on a covered part of a window moves them."""
        s = self.executor.s
        return bool(s.target_app) and (s.mode == "background" or bool(s.private_capture))

    async def front_bundle(self):
        """The bundle id the client reports for the app input goes to
        (client.state `frontmost_bundle`: in Private mode the target's, only
        while it is in front). Trusted only from a report whose focus was read
        after the last command this session sent finished (`after_cmd` is that
        command): an older one may name Notes while a scroll since sent keys
        to Slack (a move or scroll does not mark focus as moved). No report
        that fresh: None, and Return asks."""
        s = self.executor.s
        bundle = s.state.get("frontmost_bundle")
        if not isinstance(bundle, str) or len(bundle) > 255 or self.client_focus() is None:
            return None
        focus = s.state.get("ax_focus")
        if not isinstance(focus, dict) or _cmd_serial(focus.get("after_cmd")) != s.serial:
            return None
        return bundle

    def _note_focus_moved(self):
        # Kept on the session, not this brain: each task (and each Insert)
        # gets a new brain, and the client's report may predate any of them.
        super()._note_focus_moved()
        s = self.executor.s
        s.focus_moved_t = self._focus_moved_t
        s.focus_moved_serial = s.serial

    def client_focus(self):
        """The focused element of the target app (the frontmost app without
        one) from the client's last client.state `ax_focus`: {role, title,
        context?}, where context is the title and text of the dialog around
        it. Untrusted app text, read only by the safety gate.

        None when the report may predate the last line that moved focus.
        `after_cmd` names the last command the client had run when it started
        reading focus; a focus-moving line with a later id makes the report
        stale however recently it arrived (a slow read reports old focus).
        A report without `after_cmd` counts only before any line moved focus.
        Also, a report counts only once it arrived FOCUS_REPORT_LAG_S after
        that line ran."""
        s = self.executor.s
        if getattr(s, "state_t", 0.0) < getattr(s, "focus_moved_t", 0.0) + FOCUS_REPORT_LAG_S:
            return None
        f = s.state.get("ax_focus")
        if not isinstance(f, dict):
            return None
        after = _cmd_serial(f.get("after_cmd"))
        if after < getattr(s, "focus_moved_serial", 0) or after > s.serial:
            # Older than the last focus move, or naming a command this
            # session never sent (c_999999999999): not a report to trust.
            return None
        role, title, context = (_clean_text(f.get(k)) for k in ("role", "title", "context"))
        if not role:
            return None
        el = {"role": role[:64]}
        if title:
            el["title"] = title
        if context:
            el["dialog"] = context
        return el

    async def _settle(self) -> bool:
        no_response = await super()._settle()
        # An acknowledged click on an unchanged screen may already have
        # worked. Reuse the navigation guard for a replan near the same
        # point. A changed screen can legitimately have a new Next button.
        if no_response and self._pending_click is not None:
            self._navigation_receipt = self._pending_click
            self._log("action_check", outcome="replan", reason="no_visible_response")
        self._pending_click = None
        return no_response

    def _stop_after_click(self, receipt, bounded=False):
        # A direct click request ends on its receipt at once, with no model
        # call; a click stopped as a likely replay is judged first.
        self._judge_exit = not bounded
        receipt.extra["bounded_click_ack"] = True
        self._unverified_exit = "click sent. Check the result before repeating it."
        self.interrupt("single click acknowledged")

    async def _dispatch(self, cmd, timing, frame, assessment=None, plan=None):
        if cmd.verb in ("point", "wait_text") or self.refuses(cmd):
            # Not sent to the client: the pointer lane returns lines, and each
            # one comes back through this method (cmd id, gate, client ack).
            # Guide mode refuses acting lines before they get a command id.
            return await Brain._dispatch(self, cmd, timing, frame, assessment, plan)
        s = self.executor.s
        if (self.interrupted.is_set() or self.killswitch.stopped) and not self._releasing:
            self._not_run(cmd)
            if assessment:
                assessment.cancel()
            return
        bounded = (self._single_click and cmd.verb in MUTATING) or (
            self._direct_choice and cmd.verb in ("click", "double", "el_press")
        )
        # `press #N` is one press of one element: the same single click, without the guess.
        single = cmd.verb == "el_press" or (
            cmd.verb == "click" and cmd.args.get("button") == "left" and cmd.args.get("count") == 1
        )
        retry = None
        if self._navigation_receipt and cmd.verb in ("click", "double"):
            prior, x, y = self._navigation_receipt
            # A later plan near the same point may repeat a completed step.
            # Proximity can pause a run, never authorize input or prove success.
            if (timing.turn > prior.turn and abs(x - cmd.args["x"] / frame.width) <= 1 / 24
                    and abs(y - cmd.args["y"] / frame.height) <= 1 / 96):
                retry = prior
        if retry or (bounded and not single):
            if assessment:
                assessment.cancel()
            self._not_run(cmd)
            timing.extra["skipped"] = True
            if retry:
                self._stop_after_click(retry)
            else:
                self._judge_exit = False
                self._unverified_exit = "expected a single left click. Check the target before continuing."
                self.interrupt("unexpected action for a single click")
            return
        if self.refuses_draw(cmd, timing, assessment):
            return  # over a limit or not drawable on this client: no command id, the run goes on
        if self.skips_past_stroke_limit(cmd, timing, assessment):
            return  # past this turn's mouse-drawing limit: no command id, the run goes on next turn
        if self.refuses_long_type(cmd, timing, assessment):
            return  # too long for Windows Drive: no command id, the model splits it next turn
        if not s.local:
            self.executor.held.keys = list(s.state.get("held", []))
        s.serial += 1
        s.cmd_id = f"c_{s.serial:012d}"
        # Where the line will act, so the overlay can fly there while the gate
        # decides (feedback only: nothing is posted before the gate allows it,
        # and a denied or stopped line never reaches the client).
        preview = target(cmd, frame) if cmd.verb in MUTATING and cmd.verb != "copy" and s.mode != "guide" else None
        cmd_id = s.cmd_id
        if preview:
            await s.emit("computer.safety.started", cmd_id=cmd_id, target=preview, frame_seq=frame.seq)
        else:
            await s.emit("computer.safety.started", cmd_id=cmd_id)
        try:
            await super()._dispatch(cmd, timing, frame, assessment, plan)
        finally:
            if preview and s.sent_cmd_id != cmd_id:
                # It showed where it would act but never went out (blocked,
                # declined, stale target, repeat guard, stopped): the client
                # takes the overlay back instead of leaving it on that target.
                with suppress(Exception):
                    await s.emit("computer.safety.finished", cmd_id=cmd_id, withdrawn=True)
        timing.extra["cmd_id"] = s.cmd_id
        await self.report(timing)
        if timing.extra.get("repeat_skipped") or timing.extra.get("skipped"):
            # The repeat guard skipped it, or a stop landed while it was gated
            # and it was never sent: the stop or interrupt already in force
            # decides what happens next.
            return
        error = timing.extra.get("error")
        if error and (cmd.verb in draw.ALL_DRAW_VERBS or cmd.verb in READS_ITS_FRAME):
            # A drawing the client could not show (over a password field, too
            # many on screen, drawing paused), or an inspect the client failed:
            # the model gets the feedback line, nothing was acted on, the run
            # goes on. Interrupting here dropped the turn's `done` (public #938).
            return
        if error or timing.extra.get("verdict") == "deny":
            self._done_summary = None
            # A previous click may have succeeded. Its screen cannot verify the refused step.
            self._refused_turn = True
            self.interrupt("command rejected")
            if error in ("stale_target", USER_ACTIVE, USER_ACTIVE_PARTIAL):
                if error == USER_ACTIVE:
                    # Not a refusal: the next turn looks at the screen again.
                    # A turn whose first input line never ran does not count
                    # toward the turn limit (Brain._run bounds those apart).
                    self.feedback.append(USER_ACTIVE_NOTE)
                    self._turn_yielded = self._turn_acks == 0
                elif error == USER_ACTIVE_PARTIAL:
                    self.feedback.append(USER_ACTIVE_PARTIAL_NOTE)
                    if cmd.verb in ("type", "el_type"):
                        self._turn_inserts.add(cmd.as_written)
                elif timing.extra.get("detail") == PARTLY_POSTED:
                    # Never planned again: the same drag or text could land twice.
                    self._unverified_exit = UNCERTAIN_EFFECT
                    self._acted = True
                else:
                    self._stale_turn = True
                if not await s.ring.wait_for(lambda f: f.seq > frame.seq, 5):
                    self.killswitch.trigger("no fresh frame")
            elif (hint := recoverable(error, s.mode)) and self._recoveries < MAX_RECOVERIES:
                # The client refused the line and posted nothing: tell the
                # planner why and let it try another way on the next turn.
                self._recoveries += 1
                self.feedback.append(f"{cmd.raw} did not run ({error.split(':')[0]}): {hint}")
            else:
                self._line_failed = (
                    str(error).split(":")[0] in MISSED
                    and timing.extra.get("verdict") != "deny"
                    and not self.killswitch.stopped
                )
                self.killswitch.trigger("command failed or denied")
        elif cmd.verb == "note":
            await s.publish_tasks()
        elif cmd.verb == "task" and s.sent_cmd_id == cmd_id and s.current in s.user_tasks:
            # Task bookkeeping posts no desktop input. Check ownership after
            # every step so switching away and back cannot conceal a handoff.
            active = s.tasks.active()
            if active is not None and active.id == s.current:
                timing.extra["task_owner"] = active.id
        elif cmd.verb in MUTATING:
            self._turn_acks += 1
            self._navigation_receipt = self._pending_click = None
            if cmd.verb in ("click", "double") and s.sent_cmd_id == cmd_id and not self.cfg.dry_run:
                self._pending_click = (timing, cmd.args["x"] / frame.width, cmd.args["y"] / frame.height)
            if single and s.sent_cmd_id == cmd_id:
                if bounded:
                    self._stop_after_click(timing, bounded=True)
                elif self._named_navigation and timing.extra.get("verdict") == "allow":
                    self._navigation_receipt = self._pending_click
            self._recoveries = 0
            if self.recording is not None and timing.extra.get("verdict") in ("allow", "confirm"):
                hit = None
                if cmd.verb in COORD_VERBS:
                    x, y = ("x1", "y1") if cmd.verb == "drag" else ("x", "y")
                    hit = self._hit(cmd.args[x], cmd.args[y])
                self.recording.acknowledge(cmd, hit)

    def refuses_long_type(self, cmd, timing, assessment) -> bool:
        """A Windows Drive `type` line over WINDOWS_DRIVE_TYPE_CHARS is refused
        before it gets a command id or reaches the gate. The rest of the turn
        is skipped (a Return after it must not submit half a text) and the
        model is told to split the line; refused too often in a row, the task
        stops, as for a client refusal."""
        s = self.executor.s
        why = type_too_long(cmd, s.mode, s.platform)
        if why is None:
            return False
        self._not_run(cmd)
        if assessment is not None:
            assessment.cancel()
        timing.dispatched_t = self.clock.now()
        timing.extra["verdict"] = "deny"
        timing.extra["type_too_long"] = True
        self.confirmed.append(f"type ({len(cmd.args['text'])} characters) (refused: too long for Windows Drive)")
        self.print(f"  REFUSED type of {len(cmd.args['text'])} characters: over {WINDOWS_DRIVE_TYPE_CHARS}")
        self._log("type_too_long", chars=len(cmd.args["text"]))
        self._finish_timing(timing)
        self._done_summary = None
        self._refused_turn = True
        self.interrupt("command rejected")
        if self._recoveries < MAX_RECOVERIES:
            self._recoveries += 1
            self.feedback.append(why)
        else:
            self.killswitch.trigger("command failed or denied")
        return True

    async def report(self, timing):
        cmd_id = timing.extra.get("cmd_id")
        if cmd_id is None:
            # Refused in the brain before it got a command id (a system
            # shortcut in Background mode, guide mode, a drawing past its
            # limit): the client never ran it, so there is nothing to time.
            # Outside dry-run such a line still gets an app-response watcher,
            # and report_updates used to crash the task here (public #1226).
            return
        c = timing.clocks()
        await self.executor.s.emit(
            "clock.report",
            cmd_id=cmd_id,
            obs=c["observation"],
            net=c["transport"],
            inf=c["inference"],
            line=c["line"],
            disp=c["dispatch"],
            app=c["app_response"],
            fb=c["feedback"],
        )

    async def report_updates(self):
        """Re-send clocks that gained app response or feedback since."""
        for t in self.timings:
            if t.app_response_t is not None and t.extra.get("reported") != (
                t.app_response_t,
                t.feedback_t,
            ):
                await self.report(t)
                t.extra["reported"] = (t.app_response_t, t.feedback_t)

    def _task_cmd(self, cmd):
        # Session.plan owns the terminal update for the user's running task.
        # Publishing it early can release queued work before verification.
        if cmd.args["op"] == "done" and isinstance(self.executor, WireSink):
            s = self.executor.s
            if cmd.args["id"] == s.current and s.current in s.user_tasks:
                return
        super()._task_cmd(cmd)

    async def _turn(self, turn):
        result = await super()._turn(turn)
        # Setup alone cannot be a selection receipt, even without a task log.
        # Keep questions and explicit denials on their existing paths.
        if turn == 1 and self._direct_choice and not self._unverified_exit:
            verbs = self._turn_verbs - {"task", "note"}
            announcement = self._done_summary if verbs == {"done"} else None
            if verbs == {"say"} and len(self.said) == 1:
                announcement = self.said[0]
            if announcement and re.fullmatch(r"task\s+started(?:[.!]+|\s*:[^?？]*)?", announcement.strip(), re.I):
                self._unverified_exit = "No selection made. Please repeat the request with the visible label."
        await self.report_updates()
        return result

    async def run(self, task):
        s = self.executor.s if isinstance(self.executor, WireSink) else None
        routed = (
            os.environ.get("SIDEKICK_ROUTED") == "1" and s is not None and not s.local and s.mode == "drive"
            and s.platform == "macos" and not s.target_app and s.current in s.user_tasks
            and self.provider.name.startswith("mlx:")
        )
        # Words added before the run began make it more than one click or choice.
        routed = routed and not self._additions
        self._single_click = routed and single_click_request(task)
        self._direct_choice = routed and direct_choice_request(task)
        self._named_navigation = routed and named_navigation(task)
        self._navigation_receipt = self._pending_click = None
        result = await super().run(task)
        await self.report_updates()
        return result

    def steer(self, text):
        taken = super().steer(text)
        if taken:
            self._single_click = self._direct_choice = self._named_navigation = False
        return taken

    async def raw(self, lines):
        frame = self.ring.newest()
        if not frame or not lines:
            raise ValueError("need a frame and at least one command")
        # The table read for this frame, as a planner turn waits for it
        # (BrainLoop._turn): the client sends it just after the frame.
        table = await self.elements.wait_for(frame.seq, frame.width, frame.height) if self.elements else None
        commands = [parse_line(line, width=frame.width, height=frame.height, elements=table) for line in lines]
        if any(not isinstance(c, Command) or "\n" in line or "\r" in line for c, line in zip(commands, lines)):
            raise ValueError("invalid command batch")
        self.task = "Direct commands"
        # Keys an earlier act holds down turn these lines into chords, as in a turn.
        self._planned_held = set(self.gate.held)
        with self.acting():
            try:
                for i, cmd in enumerate(commands, 1):
                    if self.elements:
                        # The gate names what a pixel click lands on from this
                        # table (`_plan`, then the name and dialog floors). A
                        # direct command has no task words for the offline
                        # decider to score, so without it a click on Send ran
                        # as an ordinary click (public #1573). Each line reads
                        # the table for the newest frame: an earlier line of
                        # the batch may have opened a dialog.
                        newest = self.ring.newest() or frame
                        self.table = await self.elements.wait_for(newest.seq, frame.width, frame.height)
                    t = self.clock.now()
                    await self._dispatch(cmd, ActionTiming(1, i, cmd.raw, frame.t, t, t, t, t), frame)
                    last = self.timings[-1].extra
                    if self.interrupted.is_set() or last["verdict"] == "deny" and not last.get("soft"):
                        break
            finally:
                # MCP act, Live act and Insert end here, and the caller then goes
                # back to Listening: never leave the mouse button down.
                await self._let_go_bounded("direct commands ended")
        return self.confirmed

    async def _release_after_stalled_move(self):
        """The move back stalled: send `release mouse` without waiting for
        its acknowledgement. The client runs lines in order, so the button
        goes up after the move, where it went down."""
        s = self.executor.s
        frame = self.ring.newest()
        if s.local or frame is None:
            return
        s.serial += 1
        s.cmd_id = f"c_{s.serial:012d}"
        item = dict(cmd_id=s.cmd_id, line="release mouse", seq=frame.seq, frame_seq=frame.seq, mode=s.mode)
        await s.emit("computer.commands", cmds=[item])
