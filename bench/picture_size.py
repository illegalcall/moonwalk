"""Compares two server trees on made-up screens: first token, whole step, and whether the right thing was clicked or said.
Nothing touches the Mac: a fake client shows the pictures and answers the steps, and all files go to the folder given.

    python bench/picture_size.py run SCREENS OUT A=SERVERDIR B=SERVERDIR ROUND[,ROUND] [--history CHARS] [CASE ...]
    python bench/picture_size.py report OUT [KIND ...]

SCREENS comes from picture_screens.py or picture_hard.py. --history starts each conversation with that much made-up
earlier work. One call runs at a time. A finished case is a line in OUT/results.jsonl and is not run again. Exit code 3:
calls were refused or slow."""
import asyncio, json, math, os, random, re, statistics, sys, time
from pathlib import Path

BLOCK, SLOW_MS, CASE_S, MAX_CALLS = 8, 9000, 60, 8  # cases per conversation; slow first token; limits of one case
MONITOR = {"id": 2, "name": "LG", "main": True, "x": 0, "y": 0, "width": 2560, "height": 1440, "scale": 1}


def setup(own):
    """Environment for a planner of its own: no file of the app, nothing of the Claude session this may run in."""
    for k in list(os.environ):
        if k.startswith(("CLAUDE_CODE_", "OTEL_", "MOONWALK_")) or k in ("CLAUDECODE", "CLAUDE_EFFORT", "ANTHROPIC_CUSTOM_MODEL_OPTION", "CLAUDE_MODEL_CONFIG"):
            del os.environ[k]
    own.mkdir(parents=True, exist_ok=True)
    os.environ.update(MOONWALK_MODEL="claude-cli", MOONWALK_MEMORY=str(own / "memory.db"), MOONWALK_TELEMETRY=str(own / "telemetry.db"),
                      MOONWALK_ARTIFACTS=str(own / "artifacts"), MOONWALK_CLAUDE_CWD=str(own / "claude"), MOONWALK_CONVERSATION=str(own / "conversation.json"),
                      MOONWALK_APPROVALS=str(own / "approvals.json"), MOONWALK_REVIEW="off", MOONWALK_FAST_PATH="0", MOONWALK_DIRECTED="0", MOONWALK_COMPACT_AT="100000000",
                      MOONWALK_CLAUDE_MAX_CALLS=str(MAX_CALLS))


def made_up_history(chars):
    """Earlier work in the form the server hands over: requests, replies and results."""
    r, lines, size = random.Random(5), [], 0
    words = "amber basil cedar delta ember fjord grove hazel indigo jasper kelp linden maple nectar olive pepper quartz raven sable tulip".split()
    while size < chars:
        a, b, n = r.choice(words), r.choice(words), r.randrange(100, 9999)
        lines += [f'Request: "open the {a} folder and rename file {n} to {b}" (in Finder / {a})',
                  f'  you: {{"plan":[{{"action":"click","target":{{"role":"AXRow","name":"{a}-{n}"}}}},{{"action":"key","keys":["return"]}},{{"action":"type","text":"{b}"}}],"finish":"Renamed {n} to {b}."}}',
                  f"  result: p{n} (3 steps): all steps ran and passed their checks", f"  ended: Renamed {n} to {b}."]
        size += sum(map(len, lines[-4:]))
    return "\n".join(lines)


class Mac:
    """The client: shows a case's pictures and answers what the planner does."""
    readyState = "open"

    def __init__(self, server, folder):
        import av
        self.av, self.server, self.folder, self.images, self.seq = av, server, folder, {}, 0

    def image(self, name):
        if name not in self.images:
            with self.av.open(str(self.folder / f"{name}.png")) as f:
                self.images[name] = next(f.decode(video=0)).reformat(format="yuv420p")
        return self.images[name]

    def load(self, case):
        self.images.clear()
        self.case, self.at, self.done, self.out = case, 0, asyncio.Event(), {}
        self.states = case.get("states") or [case["name"]]
        laptop = {"id": 1, "name": "Built-in Retina Display", "main": False, "width": 1512, "height": 982, "scale": 2}
        self.two = "shots" in case
        if self.two:
            x, y = case["laptop_at"]
            self.displays, self.seen = {1: {**laptop, "x": x, "y": y}, 2: MONITOR}, case["seen"]
        else:
            d = {**laptop, "x": 0, "y": 0, "main": True} if case["display"] == "laptop" else MONITOR
            d = {**d, "width": case["screen"][0], "height": case["screen"][1], "scale": case["scale"]}
            self.displays, self.seen = {d["id"]: d}, d["id"]
        self.show()

    def show(self):
        """The screen as it is now: display, windows, elements and three video frames."""
        c = self.case["shots"][str(self.seen)] if self.two else self.case
        d, s = self.displays[self.seen], self.session
        x, y, w, h = c["win"]
        s.on_message(json.dumps({"type": "state_snapshot", "screen": d, "frontmost_app": "App", "window_title": "", "window_frame": [x + d["x"], y + d["y"], w, h],
                                 "displays": [{**v, "active": k == self.seen} for k, v in self.displays.items()]}))
        s.on_message(json.dumps({"type": "ax.snapshot", "app": "App", "window": "", "elements": [
            {**e, "frame": [e["frame"][0] + d["x"], e["frame"][1] + d["y"], *e["frame"][2:]], **({"value": self.at} if e["name"] == "Step" else {})} for e in c["elements"]]}))
        self.now = self.image(f"{self.case['name']}-{self.seen}" if self.two else self.states[self.at])
        for _ in range(3):
            self.frame(self.now)

    def frame(self, image):
        """A frame of the video, which is smaller than a still: at most 1440 px and 3600 macroblocks."""
        f = min(1, 1440 / image.width, math.sqrt(3600 * 256 / image.width / image.height))
        self.seq += 1
        s = self.session
        s.frames_seen = self.seq
        s.frame = self.server.Frame(image.reformat(width=int(image.width * f) // 16 * 16, height=int(image.height * f) // 16 * 16, format="yuv420p"), time.monotonic(), self.seq)
        s.recent.append(s.frame)

    async def still(self):
        d = self.displays[self.seen]
        return self.server.Frame(self.now, time.monotonic(), self.seq, (d["x"] + d["width"] // 2, d["y"] + d["height"] // 2))

    def send(self, raw):
        m = json.loads(raw)
        loop = asyncio.get_running_loop()
        if m["type"] in ("computer.plan", "plan.append"):
            loop.call_soon(self.run, m)
        elif m["type"] == "computer.commands":
            for c in m["commands"]:
                loop.call_soon(lambda c=c: self.session.on_message(json.dumps({"type": "computer.command.results", "id": c["id"], **self.act(c)})))
        elif m["type"] == "agent.message":
            self.end(said=m["text"])

    def run(self, m):
        for st in m["steps"]:
            res = self.act(st)
            if self.done.is_set():
                return
            self.session.on_message(json.dumps({"type": "plan.step_result", "plan_id": m["plan_id"], "id": st["id"], **res}))
            if not res["ok"]:
                return
        self.session.on_message(json.dumps({"type": "plan.completed", "plan_id": m["plan_id"]}))

    def end(self, **out):
        if not self.done.is_set():
            self.out = {**out, "total_ms": (time.monotonic() - self.t0) * 1000}
            self.done.set()

    def place(self, st):
        t = st.get("target")
        if t is None:
            return st["x"], st["y"]
        hits = [e for e in self.session.ax.values() if e["id"] == t or isinstance(t, dict) and (t.get("name") or "").lower() in e["name"].lower() and t.get("role") in (None, e["role"])]
        if not hits:
            return None
        x, y, w, h = hits[0]["frame"]
        return x + w / 2, y + h / 2

    def act(self, st):
        a = st["action"]
        self.steps.append(a + ("+region" if "region" in st else "") + ("+earlier" if st.get("earlier") else ""))
        if a == "click":
            if (p := self.place(st)) is None:
                return {"ok": False, "error": "no such element"}
            x, y, w, h = self.case["target"]
            inside = x <= p[0] <= x + w and y <= p[1] <= y + h
            if "expect" not in self.case:
                self.end(hit=inside, by="element" if st.get("target") else "point", dx=round(p[0] - x - w / 2, 1), dy=round(p[1] - y - h / 2, 1))
            elif inside and self.at + 1 < len(self.states):
                self.at += 1
                for b in self.case["between"]:
                    self.frame(self.image(b))
                for _ in range(2 if self.case["between"] else 0):  # the last state, for as long as it takes to look
                    self.frame(self.image(self.states[self.at]))
                self.now = self.image(self.states[self.at])
                self.frame(self.now)
                self.session.on_message(json.dumps({"type": "ax.diff", "changed": [{**self.session.ax["e99"], "value": self.at}]}))
        elif a == "switch_screen" and self.two:
            to = str(st["display"]).lower()
            self.seen = 3 - self.seen if to == "next" else 1 if to in ("1", "secondary", "laptop") or "built" in to else 2
            self.show()
        elif a == "watch":
            shown = [self.image(b) for b in self.case.get("between") or []] + [self.now]
            for i in range(st.get("frames", 6)):
                at = round(st["ms"] * i / (st.get("frames", 6) - 1))
                f = self.server.Frame(shown[min(len(shown) - 1, i * len(shown) // st.get("frames", 6))], time.monotonic(), self.seq)
                self.session.watching[st["watch_id"]][1].append((at, self.session.model.watch_picture(f, st.get("region"))))
        elif a == "read_text":
            return {"ok": False, "error": "this window has no readable text"}
        else:
            self.frame(self.now)
        return {"ok": True}


async def worker(tree, folder, own, history):
    setup(own)
    sys.path.insert(0, str(tree))
    import claude_cli, server
    mac = Mac(server, folder)
    s = server.Session(None, claude_cli.ClaudeCLI)
    s.channel, mac.session, s.still, s.sends_stills = mac, s, mac.still, True
    async def no_copy(*a, **k):
        pass
    s.model.compact = no_copy  # it makes calls of its own while the next case runs
    records = []
    record = s.record_model_call
    s.record_model_call = lambda **k: (records.append(k), record(**k))[1]
    loop = asyncio.get_running_loop()
    answer = lambda d: print("@@" + json.dumps(d), flush=True)
    while line := await loop.run_in_executor(None, sys.stdin.readline):
        case, prime = json.loads(line)
        mac.steps = []
        mac.load(case)
        if prime:
            s.model.start(prime=False)
            if history:
                s.model.handover = claude_cli.HANDOVER + "\n" + made_up_history(history)
            await s.model.prime()
            answer({"primed": True})
            continue
        records.clear()
        s.unfinished = []
        mac.t0 = time.monotonic()
        s.instruct(case["instruction"])
        try:
            await asyncio.wait_for(mac.done.wait(), CASE_S)
        except TimeoutError:
            mac.end(said="no result in time")
        if s.model_task:
            s.model_task.cancel()
        try:
            await asyncio.wait_for(asyncio.shield(s.model.inflight), 30)
        except (Exception, asyncio.CancelledError):
            pass
        await asyncio.sleep(0.05)
        ok = [r for r in records if r.get("status") == "ok" and r.get("purpose") in ("plan", "retry", "correction")]
        first = ok[0] if ok else {}
        answer({**mac.out, "steps": mac.steps, "calls": len(ok), "bad": [r["status"] + ": " + str(r.get("reply_preview"))[:200] for r in records if r.get("status") not in ("ok", "interrupted", "cut")],
                "model": first.get("model"), "ttft_ms": first.get("ttft_ms"), "ttfts": [round(r["ttft_ms"]) for r in ok], "input_tokens": first.get("input_tokens"),
                "new_tokens": sum(r["input_tokens"] - r["cached_input_tokens"] for r in ok), "thinking_tokens": sum(r["thinking_tokens"] for r in ok),
                "output_tokens": sum(r["output_tokens"] for r in ok), "replies": [r["reply_preview"][:600] for r in ok]})
    await s.model.close()


def judge(case, row):
    """Whether the answer has every expected part, in this order; small print in any order."""
    if "expect" not in case:
        return row.get("hit", False)
    clean = lambda t: re.sub(r"[\s,*\u2011\u2013-]", "", t.lower())
    said, at = clean(row.get("said") or ""), 0
    if case["name"].startswith("print"):
        return all(clean(e) in said for e in case["expect"])
    for part in " ".join(case["expect"]).split():
        at = said.find(clean(part), at) + len(clean(part))
        if at < len(clean(part)):
            return False
    return True


async def run(folder, out, trees, rounds, history, only):
    cases = [c for c in json.loads((folder / "cases.json").read_text()) if not only or c["name"] in only]
    out.mkdir(parents=True, exist_ok=True)
    file, names, slow = out / "results.jsonl", list(trees), 0
    done = {(r["round"], r["case"], r["variant"]) for r in map(json.loads, file.read_text().splitlines())} if file.exists() else set()

    async def ask(p, case, prime=False):
        p.stdin.write((json.dumps([case, prime]) + "\n").encode())
        await p.stdin.drain()
        while line := await asyncio.wait_for(p.stdout.readline(), CASE_S + 60):
            if line.startswith(b"@@"):
                return json.loads(line[2:])
        raise RuntimeError("the worker ended")
    for rnd in rounds:
        order = cases[:]
        random.Random(rnd).shuffle(order)
        for b in range(0, len(order), BLOCK):
            block = order[b:b + BLOCK]
            todo = [v for v in names if any((rnd, c["name"], v) not in done for c in block)]
            procs = {}
            try:
                for v in todo:
                    log = open(out / f"{v}.log", "ab")
                    procs[v] = await asyncio.create_subprocess_exec(sys.executable, __file__, "worker", str(trees[v]), str(folder), str(out / "state" / f"{v}{os.getpid()}-{rnd}-{b}"), str(history),
                                                                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=log, limit=1 << 24)
                other = next((c for c in cases if c not in block), block[-1])
                for v in todo:
                    await ask(procs[v], other, True)
                for i, c in enumerate(block):
                    turn = (b + i + rnd) % len(names)
                    for v in names[turn:] + names[:turn]:
                        if (rnd, c["name"], v) in done or v not in procs:
                            continue
                        row = {"round": rnd, "case": c["name"], "kind": c["kind"], "display": c["display"], "variant": v, "at": time.time(), "depth": i, "history": history, **await ask(procs[v], c)}
                        if row["bad"] or row["ttft_ms"] is None:
                            raise RuntimeError(f"{c['name']} {v}: {row['bad'] or 'no answer'}")
                        row["hit"] = judge(c, row)
                        with open(file, "a") as f:
                            f.write(json.dumps(row) + "\n")
                        print(f"RESULT {rnd} {v} {c['name']:9s} {'ok  ' if row['hit'] else 'MISS'} ttft={row['ttft_ms']:.0f} total={row['total_ms']:.0f} calls={row['calls']} in={row['input_tokens']} new={row['new_tokens']} "
                              f"think={row['thinking_tokens']} {'+'.join(row['steps'])[:80]} {'' if row['hit'] else (row.get('said') or [row.get('dx'), row.get('dy')])}"[:330], flush=True)
                        slow = slow + 1 if row["ttft_ms"] > SLOW_MS else 0
                        if slow >= 3:
                            raise RuntimeError("three first tokens in a row were slow")
            except (RuntimeError, TimeoutError) as e:
                print("PAUSED:", type(e).__name__, e, flush=True)
                return 3
            finally:
                for p in procs.values():
                    p.stdin.close()
                await asyncio.gather(*(p.wait() for p in procs.values()))
    print("DONE", flush=True)
    return 0


def report(out, kinds):
    rows = [json.loads(line) for line in (out / "results.jsonl").read_text().splitlines()]
    rows = [r for r in rows if not kinds or r["kind"] in kinds]
    names = sorted({r["variant"] for r in rows})
    q = lambda v, p: statistics.quantiles(v, n=100, method="inclusive")[p - 1] if len(v) > 1 else v[0]
    spread = lambda v: f"{q(v, 50):.0f} ({q(v, 25):.0f}-{q(v, 75):.0f})"
    print("models", {r["model"] for r in rows}, "runs", len(rows))
    for kind in [None, *dict.fromkeys(r["kind"] for r in rows)]:
        print("ALL" if kind is None else kind)
        for v in names:
            x = [r for r in rows if r["variant"] == v and kind in (None, r["kind"])]
            print(f"  {v} n={len(x)} right {sum(r['hit'] for r in x)}; first token {spread([r['ttft_ms'] for r in x])}; to the click or answer {spread([r['total_ms'] for r in x])}, mean {statistics.mean(r['total_ms'] for r in x):.0f}; "
                  f"calls {statistics.mean(r['calls'] for r in x):.2f}; pieces {sum('screenshot+region' in r['steps'] for r in x)}, earlier {sum('screenshot+earlier' in r['steps'] for r in x)}; "
                  f"new tokens {spread([r['new_tokens'] for r in x])}; input {spread([r['input_tokens'] for r in x])}; thinking {spread([r['thinking_tokens'] for r in x])}")
        for v in names[1:]:
            by = {}
            for r in rows:
                if kind in (None, r["kind"]):
                    by.setdefault(r["case"], {}).setdefault(r["variant"], []).append(r)
            both = [c for c, g in by.items() if names[0] in g and v in g]
            for what, total, get in (("first token", statistics.median, "ttft_ms"), ("to the click or answer", statistics.median, "total_ms"), ("right", sum, "hit")):
                diff = lambda pick: total([r[get] for c in pick for r in by[c][v]]) - total([r[get] for c in pick for r in by[c][names[0]]])
                random.seed(0)
                boot = sorted(diff(random.choices(both, k=len(both))) for _ in range(1000))
                print(f"    {v} - {names[0]} {what}: {diff(both):+.0f} (95% {boot[25]:+.0f} to {boot[974]:+.0f})")
    print("wrong:")
    for r in sorted(rows, key=lambda r: (r["case"], r["round"], r["variant"])):
        if not r["hit"]:
            print(f"  {r['case']}/{r['round']} {r['variant']} {'+'.join(r['steps'])[:60]}: {(r.get('said') or [r.get('dx'), r.get('dy')])}"[:260])


if __name__ == "__main__":
    what, *args = sys.argv[1:]
    if what == "worker":
        asyncio.run(worker(Path(args[0]), Path(args[1]), Path(args[2]), int(args[3])))
    elif what == "report":
        report(Path(args[0]), args[1:])
    else:
        history = int(args.pop(args.index("--history") + 1)) if "--history" in args else 0
        args = [a for a in args if a != "--history"]
        trees = dict(a.split("=", 1) for a in args if "=" in a)
        screens, out, rounds, *only = [a for a in args if "=" not in a]
        sys.exit(asyncio.run(run(Path(screens).resolve(), Path(out).resolve(), {k: Path(v).resolve() for k, v in trees.items()}, [int(r) for r in rounds.split(",")], history, only)))
