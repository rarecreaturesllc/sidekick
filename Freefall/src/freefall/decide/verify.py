"""Offline heuristics plus a visual completion check.

Spec: ``local+verify:<provider spec>``, e.g. ``local+verify:mlx:/path/to/gemma``.

The ``local`` decider abstains on ``step_done``, so a Drive task that the model
finishes can only end as "unverified". This decider keeps the local heuristics
for every other question and asks the given vision provider, with the newest
frame, whether the requested effect is visible. A reply that cannot be parsed
abstains exactly like ``local`` does, so it never turns into a retry or a
false success.
"""

from __future__ import annotations

from .base import Answer, Question
from .local import LocalDecider
from .structured import StructuredDecider

VERIFIED = frozenset({"step_done"})


class VerifyingDecider:
    local_risk = True  # the risk question goes to `local`

    def __init__(self, local, verifier):
        self.local, self.verifier = local, verifier
        self.name = f"local+verify:{getattr(verifier, 'name', 'verifier')}"

    async def decide(self, questions: list[Question], *, text="", images=(), state=None) -> list[Answer]:
        answers = await self.local.decide(questions, text=text, images=images, state=state)
        checks = [q for q in questions if q.name in VERIFIED and q.kind == "predicate"]
        if not checks or not images:
            return answers
        try:
            judged = await self.verifier.decide(checks, text=text, images=images, state=state)
        except (ValueError, TypeError, KeyError):
            return answers  # Malformed verdict: abstain, as the local decider does.
        by_name = {a.name: a for a in judged}
        return [by_name.get(a.name, a) if a.name in VERIFIED else a for a in answers]


def create(spec_rest, config):
    from ..providers import get_provider

    if not spec_rest:
        raise ValueError("local+verify needs a provider spec, e.g. local+verify:mlx:<model>")
    return VerifyingDecider(LocalDecider(), StructuredDecider(get_provider(spec_rest, config)))
