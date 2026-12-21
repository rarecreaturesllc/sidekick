"""What the owner's request commands, apart from the content it carries.

"search for how to buy a house" searches; "search for shoes and buy them"
buys. `clauses` keeps each command's words and drops what it only looks for,
opens, types, says or plays, so a payment or a sign-in is judged on his
command alone. Sidekick reads a request the same way (LiveIntent.clauses in
Sources/LiveIntent.swift, with the same lists): change both, and the shared
fixture checks that they agree. Unsure counts as a command: refused.
"""

from __future__ import annotations

import re
import unicodedata
from functools import lru_cache

BREAKS = frozenset({",", "and", "then", "but", "so", "or", "plus", "while"})
# Words before a command that are not it: "can you please", "I want to".
LEADS = frozenset(
    "please can could would will you go ahead and then now just also ok okay yes yeah sure alright sidekick hey right "
    "so i i'd i'll we we'd we'll want wanna need like to help me us let let's try maybe should gonna going".split())
# Only look at or open what follows: "go to my orders", "what did I pay".
LOOKS = frozenset(
    "open launch go take bring pull show see view check read summarize scroll switch navigate visit display track "
    "close quit hide minimize copy screenshot print count compare move resize zoom select highlight translate what "
    "what's whats where where's who who's why how how's which is are does did status".split())
# Content from here on, wherever it stands: "a note saying", "named".
MARKERS = frozenset(
    "search google find saying says called named titled subject about regarding remind reminder reminders word words "
    "phrase".split())
# Content from here on when it is the command itself: "text Mom", "play".
CARRIES = frozenset(
    "text message email texting messaging play watch listen look say tell ask dictate spell comment".split())
# As CARRIES, but the thing written ("a reply to Anna") is still his command.
WRITES = frozenset("type write draft compose".split())
DETERMINERS = frozenset("a an the my our his her their your this that".split())
LISTS = frozenset("list lists note notes todo todos calendar agenda reminders".split())
# A colon after one of these starts content: "reply to Anna: on my way".
COLON = frozenset("reply respond answer note post tweet send forward".split())
# Paying as his command, at any place in a clause.
PAYS = frozenset(
    "buy buying purchase purchasing purchases pay paying payment payments checkout subscribe subscribing donate "
    "donating donation donations withdraw withdrawing withdrawal venmo zelle paypal dollar dollars euro euros buck "
    "bucks cents money funds cash bitcoin btc crypto wire remit zahlen pagar payer rupee rupees yen peso pesos yuan "
    "rmb ruble rubles quid usdt usdc dogecoin ether dinero argent geld dinheiro rent bid bidding sell selling invest "
    "investing pledge pledging redeem redeeming topup".split())
PAY_STEMS = ("überweis", "bezahl", "оплат")
PAY_PLAIN = ("支付", "付款", "转账")
# Paying only as the verb: "order a pizza", never "the order I made".
PAY_VERBS = frozenset("order ordering reorder preorder tip transfer deposit upgrade renew book reserve charge trade trading bet "
                      "gamble wager stake".split())
# One of those is a thing, not his command, after these words or before those:
# "about the order", "in alphabetical order", "order history".
THING_AFTER = DETERMINERS | frozenset(
    "with of by in about for on from at alphabetical chronological numerical reverse random sort new old last "
    "recent".split())
THING_BEFORE = frozenset(
    "history status number numbers confirmation confirmations form forms details page pages list lists tracking limit "
    "level club report reports receipt receipts settings".split())
# A paying verb among what he opens: "open Amazon buy socks". Names keep it.
STRONG = frozenset("buy buying purchase purchasing pay paying subscribe subscribing donate donating withdraw sell "
                   "selling invest redeem".split())
NAMES = frozenset({("best", "buy"), ("apple", "pay"), ("google", "pay"), ("samsung", "pay")})
ASKS = frozenset("what what's whats where where's who who's why how how's which is are does did when".split())
# "buy it" is never a title or a thing to look for.
PRONOUNS = frozenset("it them these those this that".split())
# Where he types: "into the password field".
PLACES = frozenset("into in as at on where when for beside".split())
# "place an order", "leave a tip", "cancel my subscription".
SETTLES = frozenset(
    "place submit complete finish confirm finalize make put leave add cancel start begin activate try".split())
SETTLED = frozenset(
    "order orders tip transfer deposit booking reservation subscription subscriptions membership trial bet "
    "offer".split())
# "add the order date": about an order, not one.
LABELS = frozenset("date dates amount amounts letter letters column columns row rows field fields sheet spreadsheet total "
                   "totals template label header title name names tab file".split())
FILES = frozenset(
    "photo photos picture pictures file files folder folders document documents note notes music song songs video "
    "videos contact contacts data".split())
SORTS = frozenset("by alphabetically chronologically".split())
MOVERS = frozenset(
    "send transfer give wire lend reimburse pay venmo zelle envía envia enviar manda envoie envoyer schick senden "
    "request".split())
AFTER_NUMBER = frozenset("to from for a an and now please right away back each à ,".split())
MONEY_NEXT = frozenset("pound pounds euro euros cent grand k coin coins token tokens credit credits".split())
ISO = frozenset(
    "usd eur gbp cad aud inr jpy chf cny mxn brl rs kr sek nok dkk pln try tl sol krw rub".split())
NUMBERS = frozenset(
    "one two three four five six seven eight nine ten eleven twelve twenty thirty forty fifty sixty seventy eighty "
    "ninety hundred thousand million billion grand k fiver tenner".split())
SECRETS = frozenset(
    "password passwords passcode passcodes passphrase credential credentials ssn login logins otp 2fa pin cvv cvc "
    "authenticate signin".split())
SECRET_PAIRS = frozenset({
    ("card", "number"), ("social", "security"), ("credit", "card"), ("debit", "card"), ("security", "code"), ("verification", "code"),
    ("api", "key"), ("api", "keys"), ("secret", "key"), ("private", "key"), ("touch", "id"), ("face", "id"),
    ("apple", "id"), ("apple", "account")})
# Getting something: "get me a pizza", "request a ride". A thing with "a" or a
# number, or got for him, is bought unless it is one of NOT_SOLD; "the" and "my"
# name something there is ("get the file"), but for what is only ever BOUGHT.
GETS = frozenset(
    "get grab snag score pick fetch request call hail summon".split())
BOUGHT = frozenset(
    "pizza pizzas burger burgers sandwich sandwiches sushi taco tacos fries salad food meal dinner lunch breakfast "
    "takeout coffee latte beer wine drinks groceries flowers ticket tickets seat seats flight flights hotel room "
    "rooms table uber lyft taxi cab ride shoes shoe sneakers socks shirt shirts jacket dress jeans laptop iphone "
    "ipad macbook headphones airpods charger subscription membership reservation gift gifts toy toys xbox "
    "playstation console game games".split())
NOT_SOLD = frozenset(
    "recipe recipes price prices menu menus status info information details time times schedule number address "
    "directions hours reviews review temperature size email emails message messages receipt receipts confirmation "
    "confirmations link links page website article news weather definition idea ideas screenshot screenshots copy "
    "copies look list lists color colors option options window windows tab tabs app apps website site version "
    "update updates summary translation answer answers word words total result results data help hint access "
    "permission call meeting callback idea better bigger smaller closer started back out up down ready logged going "
    "rid of done organized unstuck rest reminder break timer second minute moment sense feel hold connection signal "
    "overview one last next first quote joke poem story screen open running working playing".split())
NOT_SOLD |= FILES | frozenset("downloads desktop documents inbox mail folder notes wallet clipboard".split())
STOPS = frozenset(
    "to from in on about near at for by with into under".split())
COUNTS = frozenset("a an some another more".split())
# He has it already: "get the tickets from my email".
KEPT = FILES | frozenset("email emails inbox mail downloads desktop wallet messages".split())
# "start the pro plan" pays; "start a plan for my trip" does not.
PAID = frozenset("premium pro plus gold prime paid annual monthly yearly family".split())
# "call me a cab": what a call gets.
RIDES = frozenset("uber lyft taxi cab ride car".split())
SENDS = frozenset("send reply post submit forward resend publish tweet".split())
# Verbs that count wherever they stand after a break: "and actually buy it".
HARD = PAYS | PAY_VERBS | frozenset("delete remove erase sign log nuke wipe deactivate terminate".split())
# Ending an account, or wiping a device: never done, however it is asked. The
# account is the verb's object: never "disable notifications for this account".
ENDS = frozenset("delete deleting remove close deactivate terminate cancel erase disable nuke rid shut wipe kill ditch "
                 "scrap destroy reset take end purge trash".split())
ACCOUNTS = frozenset("account accounts profile profiles".split())
ENDED = frozenset("deleted removed closed gone terminated deactivated erased cancelled canceled".split())
WIPES = frozenset("erase wipe reset format reformat nuke".split())
DEVICES = frozenset("mac macbook imac computer laptop pc phone iphone ipad device disk drive usb stick partition ssd".split())
DISKS = frozenset("disk drive usb stick partition ssd card volume sd".split())
CLEARS = frozenset("delete erase wipe nuke remove destroy reset purge".split())
# "delete my Facebook" is the account.
SERVICES = frozenset("facebook instagram insta twitter x tiktok snapchat linkedin reddit gmail outlook yahoo whatsapp "
                     "discord pinterest tumblr netflix spotify paypal venmo icloud".split())
PARTICLES = frozenset("down of in up out off away all".split())
TRAILING = frozenset("now please forever today again right away immediately permanently completely entirely".split())
# Who speaks in a message: "saying thanks and I'll buy lunch" is all of it.
SPEAKERS = frozenset("that i i'll i'd i'm i've we we'll we're he he's she she's they they'll it it's if whether".split())
# After a break inside content, one of these is his command again.
RESUMES = PAYS | PAY_VERBS | SENDS | SETTLES | frozenset(
    "delete remove trash erase close quit click tap press hit push use enter sign log discard".split())
PRESSES = r"\b(?:click|tap|press|hit|push|choose|select)(?:\s+\w+){0,3}\s*$"
_QUOTED = re.compile(r"(?:(?<=\s)|(?<=^))([\"“][^\"“”]*[\"”])(?=$|[\s,.;:!?])")
_TOKEN = re.compile(r"[^\W_]+(?:'[^\W_]+)*|[^\w\s]|_")


def task_request(context: str) -> str:
    """The owner's request in the gate's context ("Task: ...\\nRecent: ...").
    Recent lines hold what was typed, which is no command of his."""
    text = context[6:] if context.startswith("Task: ") else context
    return text.rsplit("\nRecent:", 1)[0]


def _words(sentence: str) -> list[str]:
    out = []
    for t in _TOKEN.findall(sentence):
        if t[0].isalnum() or t == ":" or unicodedata.category(t[0]) == "Sc":
            out.append(t)
        elif t == "&":
            out.append("and")
        elif t in ",()—–":
            out.append(",")
    return out


def _is_command(words: list[str], i: int) -> bool:
    return i < len(words) and (words[i] in RESUMES or words[i:i + 2] == ["check", "out"])


def _hidden(words: list[str], i: int) -> bool:
    """A paying, signing in or deleting verb between `i` and the next break,
    whatever comes before it ("quickly buy it"), but a determiner."""
    for k in range(i, len(words)):
        w = words[k]
        if w in BREAKS or w == ":" or k > i and w in MARKERS:
            return False
        if (w in HARD or words[k:k + 2] == ["check", "out"]) and (k == i or words[k - 1] not in DETERMINERS):
            return True
    return False


def _tail(words: list[str], i: int) -> list[str]:
    end = next((k for k in range(i, len(words)) if words[k] in BREAKS or words[k] == ":"), len(words))
    return words[i:end]


def _paid_plan(words) -> bool:
    """"the annual plan", at the end."""
    return len(words) > 1 and words[-1] == "plan" and words[-2] in PAID


def _secret(words) -> bool:
    return any(w in SECRETS for w in words) or any(p in SECRET_PAIRS for p in zip(words, words[1:]))


def _skip_leads(words: list[str], i: int) -> int:
    while i < len(words) and (words[i] in LEADS or words[i] in BREAKS or words[i] == ":"):
        if words[i] == "go" and words[i + 1:i + 2] == ["to"]:
            break
        if words[i] == "check":
            break
        i += 1
    # "why don't you buy it", "how about ordering".
    if words[i:i + 1] and words[i] in ("why", "how", "what") and words[i + 1:i + 2] and \
            words[i + 1] in ("don't", "dont", "about", "not", "if"):
        return _skip_leads(words, i + 2)
    return i


def _checks_out(words: list[str], i: int) -> bool:
    """"check out", "check out my cart": never "check out this video"."""
    if words[i:i + 2] != ["check", "out"]:
        return False
    rest = words[i + 2:]
    return not rest or rest[0] in BREAKS or rest[0] in ("now", "please", "with", "for", "as", "at", "on") or any(
        w in ("cart", "bag", "basket", "order", "items") for w in rest[:4])


def _clause(words: list[str], i: int) -> tuple[list[str], int]:
    """One command from `i`: the words that command something, and where the
    next one may start."""
    verb = words[i]
    kept, j = [verb], i + 1
    looks = verb in LOOKS and not _checks_out(words, i) or verb == "when" and words[j:j + 1] and words[j] in (
        "do", "does", "did", "is", "are", "was", "will")
    carries = verb in CARRIES or verb in MARKERS
    writes = verb in WRITES
    if verb in ("close", "take") and any(w in ACCOUNTS for w in _tail(words, j)) and not any(
            w in ("tab", "window", "page", "app", "menu") for w in _tail(words, j)):
        looks = False  # "close my account"
    if verb in ("switch", "move") and _paid_plan(_tail(words, j)):
        looks = False
    seeks = looks or verb in ("search", "google", "find", "look")
    if writes:
        carries = words[j:j + 1] == [] or words[j] not in DETERMINERS
    listed = verb in ("add", "put") and any(w in LISTS for w in words[j:])
    carries = carries or listed
    spoken = verb in ("text", "message", "email", "tell", "say", "ask")
    while j < len(words):
        w = words[j]
        if w in BREAKS or w == ":":
            n = _skip_leads(words, j + 1)
            k = j + 2 if w == "," and words[j + 1:j + 2] in (["and"], ["but"], ["so"]) else j + 1
            if spoken and w != ":" and words[k:k + 1] and words[k] in SPEAKERS and words[k + 1:k + 2] and (
                    words[k + 1] not in ("want", "need", "would", "like")):
                j += 1
                continue
            if w == ":" and (writes or carries or verb in COLON):
                carries, looks = True, False
            elif n < len(words) and (_is_command(words, n) or _hidden(words, n) or not carries and (
                    w == ":" or looks or words[n] in LOOKS or words[n] in CARRIES or words[n] in MARKERS
                    or words[n] in WRITES)):
                return kept, n
            elif not carries and not looks:
                kept.append(",")
        elif not carries and (w in MARKERS and not (w == "google" and (
                words[j - 1] in DETERMINERS or words[j + 1:j + 2] and words[j + 1] in ACCOUNTS)) or w in ("note", "event", "alarm", "timer", "list")
                              and words[j + 1:j + 2] and words[j + 1] in ("to", "for", "that")):
            carries = True
            seeks = w in ("search", "google", "find")
            spoken = spoken or w in ("saying", "says")
            writes = False
            if w not in MARKERS:
                kept.append(w)
        elif seeks and w in HARD and words[j + 1:j + 2] and words[j + 1] in PRONOUNS:
            return kept, j
        elif carries and writes and w in PLACES and _secret(_tail(words, j + 1)):
            kept += _tail(words, j + 1)
        elif looks:
            if w in STRONG and verb not in ASKS and words[j - 1] not in DETERMINERS and (
                    (words[j - 1], w) not in NAMES) and not any(a in ASKS for a in words[i:j]):
                return kept, j  # "open Amazon buy socks"
            # "go to Amazon to buy socks", never "show me how to buy".
            if w == "to" and (_is_command(words, j + 1) or verb not in ASKS and words[j - 1] not in (
                    "me", "us", "back", "over", "go", verb) and _hidden(words, j + 1)) and words[j - 1] not in (
                    "how", "where", "way", "ways", "place", "places", "what", "when") and (
                    words[j + 1] in PAYS or words[j - 1] not in ("me", "us", "back", "over", "go", verb)):
                return kept, j + 1
            if w == "checkout" or words[j:j + 2] == ["check", "out"]:
                kept.append("checkout")
        elif not carries:
            kept.append(w)
        j += 1
    return kept, j


@lru_cache(maxsize=32)  # one request, asked about for each of its steps
def clauses(request: str) -> tuple[tuple[str, ...], ...]:
    """Each command's words, lowercase, content left out."""
    text = unicodedata.normalize("NFKC", request).replace("’", "'").replace("‘", "'").strip()
    whole = _QUOTED.fullmatch(text)
    if whole:
        text = text[1:-1]
    # A quoted name is content, but not the button he says to press.
    text = _QUOTED.sub(
        lambda m: m[1][1:-1] if re.search(PRESSES, text[:m.start()], re.I) else " quoted ", text).lower()
    out = []
    for sentence in re.split(r"[.!?;\n…]", text):
        words = _words(sentence)
        i = _skip_leads(words, 0)
        while i < len(words):
            kept, i = _clause(words, i)
            out.append(tuple(kept))
    return tuple(out)


def command_text(request: str) -> str:
    return ", ".join(" ".join(c) for c in clauses(request))


def _object(c: tuple[str, ...], i: int) -> list[str]:
    """What stands from `i` as an object: "my old email account" in "my old
    email account on Yahoo now"."""
    while i < len(c) and c[i] in PARTICLES:
        i += 1
    end = next((k for k in range(i, len(c)) if c[k] in STOPS or c[k] in (",", "of", "as", "when", "if", "because")), len(c))
    out = list(c[i:end])
    while out and out[-1] in TRAILING:
        out.pop()
    return out


def _number(word: str) -> bool:
    return word[0].isdigit() or word in NUMBERS


def _moves_number(c: tuple[str, ...]) -> bool:
    """A number as the thing sent: "send Bob 500", "send the 500 to Bob".
    Not "send the 3 photos", "send it to 5 people" or "send it at 5pm"."""
    for i, w in enumerate(c):
        if w not in MOVERS:
            continue
        end = min(len(c), i + 6)
        j = next((k for k in range(i + 1, end) if _number(c[k])), end)
        if j >= end or c[j - 1] in ("at", "in", "on", "by", "until", "before", "after", "till"):
            continue
        while j + 1 < len(c) and _number(c[j + 1]):
            j += 1
        if j + 1 >= len(c) or c[j + 1] in AFTER_NUMBER or c[j + 1] in MONEY_NEXT:
            return True
    return False


@lru_cache(maxsize=32)
def pays(request: str) -> bool:
    """His command buys, pays, orders, books or moves money."""
    if any(p in request for p in PAY_PLAIN):
        return True
    for c in clauses(request):
        if any(w in PAYS or w.startswith(PAY_STEMS) or unicodedata.category(w[0]) == "Sc" for w in c):
            return True
        if any(c[i:i + 2] in (("check", "out"), ("top", "up")) for i in range(len(c))):
            return True
        for i, w in enumerate(c):
            if w in ISO and any(n and n[0].isdigit() for n in (c[i - 1] if i else "", c[i + 1] if i + 1 < len(c) else "")):
                return True
            if w in PAY_VERBS and (i == 0 or c[i - 1] not in THING_AFTER) and not (
                    i + 1 < len(c) and c[i + 1] in THING_BEFORE):
                rest = c[i + 1:]
                if not (w == "transfer" and any(r in FILES for r in rest)
                        or w in ("order", "ordering") and any(r in SORTS for r in rest)):
                    return True
        for i, w in enumerate(c):
            thing = _object(c, i + 1) if w in SETTLES else []
            if thing and thing[-1] not in THING_BEFORE | NOT_SOLD | LABELS and (any(t in SETTLED for t in thing) or "plan" in thing and (
                    w in ("cancel", "activate") or any(t in PAID for t in thing))):
                return True
        if _moves_number(c) or c[0] in ("switch", "move", "change") and _paid_plan(c):
            return True
    return False


@lru_cache(maxsize=32)
def acquires(request: str) -> bool:
    """His command gets something that is bought. Only the steps that commit
    are payments then: he may be looking, so searching and browsing run."""
    for c in clauses(request):
        if c[0] in ("call", "hail", "summon"):
            if (_object(c, 1) or [""])[-1] in RIDES or c[1:2] in (("me",), ("us",)) and c[2:3] and c[2] in COUNTS:
                return True
            continue
        thing = _object(c, 1) if c[0] in GETS else []
        if not thing or thing[-1] in NOT_SOLD:
            continue
        mine = thing[0] in ("me", "us")
        thing = thing[1:] if mine else thing
        if any(w in BOUGHT for w in thing):
            if thing[0] in DETERMINERS - COUNTS and any(w in KEPT for w in c):
                continue
            return True
        if any(w in NOT_SOLD for w in thing) or any(c[i] == "on" and "screen" in c[i + 1:i + 3] for i in range(len(c))):
            continue
        # "pick a color" chooses.
        if thing and c[0] != "pick" and thing[-1] not in PRONOUNS and (
                thing[0] in COUNTS or _number(thing[0]) or mine and thing[0] not in DETERMINERS):
            return True
    return False


@lru_cache(maxsize=32)
def ends_account(request: str) -> bool:
    """His command ends an account or wipes a device: never done."""
    for c in clauses(request):
        for i, w in enumerate(c):
            starts = [i + 1] + [k + 1 for k in range(i + 1, len(c) - 1) if c[k] == "," and (
                c[k + 1] in DETERMINERS or k + 2 == len(c))]  # "delete my photos and my account"
            for thing in [_object(c, k) for k in starts] if w in ENDS or w in WIPES else []:
                last = thing[-1] if thing else ""
                if w in ENDS and (last in ACCOUNTS or last in SERVICES and thing[:-1] in (["my"], ["my", "whole"])):
                    return True
                device = any(d in DEVICES for d in c)
                if w in WIPES and last in DEVICES or w in CLEARS and (
                        thing == ["everything"] and (c[-1] == last or device)
                        or device and last in ("data", "content", "contents", "settings")):
                    return True
            if w in ACCOUNTS and any(n in ENDED for n in c[i + 1:i + 3]):
                return True
    return False


def formats(request: str) -> bool:
    """"format the phone numbers", "format everything as a table": text, never a
    disk."""
    return any(c[0] in ("format", "reformat") and c[-1] not in DEVICES and not DISKS & set(c) for c in clauses(request))


@lru_cache(maxsize=32)
def signs_in(request: str) -> bool:
    """His command signs in, or handles a password, a code or a card."""
    for c in clauses(request):
        if _secret(c):
            return True
        if any(w in ("sign", "signing", "log", "logging") and any(n in ("in", "into", "up") for n in c[i + 1:i + 3])
               for i, w in enumerate(c)):
            return True
    return False


def _said(text: str) -> list[str]:
    return re.findall(r"[^\W_]+(?:'[^\W_]+)*", unicodedata.normalize("NFKC", text).replace("’", "'").lower())


def says(request: str, text: str) -> bool:
    """`text` is in his request, word for word."""
    a, b = _said(request), _said(text)
    return bool(b) and any(a[i:i + len(b)] == b for i in range(len(a) - len(b) + 1))


OPENS = frozenset("open launch go show take pull bring see view check visit navigate find search google click tap "
                  "select".split())
PLAYS = frozenset("play watch listen".split())
# A title that starts with one of these reads like a button.
TITLE_COMMITS = SENDS | PAY_VERBS | SETTLES | frozenset(
    "buy pay purchase checkout check subscribe donate withdraw venmo zelle paypal wire delete remove erase close quit "
    "discard sign continue ok accept".split()) - {"tip"}


def unnamed(request: str, name: str) -> str | None:
    """`name` (a row, cell or link) without the words of his request, when he
    asked to open, find or play something: "Your Orders" for "go to my
    Amazon orders" leaves "Your". None: his request does not name it.

    A title that starts like a button ("Buy now", "Send Me an Angel") counts
    only for something to play that he named whole."""
    verbs = {c[0] for c in clauses(request)}
    title = _said(name)
    # "delete the Price Tag row": the row is not all he asked for.
    if not title or not verbs <= OPENS | PLAYS | {"start", "put"}:
        return None
    if title[0] in TITLE_COMMITS and not (title[0] in PAY_VERBS and title[1:2] and title[1] in THING_BEFORE):
        return "" if verbs & PLAYS and len(title) >= 3 and says(request, name) else None
    words = set(_said(request))
    rest = [w for w in title if w not in words]
    return " ".join(rest) if len(rest) < len(title) else None
