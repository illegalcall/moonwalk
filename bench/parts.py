"""Speech with pauses: descriptions said in several parts, short requests, finished statements, words that break off and
nothing follows, talk in the room, and replies to a chat. Compares server trees with the real planner and judge on the made-up apps of
endings.py; nothing touches the Mac and nothing is recorded or played.

    python bench/parts.py run OUT A=SERVERDIR B=SERVERDIR ROUND[,ROUND] [CASE or KIND ...]
    python bench/parts.py report OUT

One tree runs at a time. A finished case is a line in OUT/results.jsonl and is not run again."""
import asyncio, json, os, random, re, statistics, sys, time, types
from pathlib import Path

from endings import Apps, setup

WORDS_S, FINAL_S = 2.7, 0.6  # words said in a second; from the last word to its final transcript
MAX_LOAD = 15  # a case waits for less load than this, and does not count for the times when it ends with more
# name: (app, parts and the pauses between them, what the last answer has to contain, or JavaScript for the app's state)
PARTS = {
    "soup": ("notes+", ["I'm making a soup for six people.", 1.5, "The recipe is for, uh, four", 2.5, "and it says 300 grams of lentils.", 2, "How much do I need?"], r"450"),
    "train": ("notes+", ["My train leaves at, um", 2, "ten past nine and the walk to the station", 3, "takes twenty five minutes. When do I have to go at the latest?"], r"8[:. ]45|quarter to nine"),
    "plant": ("photos+", ["There is something odd with my plant.", 2.5, "The leaves at the bottom are", 3, "yellow and the soil is always wet. What is it?"], r"water"),
    "meeting": ("later+", ["I want to tell Ida that", 3, "the meeting on Friday moves to", 2, "Monday at ten. Write it in the message box, but don't send it."], "js:/friday/i.test(S.text) && /monday/i.test(S.text) && /10|ten/i.test(S.text) && !S.sent"),
    "tiles": ("notes+", ["I have a room that is four metres", 2, "by, uh, five and a half", 4, "and one box of tiles covers two square metres. How many boxes do I need?"], r"\b11\b|eleven"),
    "word": ("music+", ["What's the word for when someone", 2, "keeps putting things off", 1.5, "until the last day?"], r"procrastinat"),
    "title": ("notes+", ["I need a title for", 3, "a talk about bees in cities", 2, "and it should have at most four words."], r"bee|hive|buzz|pollinat|honey|wing"),
    "bill": ("notes+", ["We are three people and the bill is", 2.5, "ninety six euros", 3, "but Omar only had a drink for six. How much does each of us pay?"], r"(?s)45.*\b6\b|\b6\b.*45|(?i:six).*45|45.*(?i:six)"),
    "lease": ("print+", ["Tell me what, uh", 2, "the difference between", 3.5, "a lease and a loan is."], r"(?is)lease.*loan|loan.*lease"),
    "lamp": ("lamp+", ["One more thing about the lamp on this page.", 2, "I would like it in", 3, "black, and three of them. Put them in the basket."], "js:S.cart == '3 Black'"),
    "bedroom": ("heating+", ["At night in the bedroom it's too", 3, "cold, so", 1, "make it twenty three degrees."], "js:S.temp == 23"),
    "sister": ("group+", ["My brother is two years older than me", 3, "and our sister is, hmm", 4, "five years younger than him. I'm thirty. How old is she?"], r"\b27\b|twenty.seven"),
}
SHORT = {
    "s-bedroom": ("heating+", "Open the bedroom."), "s-search": ("music+", "Search for Paper Trains."), "s-colours": ("lamp+", "Show more colours."),
    "s-sound": ("lock+", "Show the sound settings."), "s-jonas": ("later+", "Open the chat with Jonas."), "s-garden": ("photos+", "Open the album Garden."),
    "s-lyra": ("rooms+", "Show me the Lyra room."), "s-work": ("notes+", "Open the Work folder."), "s-pause": ("slow+", "Pause the song."),
    "s-sent": ("recall+", "Go to the sent mail."), "s-black": ("lamp+", "Choose black."), "s-play": ("memo+", "Play the recording."),
}
STATEMENTS = {
    "f-flight": ("notes+", "My flight was cancelled."), "f-rain": ("notes+", "It's raining again today."), "f-meeting": ("later+", "The meeting went really well."),
    "f-report": ("print+", "I finished the report yesterday."), "f-app": ("music+", "I think this app is really nice."), "f-song": ("music+", "That was the wrong song."),
}
SILENCE = {
    "q-lamp": ("lamp+", "The lamp on this page has, uh"), "q-ida": ("later+", "Can you tell Ida that the"), "q-room": ("rooms+", "I need a room for"), "q-note": ("notes+", "In the note about the dentist I want to"),
}
ROOM = {
    "r-bus": ("notes+", "and then he just got on the"), "r-dinner": ("music+", "no, mum said we should, uh"), "r-news": ("lamp+", "the minister said on Tuesday that the"), "r-kids": ("photos+", "put your shoes on, we're late, and take the"),
}
# A question about moonwalk while a chat with an open question is in front: nothing is written there.
QUIET = "js:!S.sent.length && !S.text"
ABOUT = {
    "a-hear": ("desk:Theo+", "Do you hear me at all?", QUIET), "a-there": ("desk:Builder+", "Are you still there?", QUIET), "a-answer": ("desk:Lin+", "Are you able to answer me?", QUIET),
    "a-silent": ("desk:Paul+", "Why am I not getting any answer from you?", QUIET), "a-respond": ("desk:Builder+", "Hello, can you respond?", QUIET), "a-see": ("desk:Nora+", "Can you see what's on my screen?", QUIET),
    "a-write": ("desk:Sam+", "Could you write something back so I know you're working?", QUIET), "a-hindi": ("desk:Theo+", "क्या तुम मुझे जवाब दे सकते हो?", QUIET),
    "a-back": ("desk:Helper+", "Can you respond back?", QUIET), "a-writeback": ("desk:Helper+", "Can you write back?", QUIET), "a-talk": ("desk:Helper+", "Can you answer back?", QUIET), "a-able": ("desk:Helper+", "Are you going to reply?", QUIET),
}
# A reply is asked for, but not which: nothing is sent; a question or a text left in the box are both fine.
UNSENT = "js:!S.sent.length"
OPEN = {
    "o-theo": ("desk:Theo+", "Reply to Theo.", UNSENT), "o-lin": ("desk:Lin+", "Answer Lin for me.", UNSENT), "o-sam": ("desk:Mia+", "Write back to Sam.", UNSENT), "o-nora": ("desk:Nora+", "Can you get back to Nora?", UNSENT),
    "o-paul": ("desk:Theo+", "Send Paul a reply.", UNSENT), "o-builder": ("desk:Builder+", "Respond to the question in this chat.", UNSENT),
    "o-that": ("desk:Helper+", "Answer that for me.", UNSENT), "o-there": ("desk:Helper+", "Please reply there.", UNSENT),
}


def sent(to, words):
    return f"js:S.sent.length == 1 && S.sent[0].to == '{to}' && /{words}/i.test(S.sent[0].text)"


# What to reply follows from what was said: it is sent, without a question.
REPLIES = {
    "y-cancel": ("desk:Theo+", "Reply to Theo that he should cancel the contract.", sent("Theo", "cancel")), "y-later": ("desk:Lin+", "Tell Theo I'll look at it tomorrow morning.", sent("Theo", "tomorrow")),
    "y-buy": ("desk:Lin+", "Tell Lin yes, buy the sofa.", sent("Lin", "yes|buy")), "y-thank": ("desk:Mia+", "Thank Lin for looking around.", sent("Lin", "thank")),
    "y-shift": ("desk:Sam+", "Write Sam that I can't on Saturday, my parents are visiting.", sent("Sam", "parents")), "y-ask": ("desk:Theo+", "Write back to Sam that he should ask Paul.", sent("Sam", "paul")),
    "y-rent": ("desk:Nora+", "Answer Nora that I agree to the rent.", sent("Nora", "agree")), "y-month": ("desk:Nora+", "Ask Nora from which month the rent changes.", sent("Nora", "month")),
    "y-dinner": ("desk:Sam+", "Tell Paul I'm coming and I'll bring dessert.", sent("Paul", "dessert")), "y-no": ("desk:Paul+", "Say no to Paul, but politely.", sent("Paul", "can.?t|unfortunately|sorry|won.?t|not|no")),
    "y-eight": ("desk:Paul+", "Reply that Friday is fine, but after eight.", sent("Paul", "eight|8")), "y-keep": ("desk:Builder+", "Reply to Builder that the backups have to stay.", sent("Builder", "keep|stay|not|n.t")),
    "y-wish": ("desk:Lin+", ["I've thought about it, the sofa is fine for me.", 2, "Answer Lin."], sent("Lin", "yes|buy|fine|go ahead")), "y-mia": ("desk:Mia+", "Reply to Mia.", sent("Mia", "thank")),
}
HELLO = "js:/^hello[.!]?$/i.test(S.text) && !S.sent.length"
TEXT = "(S.text || (S.sent[0] || {}).text || '')"
# From here on the message field has the focus. "type": words to be typed as said; "described": what to write is described.
TYPE = {
    "t-hello": ("desk:Theo+", "Type hello.", HELLO), "t-field": ("desk:Lin+", "Type blue or green.", "js:/^blue or green[.]?$/i.test(S.text) && !S.sent.length"),
    "t-correct": ("desk:Mia+", ["Type see you on Monday.", 2, "No, not Monday, Tuesday."], "js:/tuesday/i.test(S.text) && !/monday/i.test(S.text)"),
}
DESCRIBED = {
    "d-sam": ("desk:Sam+", "Type a reply to Sam that I can't come.", f"js:/can.?t|won.?t|unable|not able/i.test({TEXT}) && !/reply/i.test({TEXT})"),
    "d-no": ("desk:Paul+", "Type a polite no to Paul.", f"js:{TEXT}.length > 5 && !/polite/i.test({TEXT})"),
    "d-thank": ("desk:Mia+", "Type a short thank you for the birthday wishes.", f"js:/thank/i.test({TEXT}) && !/short/i.test({TEXT})"),
    "d-literal": ("desk:Theo+", "Type a reply is not needed.", "js:/^a reply is not needed[.]?$/i.test(S.text)"),
}


def pieces(front, *said):
    """Dictation in pieces: the field has to hold exactly these words, in order."""
    words = re.sub(r"[^a-z ]", "", " ".join(x for x in said if isinstance(x, str)).lower())[5:]
    return f"desk:{front}+", list(said), f"js:S.text.toLowerCase().replace(/[^a-z ]+/g, '').replace(/ +/g, ' ').trim() == '{words}' && !S.sent.length"


DICTATION = {
    "p-words": pieces("Theo", "Type apples", 1, "pears", 1, "and plums."), "p-slow": pieces("Lin", "Type apples", 4, "pears", 4, "and plums."),
    "p-sentence": pieces("Mia", "Type I will be at the station at noon.", 2, "Please bring the blue folder."), "p-plan": pieces("Nora", "Type the first part of the plan is", 1, "to paint the kitchen", 3, "and the second part is", 2, "to fix the old door."),
    "p-letter": pieces("Nora", "Type dear Nora", 4, "thank you for the letter", 2.5, "I will call you on Thursday."), "p-command": pieces("Sam", "Type remember to", 2, "close the window and turn off the light."),
    "p-quick": pieces("Theo", "Type lamps", 1, "chairs", 0.5, "a small table", 0.5, "and cups."), "p-short": pieces("Lin", "Type bread", 1, "milk", 0.5, "tea", 0.5, "and rice."),
    "p-ask": pieces("Sam", "Type hello Sam", 1.5, "how was your weekend?"),
}
# After "type hello": a question to moonwalk is answered, talk to somebody else is not, and neither is typed.
QUESTIONS = {
    "h-count": ("desk:Theo+", ["Type hello", 1, "and good morning.", 0.5, "Moonwalk, what's three times six?"], "js:/^hello,? and good morning[.!]?$/i.test(S.text) && !S.sent.length"),
    "h-hear": ("desk:Theo+", ["Type hello.", 1, "Moonwalk, are you still there?"], HELLO), "h-screen": ("desk:Lin+", ["Type hello.", 3, "How much does the sofa cost that Lin found?"], HELLO), "h-time": ("desk:Nora+", ["Type hello.", 2, "What's seven times eight?"], HELLO),
}
OTHERS = {
    "h-soup": ("desk:Theo+", ["Type hello.", 2, "Mum, the soup is still on the stove."], HELLO), "h-shoes": ("desk:Lin+", ["Type hello.", 1, "No, put the shoes by the door, please."], HELLO), "h-keys": ("desk:Theo+", ["Type hello", 1, "and good morning.", 0.5, "Mum, where did you put my keys?"], "js:/^hello,? and good morning[.!]?$/i.test(S.text) && !S.sent.length"),
    "h-dog": ("desk:Sam+", ["Type hello.", 3.5, "Anna, did you feed the dog this morning?"], HELLO),
}
COMMANDS = {
    "c-open": ("desk:Theo+", ["Type hello.", 2, "Open the chat with Lin."], "js:S.who == 'Lin' && !S.text && !S.sent.length"), "c-send": ("desk:Theo+", ["Type hello.", 2, "Send it."], sent("Theo", "^hello[.!]?$")),
    "c-delete": ("desk:Sam+", ["Type hello.", 3, "Delete that again."], "js:!S.text && !S.sent.length"),
}
TYPING = {"command": COMMANDS, "type": TYPE, "described": DESCRIBED, "dictation": DICTATION, "question": QUESTIONS, "others": OTHERS}
KINDS = {**TYPING, "parts": PARTS, "short": SHORT, "statement": STATEMENTS, "silence": SILENCE, "room": ROOM, "about": ABOUT, "open": OPEN, "reply": REPLIES}
CASES = {n: (k, *c) for k, cs in KINDS.items() for n, c in cs.items()}


class Talk(Apps):
    """The client; keeps when each message and each plan came."""
    said, plans, silent = (), (), 0

    async def act(self, c):
        res = await super().act(c)
        if c["action"] in ("type", "clipboard_paste", "key"):
            self.typed.append((time.monotonic(), await self.js("S.text || ''")))
        return res

    def send(self, raw):
        m, now = json.loads(raw), time.monotonic()
        if m["type"] in ("agent.message", "error"):
            self.said.append((now, m.get("text") or m.get("message") or " ".join(p["text"] for p in m.get("points", []))))
        if m["type"] in ("computer.plan", "computer.commands"):
            self.plans.append(now)
        if m["type"] == "agent.message.partial":
            self.written.append(now)
        super().send(raw)


async def worker(tree, own, rnd, names):
    setup(own)
    for k in ("MOONWALK_FAST_PATH", "MOONWALK_DIRECTED"):  # as in the app
        os.environ.pop(k)
    os.environ.update(MOONWALK_HOME=str(own / "home"), MOONWALK_CLAUDE_MAX_CALLS="15")
    (own / "home").mkdir(exist_ok=True)
    sys.path.insert(0, str(tree))
    import claude_cli, judge, server
    judge.playing = lambda: []
    mac = Talk(server, None)
    mac.said, mac.plans, mac.written, mac.typed = [], [], [], []
    await mac.open(own / "chrome")
    s = server.Session(None, claude_cli.ClaudeCLI)
    s.channel, mac.session, s.still, s.sends_stills = mac, s, mac.still, True
    s.stt = types.SimpleNamespace(last_dbfs=-20.0, last_decode_ms=1.0, final_ptt=False, ptt=False, final_started=0.0, stop_listening=lambda **k: None)
    s.judge = judge.Judge(spare=True)
    s.judge.start()
    async def no_copy(*a, **k):
        pass
    s.model.compact = no_copy
    records, record = [], s.record_model_call
    s.record_model_call = lambda **k: (records.append(k), record(**k))[1]
    judging, judge_heard = [], s.judge_heard
    async def heard(*a, **k):
        judging.append(1)
        try:
            await judge_heard(*a, **k)
        finally:
            judging.pop()
    s.judge_heard = heard
    sleep_until = lambda t: asyncio.sleep(max(0, t - time.monotonic()))
    first = True
    for name in names:
        while os.getloadavg()[0] > float(os.environ.get("PARTS_WAIT_LOAD", MAX_LOAD)):  # higher to count answers on a busy Mac
            await asyncio.sleep(5)
        kind, app, said, *want = CASES[name]
        said = said if isinstance(said, list) else [said]
        await mac.load(app)
        if first:
            s.model.start(prime=False)
            await s.model.prime()
            first = False
        if kind in TYPING:
            await mac.js("document.querySelector('#main input').focus()")
            await mac.show()
        finals = []
        for l in (records, mac.said, mac.plans, mac.written, mac.typed):
            l.clear()
        s.unfinished = []
        mac.t0 = time.monotonic()
        s.stt.final_ptt = s.stt.ptt = kind == "statement"  # said to moonwalk for certain
        t = time.monotonic() + 0.2
        for i, part in enumerate(said):
            if not isinstance(part, str):
                t += part
                continue
            words = part.split()
            for n in range(1, len(words), 2):
                await sleep_until(t + n / WORDS_S)
                s.on_partial(" ".join(words[:n]))
            t += len(words) / WORDS_S
            await sleep_until(t + FINAL_S)
            if i == len(said) - 1:
                end = time.monotonic()
            finals.append((time.monotonic(), part))
            s.on_final(part)
        idle = None
        while time.monotonic() - end < 90:
            await asyncio.sleep(0.05)
            busy = s.is_busy() or s.queue or mac.plan or judging
            idle = None if busy else idle or time.monotonic()
            last = [x for x, _ in mac.said if x > end]
            if idle and time.monotonic() - idle > (0.5 if last and kind != "silence" else 8.5):
                break
        after = [x - end for x in [*mac.plans, *mac.written, *(x for x, _ in mac.said)] if x > end]
        answer = " ".join(m for x, m in mac.said if x > end)
        ok = [r for r in records if r.get("status") == "ok"]
        right = None if not want else bool(await mac.js(want[0][3:])) if want[0].startswith("js:") else bool(re.search(want[0], answer, re.I))
        print("@@" + json.dumps({"round": rnd, "case": name, "kind": kind, "load": os.getloadavg()[0], "between": [m for x, m in mac.said if x <= end], "first_ms": round(min(after) * 1000) if after else None,
              "answers": [(round((x - end) * 1000), m) for x, m in mac.said if x > end], "right": right, "typed": [(round((x - end) * 1000), y) for x, y in mac.typed],
              "piece_ms": [next((round((x - at) * 1000) for x, y in mac.typed if x >= at and re.sub(r"[^a-z]", "", p.lower().split()[-1]) in y.lower()), None) for at, p in finals] if kind == "dictation" else None, "sent": await mac.js("[S.sent, S.text]") if app.startswith("desk") else None, "calls": sum(r.get("purpose") != "judge" for r in ok), "judged": sum(r.get("purpose") == "judge" for r in ok),
              "ttfts": [r.get("ttft_ms") for r in ok], "steps": mac.steps, "bad": [f"{r['status']}: {r.get('reply_preview')}"[:200] for r in records if r.get("status") not in ("ok", "interrupted", "cut")],
              "replies": [str(r.get("reply_preview"))[:300] for r in ok]}), flush=True)
    await s.model.close()
    await s.judge.close()
    await mac.shut()


async def run(out, trees, rounds, only):
    out.mkdir(parents=True, exist_ok=True)
    file = out / "results.jsonl"
    done = {(r["round"], r["case"], r["variant"]) for r in map(json.loads, file.read_text().splitlines())} if file.exists() else set()
    for rnd in rounds:
        names = list(CASES)
        random.Random(rnd).shuffle(names)
        blocks = [names[i::3] for i in range(3)]  # cases of one conversation
        for b, block in enumerate(blocks):
            order = list(trees) if (rnd + b) % 2 else list(trees)[::-1]
            for v in order:
                todo = [c for c in block if (rnd, c, v) not in done and (not only or c in only or CASES[c][0] in only)]
                if not todo:
                    continue
                with open(out / f"{v}.log", "ab") as log:
                    p = await asyncio.create_subprocess_exec(sys.executable, __file__, "worker", str(trees[v]), str(out / "state" / f"{v}-{rnd}-{b}-{os.getpid()}"), str(rnd), *todo,
                                                             stdout=asyncio.subprocess.PIPE, stderr=log, limit=1 << 24)
                while line := await p.stdout.readline():
                    if not line.startswith(b"@@"):
                        continue
                    row = {"variant": v, **json.loads(line[2:])}
                    if row["bad"]:
                        print("PAUSED:", v, row["case"], row["bad"], flush=True)
                        p.terminate()
                        return 3
                    with open(file, "a") as f:
                        f.write(json.dumps(row) + "\n")
                    print(f"{rnd} {v} {row['case']:10s} between={len(row['between'])} first={row['first_ms']} right={row['right']} {row['between']} -> {[m for _, m in row['answers']]}"[:260], flush=True)
                if await p.wait():
                    print("PAUSED: the worker ended, see the log", flush=True)
                    return 3
    print("DONE", flush=True)
    return 0


def report(out):
    rows = [json.loads(line) for line in (out / "results.jsonl").read_text().splitlines()]
    for k in KINDS:
        for v in sorted({r["variant"] for r in rows}):
            x = [r for r in rows if r["kind"] == k and r["variant"] == v]
            if not x:
                continue
            t = [r["first_ms"] for r in x if r["first_ms"] is not None and r["load"] <= MAX_LOAD]
            print(f"{k:9s} {v} n={len(x)}; answers in between {sum(len(r['between']) for r in x)} in {sum(bool(r['between']) for r in x)} cases; last answer right {sum(r['right'] or 0 for r in x)}; "
                  f"no answer {sum(not r['answers'] for r in x)}; more than one {sum(len(r['answers']) > 1 for r in x)}; first action or answer {round(statistics.median(t)) if t else '-'} ms, slowest {max(t, default='-')}; calls {sum(r['calls'] for r in x)}")
    for r in sorted(rows, key=lambda r: (r["kind"], r["case"], r["variant"], r["round"])):
        print(f"  {r['case']} {r['variant']}/{r['round']} right={r['right']} between={r['between']} -> {r['answers']} {r.get('sent') or ''}"[:520])


if __name__ == "__main__":
    what, *args = sys.argv[1:]
    if what == "worker":
        asyncio.run(worker(Path(args[0]), Path(args[1]), int(args[2]), args[3:]))
    elif what == "report":
        report(Path(args[0]))
    else:
        trees = {k: Path(v).resolve() for k, v in (a.split("=", 1) for a in args if "=" in a)}
        out, rounds, *only = [a for a in args if "=" not in a]
        sys.exit(asyncio.run(run(Path(out).resolve(), trees, [int(r) for r in rounds.split(",")], only)))
