"""Inert resolver properties. Synthetic frames, no display, mic or executor."""
from types import SimpleNamespace
import unittest

from freefall.capture.ring import FrameRing
from freefall.live.agent import LiveAgent
from freefall.live.resolve import Found, Resolver, match_ax
from freefall.types import DisplayGeometry, Frame


def button(title, y=10, **props):
    return dict(x=10, y=y, w=90, h=30, title=title, role="AXButton", **props)


class TargetTests(unittest.IsolatedAsyncioTestCase):
    def test_unicode_and_plural_shortcuts_preserve_exact_name_priority(self):
        for query, label in [("Straße", "STRASSE"), ("Café", "Cafe\u0301"), ("Å", "\u212b"),
                             ("ΟΣ", "ος"), ("検索", "検索"), ("👩‍💻", "👩‍💻"), ("C++", "C++")]:
            for key in ("title", "label", "placeholder"):
                target = button("")
                target[key] = label
                near = button("Archive " + label)
                for rows in ([near, target], [target, near]):
                    with self.subTest(query=query, field=key):
                        self.assertIs(match_ax(query, rows)[0], target)
        for query, label in [("Documents", "Document"), ("Document", "Documents"), ("RésuméS", "Résumé")]:
            row = button("Open", value=label)
            self.assertIs(match_ax(f"Open {query}", [row])[0], row)
            self.assertIsNone(match_ax(f"Open {query}", [button("Open", value=label + "x")]))

    def test_ordinal_fallback_only_counts_the_highest_scoring_role(self):
        heading = dict(button("File details"), role="AXStaticText")
        one, two = button("File A", y=50), button("File B", y=90)
        for rows in ([heading, one, two], [two, heading, one]):
            self.assertIs(match_ax("second file", rows)[0], two)
            self.assertIsNone(match_ax("third file", rows))
            self.assertIsNone(match_ax("file", rows))
        self.assertIsNone(match_ax("file", [heading], threshold=0.81))
        self.assertIs(match_ax("file", [heading], threshold=0.8)[0], heading)

    def setUp(self):
        self.ring = FrameRing()
        self.ring.push(Frame(b"a", 800, 600, 0))
        self.session = SimpleNamespace(ring=self.ring)
        self.agent = LiveAgent(self.session, None, None, None)

    async def test_changed_targets_expire_and_ids_never_alias(self):
        for change in ["same", "pixel", "resize", "display"]:
            self.setUp()
            ref = self.agent._ref(Found(50, 50, "A", "ax", 0))
            self.ring.push(Frame(b"b", 700 if change == "resize" else 800, 600, 0,
                                 changed=change == "pixel",
                                 display=DisplayGeometry(5, 0, 0, 800, 600) if change == "display" else None))
            with self.subTest(change=change):
                for line in (f"click @{ref}", "click 50 50", f"drag @{ref} @{ref}"):
                    result, _ = await self.agent._resolve_line(line)
                    self.assertEqual(result is not None, change == "same")
                self.assertNotEqual(ref, self.agent._ref(Found(60, 50, "B", "ax", 0)))

    async def test_target_cache_has_a_finite_horizon(self):
        ids = [self.agent._ref(Found(50, 50, "A", "ax", 0)) for _ in range(1024)]
        self.assertEqual(len(set(ids)), len(ids))
        self.assertIsNone((await self.agent._resolve_line(f"click @{ids[0]}"))[0])
        self.assertEqual((await self.agent._resolve_line(f"click @{ids[-1]}"))[0], "click 50 50")

    async def test_frame_changed_during_grounding(self):
        async def locate(name, frame):
            if change:
                self.ring.push(Frame(b"new", 800, 600, frame.t))
            return (10, 20)
        for change in (False, True):
            resolver = Resolver(None, SimpleNamespace(locate=locate, name="fixture"), self.ring.newest, ring=self.ring)
            self.assertEqual(await resolver.find("Topics") is None, change)

    def test_exact_labels_outrank_decoys_regardless_of_position(self):
        for name, similar in [("Export", "Exporter"), ("List", "Listing"), ("Résumé", "Resume"),
                              ("検索", "取り消す"), ("Café", "Cafe"), ("Ideas", "Ideas Archive")]:
            for y in (1, 99):
                true = button(name, y)
                for decoy in [button(similar), button(name, enabled=False)]:
                    for candidates in ([true, decoy], [decoy, true]):
                        with self.subTest(name=name, y=y):
                            match = match_ax(f"{name} button", candidates)
                            self.assertIsNotNone(match)
                            self.assertIs(match[0], true)

    def test_disabled_or_indistinguishable_buttons_do_not_authorize_a_guess(self):
        for candidates in [[button("Preview", enabled=False)], [button("Preview"), button("Preview", 50)]]:
            self.assertIsNone(match_ax("Preview button", candidates))
        one, two = button("Preview"), button("Preview", 50)
        self.assertIs(match_ax("second Preview button", [two, one])[0], two)
        top = button("Preview", 50, layer="sheet")
        self.assertIs(match_ax("Preview button", [one, top])[0], top)

    async def test_tied_disabled_or_missing_targets_never_leak_to_a_guess(self):
        async def guess(*args):
            self.fail("unexpected model fallback")

        for cands in [[button("Preview", enabled=False)], [button("Preview"), button("Preview", 90)],
                      [button("Preview"), button("Preview", layer="sheet", enabled=False)]]:
            async def query():
                return cands
            resolver = Resolver(query, SimpleNamespace(locate=guess), self.ring.newest,
                                chooser=SimpleNamespace(decide=guess), ring=self.ring)
            self.assertIsNone(await resolver.find("Preview button", wait_s=0))
        for name, other in [("List", "Delete"), ("Open", "Delete"), ("Export", "Exporter")]:
            self.assertIsNone(match_ax(f"the {name} button", [button(other)]))
        self.assertIsNotNone(match_ax("the Cafe\u0301 button", [button("Café")]))

    async def test_no_ref_survives_a_switch_during_notification(self):
        async def find(*args, **kwargs):
            return Found(50, 50, "A", "ax", 0)
        async def emit(*args, **kwargs):
            self.ring.push(Frame(b"other", 800, 600, 0))
        self.agent.resolver = SimpleNamespace(find=find)
        self.session.emit = emit
        reply = await self.agent.tool_find("Topics")
        self.assertIsNone((await self.agent._resolve_line(f"click @{reply['ref']}"))[0])

    def test_role_alone_cannot_supply_part_of_a_label(self):
        for requested, unrelated in [("Log out", "Log in"), ("Show all", "Show none"),
                                      ("Save As", "Save"), ("🔎", "Delete"), ("Next 2", "Next 1"),
                                      ("Log in", "Log out"), ("Turn on", "Turn off"), ("Zoom in", "Zoom out"),
                                      ("C++", "C"), ("Check in", "Check out")]:
            for role in ("button", "link", "tab"):
                decoy = button(unrelated)
                decoy["role"] = {"button": "AXButton", "link": "AXLink", "tab": "AXTab"}[role]
                with self.subTest(requested=requested, role=role):
                    self.assertIsNone(match_ax(f"{requested} {role}", [decoy]))

    async def test_query_does_not_return_a_target_from_a_moved_window(self):
        async def query():
            self.ring.push(Frame(b"new", 700, 700, 0))
            return [button("Details")]
        resolver = Resolver(query, None, self.ring.newest, ring=self.ring)
        self.assertIsNone(await resolver.find("Details button", wait_s=0))

    async def test_mixed_frame_drag_is_refused_even_within_pointer_tolerance(self):
        first = self.agent._ref(Found(40, 40, "First", "ax", 0))
        async def find(*args, **kwargs):
            self.ring.push(Frame(b"other", 800, 600, 0))
            return Found(41, 41, "Second", "ax", 0)
        self.agent.resolver = SimpleNamespace(find=find)
        line, _ = await self.agent._resolve_line(f'drag @{first} @"Second"')
        self.assertIsNone(line)
