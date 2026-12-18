#!/usr/bin/env python3
"""
MODEL-LEVEL explicit-state check of the Sidekick Live session lifecycle and
follow-up queue (audit 2026-12-18, commit b27f9c4).

This is NOT a test of the Swift code. It is a hand-written abstraction whose
transitions were derived from the production lines cited next to each one.
All state is finite (tokens are abstracted to "current"/"stale" because the
production code only ever compares them for equality), so BFS reaches a
fixpoint: within the abstraction, "holds" means holds for EVERY interleaving
of the modeled events (a model-level proof), and a violation comes with a
shortest counterexample trace.

Main-actor code (LiveController, LiveDrive, LiveNative's main-actor parts) is
modeled as atomic transitions because LiveController is @MainActor
(Sources/LiveController.swift:9) and LiveNative is @MainActor
(Sources/LiveNative.swift:22). Only code that leaves the main actor
(LiveNative.background, Sources/LiveNative.swift:196-205; FreefallClient's
serial executor queue) is split into separate steps.

Run: python3 Tests/audit/live_lifecycle_model.py      (exit 0 = report printed)
"""
from collections import deque
from dataclasses import dataclass, replace
import sys, time
from typing import Optional

CAP = 8          # LiveController.swift:612  guard queue.count < 8
MAX_ORPHANS = 2  # model bound on simultaneously outstanding detached workers
MAX_DECODES = 2  # model bound on speech decodes in flight (production: <6, Session.swift:817)
MAX_STEPS = 2    # native action chain length modeled (LiveDrive.swift:410 loop)


@dataclass(frozen=True)
class Turn:
    kind: str          # 'N' native drive chain, 'P' planner turn, 'W' timed wait
    steps: int         # remaining native actions / planner commands
    phase: str         # 'ready' | 'bg' (detached worker before checkCancellation) | 'press' (past it)
    cancelled: bool    # execution Task cancelled (LiveDrive.swift:124 execution?.cancel())
    stale: bool        # GHOST: request originated in an earlier listening session
    allverified: bool  # GHOST: every receipt so far was .verified


@dataclass(frozen=True)
class S:
    live_mode: bool = True     # session.liveMode
    listening: bool = False    # Sidekick.continuous
    perm: bool = True          # Screen Recording + AX + Input Monitoring together
    working: bool = False      # LiveController.working
    queue: tuple = ()          # tuple of GHOST stale flags, FIFO
    turn: Optional[Turn] = None
    orphans: tuple = ()        # detached native workers whose operation was ended: (phase, cancelled)
    decodes: int = 0           # speech decodes in flight for the CURRENT Session.generation
    stale_decodes: int = 0     # decodes that survived a stop (only reachable in mutants)


class Cfg:
    def __init__(self, name, atomic_native=False, end_discards=True, complete_guard=True,
                 stop_cancels_decodes=True, perm_poll=True, planner_waits=True):
        self.name = name
        self.atomic_native = atomic_native              # assume check+press is atomic (NOT production)
        self.end_discards = end_discards                # LiveController.swift:1248
        self.complete_guard = complete_guard            # LiveDrive.swift:482 / 546 operationID guard
        self.stop_cancels_decodes = stop_cancels_decodes  # Sidekick.swift:44-46 + Session.swift:427-433
        self.perm_poll = perm_poll                      # Sidekick.swift:26-36 1 s poll -> stopActivity
        self.planner_waits = planner_waits              # ClientSession.swift:1680 work.sync in halt


def end(s, cfg, explicit, trace):
    """LiveController.end (LiveController.swift:1244-1272) + cancelExecution
    (LiveDrive.swift:117-136) + closePlanner (LiveController.swift:1274-1302).
    explicit=True for "Stopped"/"Paused" which call onEndSession -> stopListening
    (LiveController.swift:1271, Sidekick.swift:80, 40-46)."""
    viol = []
    # GHOST: anything that survives end() belongs to a finished session/turn
    q = () if cfg.end_discards else tuple(True for _ in s.queue)
    orphans = list(s.orphans)
    t = s.turn
    if t is not None and t.kind == 'N' and t.phase in ('bg', 'press'):
        # operationID = UUID() (LiveDrive.swift:119) makes the main-actor
        # continuation a no-op (LiveDrive.swift:482); execution?.cancel()
        # (LiveDrive.swift:124) reaches the detached worker via
        # withTaskCancellationHandler (LiveNative.swift:202-204) but cannot
        # stop a worker already past Task.checkCancellation
        # (LiveNativeWindows.swift:414 -> 417).
        orphans.append((t.phase, True))
    if t is not None and t.kind == 'P' and t.phase == 'press':
        # halt() sets generation then work.sync waits for the in-flight
        # executor command (ClientSession.swift:1680-1684): the post happens
        # before stop returns -> recorded as "during stop", not after.
        if not cfg.planner_waits:
            orphans.append(('press', True))
    if len(orphans) > MAX_ORPHANS:
        return None
    listening = s.listening and not explicit
    decodes, stale = s.decodes, s.stale_decodes
    if explicit and s.listening:
        if cfg.stop_cancels_decodes:
            decodes = 0
        else:
            stale, decodes = min(MAX_DECODES, stale + decodes), 0
    return replace(s, queue=q, turn=None, working=False, listening=listening,
                   orphans=tuple(sorted(orphans)), decodes=decodes, stale_decodes=stale), viol


def complete(s, cfg, success):
    """LiveDrive.completeTurn (LiveDrive.swift:545-581): success -> nextRequest,
    failure -> discardQueue."""
    s = replace(s, turn=None, working=False)
    if success:
        return next_request(s, cfg)
    return replace(s, queue=()), []


def next_request(s, cfg):
    """LiveController.nextRequest (LiveController.swift:379-385)."""
    if not s.queue or s.working:
        return s, []
    stale = s.queue[0]
    s = replace(s, queue=s.queue[1:])
    viol = []
    if stale:
        viol.append('P2_stale_item_dispatched_in_new_session')
    return start_turns(s, cfg, stale, viol)


def start_turns(s, cfg, stale, viol):
    """submit() when !working (LiveController.swift:626-718). Returns a list of
    alternative successor states (the route is chosen by the grammar)."""
    if not s.perm:
        # blocked(): LiveController.swift:651-658, 684-689 -> discardQueue
        return [(replace(s, queue=()), viol)]
    outs = []
    base = replace(s, working=True)
    for n in range(1, MAX_STEPS + 1):   # routeLive .actions -> drive() (LiveDrive.swift:266-285)
        outs.append((replace(base, turn=Turn('N', n, 'ready', False, stale, True)), viol))
    outs.append((replace(base, turn=Turn('P', 1, 'ready', False, stale, True)), viol))  # beginPlanner
    return outs


def flatten(res):
    if res is None:
        return []
    if isinstance(res, list):
        return res
    return [res]


def successors(s, cfg):
    out = []
    def add(label, res):
        for st, v in flatten(res):
            out.append((label, st, list(v)))

    # E1 start listening: Sidekick.startListening (Sidekick.swift:6-24), requires liveMode, !continuous, canListen
    if s.live_mode and not s.listening and s.perm:
        v = ['P2_queue_nonempty_at_new_session'] if any(s.queue) else []
        add('start_listening', (replace(s, listening=True), v))
    # E2 speech captured -> decode in flight (Session.swift:817-960)
    if s.live_mode and s.listening and s.decodes < MAX_DECODES:
        add('speech_captured', (replace(s, decodes=s.decodes + 1), []))
    # E3 decode delivers: token==generation (Session.swift:900) and onLiveTurn guard
    #    liveMode && continuous (Sidekick.swift:67-70) then LiveController.submit
    def deliver(s2, stale):
        if not (s2.live_mode and s2.listening):
            return [(s2, [])]
        if s2.working:
            if len(s2.queue) < CAP:      # LiveController.swift:611-621
                return [(replace(s2, queue=s2.queue + (stale,)), [])]
            return [(s2, [])]            # Queue full: left in draft, LiveController.swift:612-617
        return start_turns(s2, cfg, stale, ['P2_stale_utterance_started_turn'] if stale else [])
    if s.decodes:
        add('decode_done', deliver(replace(s, decodes=s.decodes - 1), False))
    if s.stale_decodes:
        add('stale_decode_done', deliver(replace(s, stale_decodes=s.stale_decodes - 1), True))
    # E4 typed request (LiveController.send, not gated by listening). When idle,
    #    submit calls onRequestLive (LiveController.swift:681) -> selectMode(true)
    #    and startListening if canListen (Sidekick.swift:85-92, 6-24).
    if s.working:
        if len(s.queue) < CAP and s.live_mode:
            add('typed_request', (replace(s, queue=s.queue + (False,)), []))
    else:
        s2 = replace(s, live_mode=True, listening=s.listening or s.perm)
        add('typed_request', start_turns(s2, cfg, False, []))
    # E5 explicit Stop / Pause (LiveController.swift:1241-1242, LiveDrive.swift:59-62)
    add('stop', end(s, cfg, True, None))
    # E6 non-explicit end: Cancelled / planner error / timeout (LiveController.swift:1244, 773-778, 972-983)
    if s.working:
        add('cancel_or_error', end(s, cfg, False, None))
    # E7 Dictation switch: selectMode(false) -> stopListening; live.stop() (Sidekick.swift:159-163)
    if s.live_mode:
        r = end(s, cfg, True, None)
        if r is not None:
            st, v = r
            add('switch_to_dictation', (replace(st, live_mode=False, listening=False,
                                               decodes=0 if cfg.stop_cancels_decodes else st.decodes), v))
    else:
        add('switch_to_live', (replace(s, live_mode=True), []))
    # E8 permission revoked / restored (no observer in LiveController; OS-level event)
    if s.perm:
        add('permission_revoked', (replace(s, perm=False), []))
    else:
        add('permission_restored', (replace(s, perm=True), []))
    # E9 1 s poll while continuous: !canListen -> stopActivity -> live.stop() (Sidekick.swift:26-36, 172-180)
    if cfg.perm_poll and s.listening and not s.perm and s.live_mode:
        add('perm_poll_stops', end(s, cfg, True, None))

    t = s.turn
    if t is not None:
        if t.kind == 'N':
            if t.phase == 'ready':
                # validDrive (LiveDrive.swift:139-147) at LiveDrive.swift:411/471 and
                # run.require at LiveNativeWindows.swift:410: perm && current operationID
                if s.perm and not t.cancelled:
                    if cfg.atomic_native:
                        v = [] if s.perm else ['P6_dispatch_without_permission']
                        if t.stale:
                            v.append('P1_dispatch_for_stale_session_turn')
                        add('native_check_and_press', native_result(replace(s, turn=replace(t, phase='press')), cfg, v))
                    else:
                        add('native_check_ok_hop_to_background', (replace(s, turn=replace(t, phase='bg')), []))
                else:
                    add('native_check_fails', complete(s, cfg, False))   # "Suspended" completeTurn
            elif t.phase == 'bg':
                # Task.checkCancellation() in the detached worker (LiveNativeWindows.swift:414)
                if t.cancelled:
                    add('native_bg_cancelled', complete(s, cfg, False))
                else:
                    add('native_bg_passes_cancellation_check', (replace(s, turn=replace(t, phase='press')), []))
            elif t.phase == 'press':
                v = [] if s.perm else ['P6_dispatch_without_permission']
                add('native_press', native_result(s, cfg, v))
        elif t.kind == 'P':
            # Planner/Freefall executor: command dispatched on serial queue, guarded by
            # generation == ticket (ClientSession.swift:1527); approach/screen guards
            # recheck generation per key, but NOT permissions.
            if t.phase == 'ready' and t.steps > 0:
                add('planner_cmd_check_ok', (replace(s, turn=replace(t, phase='press')), []))
            elif t.phase == 'press':
                v = [] if s.perm else ['P6_dispatch_without_permission']
                if t.stale:
                    v.append('P1_dispatch_for_stale_session_turn')
                for ok in (True, False):
                    add('planner_cmd_posted', (replace(s, turn=replace(t, phase='ready', steps=t.steps - 1,
                                                       allverified=t.allverified and ok)), v))
            elif t.phase == 'ready' and t.steps == 0:
                # events.task done (LiveController.swift:866-928): failure -> discardQueue, success -> nextRequest.
                # Planner "done" is the planner's claim; Sidekick cannot see per-command verification.
                for claimed_ok in (True, False):
                    r = complete(s, cfg, claimed_ok)
                    for st, v in flatten(r):
                        v = list(v)
                        if claimed_ok and not t.allverified:
                            v.append('P5_planner_reports_done_after_unverified_command')
                        out.append(('planner_task_done' + ('_ok' if claimed_ok else '_failed'), st, v))

    # Orphaned detached workers (operation already ended)
    for i, (ph, canc) in enumerate(s.orphans):
        rest = s.orphans[:i] + s.orphans[i + 1:]
        if ph == 'bg':
            add('orphan_bg_cancelled', (replace(s, orphans=rest), []))  # checkCancellation throws
        else:
            v = ['P1_dispatch_after_stop']
            if not s.perm:
                v.append('P6_dispatch_without_permission')
            # main-actor continuation: guard operationID == id else return (LiveDrive.swift:482)
            if cfg.complete_guard:
                add('orphan_press_lands', (replace(s, orphans=rest), v))
            else:
                # mutant: stale completion runs completeTurn -> may call nextRequest
                r = complete(replace(s, orphans=rest, turn=s.turn, working=s.working), cfg, True)
                for st, vv in flatten(r):
                    out.append(('orphan_press_lands_unguarded', st, v + list(vv) + ['MUTANT_stale_completion_ran']))
    return out


def native_result(s, cfg, v):
    """After the press: LiveDrive.swift:482-514. Status nondeterministic."""
    t = s.turn
    outs = []
    for status in ('verified', 'dispatched', 'failed'):
        if status == 'failed':                                   # LiveDrive.swift:499-503
            outs += [(st, v + vv) for st, vv in flatten(complete(s, cfg, False))]
            continue
        allv = t.allverified and status == 'verified'            # LiveDrive.swift:497-498
        if t.steps > 1:
            outs.append((replace(s, turn=replace(t, steps=t.steps - 1, phase='ready', allverified=allv)), v))
        else:
            success = allv                                        # LiveDrive.swift:512-514 success: verified
            extra = ['P5_success_without_verification'] if success and not allv else []
            outs += [(st, v + vv + extra) for st, vv in flatten(complete(s, cfg, success))]
    return outs


def invariants(s):
    v = []
    if s.queue and not s.working:
        v.append('P3_queue_stranded_while_idle')
    if len(s.queue) > CAP:
        v.append('P4_queue_unbounded')
    if not s.live_mode and (s.listening or s.decodes):
        v.append('P7_capturing_in_dictation_mode')
    return v


def explore(cfg):
    init = S()
    parent = {init: None}
    frontier = deque([init])
    found = {}
    edges = 0
    for v in invariants(init):
        found.setdefault(v, [init])
    while frontier:
        s = frontier.popleft()
        for label, st, viols in successors(s, cfg):
            edges += 1
            new = st not in parent
            if new:
                parent[st] = (s, label)
                frontier.append(st)
            for v in viols + invariants(st):
                if v not in found:
                    path = [label]
                    cur = s
                    while parent[cur] is not None:
                        cur, lab = parent[cur]
                        path.append(lab)
                    found[v] = list(reversed(path))
    return len(parent), edges, found


PROPS = [
    ('P1_dispatch_after_stop', 'an input post lands after Stop/Pause/Cancel/Dictation-switch was processed'),
    ('P1_dispatch_for_stale_session_turn', 'a turn begun in an earlier listening session posts input'),
    ('P2_queue_nonempty_at_new_session', 'queued follow-ups exist when a new listening session starts'),
    ('P2_stale_item_dispatched_in_new_session', 'a queued item from an earlier session is dequeued'),
    ('P2_stale_utterance_started_turn', 'speech captured before Stop starts a turn after restart'),
    ('P3_queue_stranded_while_idle', 'queue non-empty while not working (nothing will drain it in order)'),
    ('P4_queue_unbounded', 'queue exceeds 8'),
    ('P5_success_without_verification', 'native chain reported success without all receipts verified'),
    ('P5_planner_reports_done_after_unverified_command', 'planner path: Sidekick accepts "done" (and drains the queue) after an unverified command'),
    ('P6_dispatch_without_permission', 'an input post happens while a permission is revoked'),
    ('P7_capturing_in_dictation_mode', 'listening/decoding continues after switching to Dictation'),
]

CONFIGS = [
    Cfg('FAITHFUL (production structure)'),
    Cfg('ASSUME-ATOMIC native check+press', atomic_native=True),
    Cfg('MUTANT end() keeps queue', end_discards=False),
    Cfg('MUTANT no operationID guard on completion', complete_guard=False),
    Cfg('MUTANT stop does not cancel decodes', stop_cancels_decodes=False),
    Cfg('MUTANT no permission poll', perm_poll=False),
    Cfg('MUTANT planner halt does not wait', planner_waits=False),
]


def main():
    print(__doc__.strip().splitlines()[0])
    print(f'bounds: queue cap {CAP} (production), chain<= {MAX_STEPS}, orphans<= {MAX_ORPHANS}, decodes<= {MAX_DECODES}\n')
    summary = {}
    for cfg in CONFIGS:
        t0 = time.time()
        n, e, found = explore(cfg)
        dt = time.time() - t0
        print(f'=== {cfg.name}: {n} reachable states, {e} transitions, {dt:.2f}s (fixpoint reached)')
        for key, desc in PROPS:
            if key in found:
                print(f'  VIOLATED {key}: {desc}\n     shortest trace: ' + ' -> '.join(found[key]))
            else:
                print(f'  holds    {key}')
        extra = [k for k in found if k not in dict(PROPS)]
        for k in extra:
            print(f'  note     {k}: ' + ' -> '.join(found[k]))
        summary[cfg.name] = set(found)
        print()
    # Self-check: expected outcomes (so this file is also a regression test of the model)
    f = summary['FAITHFUL (production structure)']
    a = summary['ASSUME-ATOMIC native check+press']
    expect = [
        ('P1_dispatch_after_stop' in f, 'faithful model exposes post-after-stop via detached worker'),
        ('P1_dispatch_after_stop' not in a, 'atomic assumption removes it'),
        ('P2_queue_nonempty_at_new_session' not in f, 'no queued item survives into a new session'),
        ('P2_stale_item_dispatched_in_new_session' not in f, 'no stale item dequeued'),
        ('P3_queue_stranded_while_idle' not in f, 'queue never stranded'),
        ('P4_queue_unbounded' not in f, 'queue bounded'),
        ('P5_success_without_verification' not in f, 'native success implies verified'),
        ('P2_stale_item_dispatched_in_new_session' in summary['MUTANT end() keeps queue'], 'mutant 1 detected'),
        ('MUTANT_stale_completion_ran' in summary['MUTANT no operationID guard on completion'], 'mutant 2 detected'),
        ('P2_stale_utterance_started_turn' in summary['MUTANT stop does not cancel decodes'], 'mutant 3 detected'),
        ('P1_dispatch_after_stop' in summary['MUTANT planner halt does not wait'], 'mutant 5 detected'),
    ]
    bad = [m for ok, m in expect if not ok]
    print('model self-check:', 'OK' if not bad else 'UNEXPECTED: ' + '; '.join(bad))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
