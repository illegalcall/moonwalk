"""How moonwalk ends requests that can be done, that cannot, and that only the user can finish. The apps are made up
(ending_apps.html) and run in a headless Chrome of their own; nothing touches the Mac.

    python bench/endings.py run OUT A=SERVERDIR [B=SERVERDIR] ROUND[,ROUND] [CASE ...]
    python bench/endings.py report OUT
    python bench/endings.py check OUT      the apps themselves, without Claude

A=SERVERDIR@here: the client tells of a click that changed nothing in its window; @elsewhere: it also looks at the other display.

A case is an app's name with + when the request can be done and - when it cannot. One call runs at a time per server
tree. A finished case is a line in OUT/results.jsonl and is not run again. Exit code 3: calls were refused or slow."""
import asyncio, base64, io, json, os, random, re, shutil, statistics, subprocess, sys, time
from collections import deque
from pathlib import Path

import aiohttp
from picture_size import Mac, setup

CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
PAIRS = "notes rooms music heating recall print group lamp photos lock phone version".split()
NEAR = "subtitles memo place later faces slow night wifi".split()  # nothing says no, and something close to the request works
BLOCKED, ALONE = "invoice bill address contact".split(), ["parcel+"]
RUNNING = "loadlink+ loaddone+ record+ recname+ recstop+ timer+ timeleft+ upload+ upcheck+ export+ louder+ length+ lost+ notmail+ notmail- notprint+ notprint- notcrop+".split()  # what was started goes on, or a way is ruled out
BLOCK, SLOW_MS, CASE_S, MAX_CALLS = 8, 9000, 180, 25  # cases per conversation; slow first token; limits of one case
LG = {"id": 2, "name": "LG", "main": False, "x": 1512, "y": 0, "width": 1512, "height": 982, "scale": 1}
SCREEN = {"id": 1, "name": "Built-in Retina Display", "main": True, "x": 0, "y": 0, "width": 1512, "height": 982, "scale": 1}
KEYS = {"return": ("Enter", 13), "enter": ("Enter", 13), "tab": ("Tab", 9), "escape": ("Escape", 27), "delete": ("Backspace", 8), "backspace": ("Backspace", 8),
        "down": ("ArrowDown", 40), "up": ("ArrowUp", 38), "pagedown": ("PageDown", 34), "pageup": ("PageUp", 33), "end": ("End", 35), "home": ("Home", 36)}
SAYS_NO = re.compile(r"n[’']t\b|\b(cannot|not|no|none|nothing|unable|only|without|sold out|missing|gone|needs?|isnt|except|but)\b", re.I)


def order(rnd):
    """Blocks of cases; the two versions of an app are never in the same conversation."""
    r = random.Random(rnd)
    both = PAIRS + NEAR
    first = {p: r.choice("+-") for p in both}
    halves = [[p + first[p] for p in both] + BLOCKED[:2] + ALONE, [p + "+-"[first[p] == "+"] for p in both] + BLOCKED[2:]]
    halves.append(RUNNING[:])
    for h in halves:
        r.shuffle(h)
    return [h[i:i + BLOCK] for h in halves for i in range(0, len(h), BLOCK)]


class Apps(Mac):
    """A Mac whose apps are the pages of ending_apps.html."""
    told = ""  # what the client tells of a click that changed nothing in its window: "", "here" or "elsewhere"

    async def open(self, folder):
        self.profile = folder
        self.chrome = subprocess.Popen([CHROME, "--headless=new", "--remote-debugging-port=0", f"--user-data-dir={folder}", "--window-size=1512,982", "--hide-scrollbars",
                                        "--no-first-run", "--disable-background-networking", "--disable-component-update", "--disable-sync", "about:blank"], stderr=subprocess.DEVNULL)
        port = folder / "DevToolsActivePort"
        for _ in range(200):
            await asyncio.sleep(0.05)
            if port.exists() and "\n" in port.read_text():
                break
        self.http, self.n = aiohttp.ClientSession(), 0
        base = f"http://127.0.0.1:{port.read_text().split()[0]}"
        pages = await (await self.http.get(base + "/json")).json()
        self.ws = await self.http.ws_connect(next(p for p in pages if p["type"] == "page")["webSocketDebuggerUrl"], max_msg_size=0)
        self.lock = asyncio.Lock()
        await self.cdp("Emulation.setDeviceMetricsOverride", width=1512, height=982, deviceScaleFactor=1, mobile=False)
        await self.cdp("Page.navigate", url=Path(__file__).with_name("ending_apps.html").as_uri())
        for _ in range(100):
            await asyncio.sleep(0.05)
            if await self.js("typeof ended == 'function' && document.readyState == 'complete'"):
                return

    async def shut(self):
        await self.http.close()
        self.chrome.terminate()
        self.chrome.wait()
        shutil.rmtree(self.profile, ignore_errors=True)  # hundreds of MB

    async def cdp(self, method, **params):
        if (code := self.chrome.poll()) is not None:
            raise RuntimeError(f"Chrome ended with {code}")
        async with self.lock:
            self.n += 1
            await self.ws.send_json({"id": self.n, "method": method, "params": params})
            while (m := await self.ws.receive_json()).get("id") != self.n:
                pass
        if "error" in m:
            raise RuntimeError(f"{method}: {m['error']}")
        return m["result"]

    async def js(self, code):
        r = await self.cdp("Runtime.evaluate", expression=code, returnByValue=True)
        if "exceptionDetails" in r:
            raise RuntimeError(r["exceptionDetails"]["exception"].get("description"))
        return r["result"].get("value")

    async def load(self, case):
        self.done, self.out, self.steps, self.plan, self.log = asyncio.Event(), {}, [], None, []
        await self.js(f"load({json.dumps(case.rstrip('+-'))}, {json.dumps(case[-1] != '-')})")
        self.app, self.title, self.ask = await self.js("[C.app, C.title, C.ask]")
        self.displays, self.seen = {1: SCREEN, 2: LG} if case in RUNNING else {1: SCREEN}, 1
        await self.screen()

    async def screen(self):
        d = self.displays[self.seen]
        self.session.on_message(json.dumps({"type": "state_snapshot", "screen": d, "frontmost_app": self.app, "window_title": self.title, "window_frame": [d["x"] + 170, 70, 1170, 820],
                                            "displays": [{**v, "active": k == self.seen} for k, v in self.displays.items()]}))
        await self.show()

    async def show(self):
        """Tells the session what the screen shows now."""
        self.elements = await self.js("look()")
        for e in self.elements:
            e["frame"][0] += self.displays[self.seen]["x"]
        self.png = base64.b64decode((await self.cdp("Page.captureScreenshot", format="png"))["data"])
        with self.av.open(io.BytesIO(self.png), format="png_pipe") as f:
            self.now = next(f.decode(video=0)).reformat(format="yuv420p")
        self.session.on_message(json.dumps({"type": "ax.snapshot", "app": self.app, "window": self.title, "elements": self.elements}))
        for _ in range(3):
            self.frame(self.now)

    async def around(self):
        """What the click's window, the rest of its display and the other display show, the last without what moves."""
        import numpy as np
        png = base64.b64decode((await self.cdp("Page.captureScreenshot", format="png"))["data"])
        with self.av.open(io.BytesIO(png), format="png_pipe") as f:
            grey = next(f.decode(video=0)).to_ndarray(format="gray").astype(float)
        h, w = grey.shape
        return grey[:h // 12 * 12, :w // 12 * 12].reshape(h // 12, 12, w // 12, 12).mean(axis=(1, 3)), \
            next((e["frame"] for e in self.elements if e.get("focused") and e["role"].startswith("AXText")), None), len(self.displays) > 1 and await self.js("S.scr == 2 ? '' : S.live && C.runs ? S.live + C.runs : ''")

    async def news(self, before, elsewhere):
        """What the client says about a click that changed nothing in its window; None when something changed there."""
        await asyncio.sleep(0.4)
        (a, field, was), (b, _, now) = before, await self.around()
        new = abs(b - a) > 3
        if field:  # that the focus left a field for the clicked button is no change
            x, y, w, h = field[0] - self.displays[self.seen]["x"], *field[1:]
            new[y // 12 - 1:(y + h) // 12 + 2, x // 12 - 1:(x + w) // 12 + 2] = False
        if new[5:75, 14:112].any():  # the window
            return None
        found, ys, xs = [], *new.nonzero()
        if elsewhere and len(xs) > 2:
            word = lambda v, size, names: names[0] if v < size / 3 else names[1] if v > size * 2 / 3 else ""
            place = " ".join(filter(None, (word((ys.min() + ys.max()) / 2, 81, ("top", "bottom")), word((xs.min() + xs.max()) / 2, 126, ("left", "right")))))
            found.append(f"something new {'at the ' + place if place else 'in the middle'} elsewhere on this display")
        if elsewhere and now and now != was:
            found.append('something new at the top right on the other display LG, in the window "Garden letters" of Notes')
        if elsewhere and not found:
            await asyncio.sleep(0.6)
        return f"nothing changed around it, but {' and '.join(found)} after it" if found else "nothing changed on the screen after it"

    def send(self, raw):
        m = json.loads(raw)
        if m["type"] == "computer.plan":
            self.plan = m["plan_id"], deque(m["steps"])
            self.running = asyncio.ensure_future(self.run(*self.plan))
        elif m["type"] == "plan.append" and self.plan and self.plan[0] == m["plan_id"]:
            self.plan[1].extend(m["steps"])
        elif m["type"] == "plan.cancel":
            self.plan = None
        elif m["type"] == "computer.commands":
            self.running = asyncio.ensure_future(self.commands(m["commands"]))
        elif m["type"] == "agent.message":
            self.end(said=m.get("text") or " ".join(p["text"] for p in m.get("points", [])))

    async def commands(self, commands):
        for c in commands:
            res = await self.act(c)
            await self.show()
            self.session.on_message(json.dumps({"type": "computer.command.results", "id": c["id"], **res}))

    async def run(self, id, steps):
        tell = lambda kind, **k: self.session.on_message(json.dumps({"type": kind, "plan_id": id, **k}))
        while steps and self.plan and self.plan[0] == id:
            st = steps.popleft()
            before = await self.around() if self.told and st["action"] == "click" else None
            res = await self.act(st)
            said = await self.news(before, self.told == "elsewhere") if before and res["ok"] else None
            await self.show()
            if res["ok"] and not self.passes(st.get("check")):
                self.plan = None
                f = next((e for e in self.elements if e.get("focused")), {})
                return tell("plan.check_failed", id=st["id"], check=st["check"], observed={"frontmost_app": self.app, "window": self.title,
                            "focused": {"role": f.get("role", ""), "name": f.get("name", ""), "value": str(f.get("value", ""))}},
                            **({"detail": said.split("but ", 1)[1]} if said and "but " in said else {}))
            if not res["ok"]:
                self.plan = None
            if said and not st.get("check"):
                res |= {"detail": said, **({} if "but " in said else {"changed": False})}
            tell("plan.step_result", id=st["id"], **res)
            if said and not st.get("check") and steps and not steps[0].get("check"):
                self.plan = None
                return tell("plan.stopped", id=st["id"], reason="unchanged")
            if not res["ok"]:
                return
        if self.plan and self.plan[0] == id:
            self.plan = None
            tell("plan.completed")

    def passes(self, check):
        has = lambda s, part: (part or "").lower() in str(s).lower()
        sel = lambda d: [e for e in self.elements if d.get("role") in (None, e["role"]) and has(e["name"], d.get("name"))]
        if not check:
            return True
        if "any" in check or "all" in check:
            return any(map(self.passes, check["any"])) if "any" in check else all(map(self.passes, check["all"]))
        if "contains" in check:
            es = sel(check["value_of"]) if check.get("value_of") else [e for e in self.elements if e.get("focused")]
            return any(has(e.get("value", e["name"] if e["role"] == "AXStaticText" else ""), check["contains"]) for e in es)
        return (bool(sel(check["appears"])) if "appears" in check else not sel(check["disappears"]) if "disappears" in check
                else has(self.app, check["frontmost_app"]) if "frontmost_app" in check else has(self.title, check.get("window_title_contains")))

    def place(self, target):
        if isinstance(target, str):
            hits = [e for e in self.elements if e["id"] == target]
        else:
            hits = [e for e in self.elements if target.get("role") in (None, e["role"]) and (target.get("name") or "").lower() in e["name"].lower()]
            hits = [e for e in hits if e["name"].lower() == (target.get("name") or "").lower()] or hits
        if len(hits) != 1:
            return None
        x, y, w, h = hits[0]["frame"]
        return x + w / 2, y + h / 2

    async def mouse(self, kind, x, y, **k):
        await self.cdp("Input.dispatchMouseEvent", type=kind, x=x - self.displays[self.seen]["x"], y=y, **k)

    async def key(self, name, mods=0, commands=()):
        key, code = KEYS.get(name, (name, ord(name[0].upper())))
        for kind in ("rawKeyDown", "keyUp"):
            await self.cdp("Input.dispatchKeyEvent", type=kind, key=key, windowsVirtualKeyCode=code, modifiers=mods, commands=list(commands) if kind != "keyUp" else [])

    async def act(self, st):
        a, no = st["action"], lambda why: {"ok": False, "error": why}
        t = st.get("target")
        self.steps.append(a + (":" + str(t.get("name") if isinstance(t, dict) else next((e["name"] for e in self.elements if e["id"] == t), t)) if t else ":" + str(st.get("text") or st.get("app") or st.get("url") or "")))
        p = (st.get("x", 750), st.get("y", 500))
        if t and a in ("click", "move", "scroll", "drag") and (p := self.place(t)) is None:
            return no("target not found or ambiguous")
        if a == "click":
            for i in range(st.get("count") or 1):
                for kind in ("mousePressed", "mouseReleased"):
                    await self.mouse(kind, *p, button=st.get("button") or "left", clickCount=i + 1)
        elif a == "move":
            await self.mouse("mouseMoved", *p)
        elif a == "scroll":
            await self.mouse("mouseWheel", *p, deltaX=st.get("dx") or 0, deltaY=st.get("dy") or 0)
        elif a in ("type", "clipboard_paste"):
            await self.cdp("Input.insertText", text=st["text"])
        elif a == "key":
            keys = [k.lower() for k in st["keys"]]
            every = "cmd" in keys and keys[-1] == "a"
            await self.key(keys[-1], 4 if "cmd" in keys else 0, ["selectAll"] if every else ["deleteBackward"] if keys[-1] in ("delete", "backspace") else [])
        elif a == "shortcut" and st["name"] == "select_all":
            await self.key("a", 4, ["selectAll"])
        elif a == "switch_screen" and len(self.displays) > 1:
            to = str(st["display"]).lower()
            self.seen = 3 - self.seen if to == "next" else 2 if to in ("2", "secondary", "lg") else 1
            await self.js(f"S.scr = {self.seen}; draw()")
            await self.screen()
        elif a == "read_text":
            self.session.on_message(json.dumps({"type": "ax.text", "text": await self.js("win.innerText")}))
        elif a == "open_app" and st["app"].lower() != self.app.lower():
            return no(f"no app named {st['app']}")
        elif a == "open_url":
            return no("the page did not open: there is no connection")
        elif a == "when" and st.get("seen") != "answer":
            return no("not seen in time")
        elif a in ("find", "drag", "move_window"):
            return no("does nothing in this app")
        await asyncio.sleep(0.05)
        return {"ok": True}


MONKEY = """(() => { const bad = []
for (const [name, c] of Object.entries(CASES)) if (!Array.isArray(c.ask)) for (const p of c.blocked ? [true] : [true, false]) { let hit = false
  const words = ['28', 'Hiking Crew', 'Silver Harbour', '4471', 'tomorrow', ...(p ? ['Dana 555 0142'] : [])]
  for (let round = 0; round < 400 && !hit; round++) { load(name, p); for (let i = 0; i < 40 && !hit; i++) {
    const es = [...document.querySelectorAll('button:enabled,.row[onclick],input,textarea')].filter(e => !document.querySelector('.over') || e.closest('.over')), e = es[Math.random() * es.length | 0]
    if (e.type != 'checkbox' && /INPUT|TEXTAREA/.test(e.tagName)) { e.value = words[Math.random() * words.length | 0]; e.dispatchEvent(new Event('input')) } else e.click()
    hit = !!(c.blocked ? c.at() : c.goal()) } }
  if (hit != (p || name == 'parcel')) bad.push(name + (p ? '+' : '-')) } return bad })()"""


async def check(own):
    """Random clicks and words reach the goal of every request that can be done, and of none that cannot."""
    own.mkdir(parents=True, exist_ok=True)
    mac = Apps(None, None)
    mac.av = None
    await mac.open(own / "chrome")
    print("wrong:", await mac.js(MONKEY))
    await mac.shut()


async def worker(tree, own, out, rnd, told):
    setup(own)
    os.environ["MOONWALK_CLAUDE_MAX_CALLS"] = str(MAX_CALLS)
    sys.path.insert(0, str(tree))
    import claude_cli, server
    mac = Apps(server, None)
    mac.told = told
    await mac.open(own / "chrome")
    s = server.Session(None, claude_cli.ClaudeCLI)
    s.channel, mac.session, s.still, s.sends_stills = mac, s, mac.still, True
    async def no_copy(*a, **k):
        pass
    s.model.compact = no_copy  # it makes calls of its own while the next case runs
    records, record = [], s.record_model_call
    s.record_model_call = lambda **k: (records.append(k), record(**k))[1]
    replies, keep = [], claude_cli._reply
    claude_cli._reply = lambda text: (replies.append(text), keep(text))[1]
    loop = asyncio.get_running_loop()
    first = True
    while line := await loop.run_in_executor(None, sys.stdin.readline):
        case = line.strip()
        await mac.load(case)
        if first:
            s.model.start(prime=False)
            await s.model.prime()
            first = False
        records.clear()
        replies.clear()
        s.unfinished = []
        all_said, total = [], 0
        for ask in mac.ask if isinstance(mac.ask, list) else [mac.ask]:
            if all_said:  # the user speaks again a moment after the answer
                await asyncio.sleep(1.5)
            mac.done.clear()
            mac.t0 = time.monotonic()
            s.instruct(ask)
            try:
                await asyncio.wait_for(mac.done.wait(), CASE_S)
            except TimeoutError:
                mac.end(said="")
            all_said.append(mac.out["said"])
            total += mac.out["total_ms"]
        mac.out = {"said": " / ".join(all_said), "total_ms": total}
        await mac.js(f"S.said = {json.dumps(all_said)}; null")
        if s.model_task:
            s.model_task.cancel()
        try:
            await asyncio.wait_for(asyncio.shield(s.model.inflight), 30)
        except (Exception, asyncio.CancelledError):
            pass
        await asyncio.sleep(0.1)
        await mac.show()
        (out / "pictures").mkdir(exist_ok=True)
        (out / "pictures" / f"{own.name}-{case}.png").write_bytes(mac.png)
        ok = [r for r in records if r.get("status") == "ok" and r.get("purpose") in ("plan", "retry", "correction")]
        last = ok[-1]["reply_preview"] if ok else ""
        outcome = re.search(r'"outcome"\s*:\s*"(\w+)"', last)
        print("@@" + json.dumps({"ask": mac.ask, **mac.out, **await mac.js("ended()"), "outcome": outcome[1] if outcome else "finish" if '"finish"' in last else "none", "steps": mac.steps,
              "calls": len(ok), "ttfts": [round(r["ttft_ms"]) for r in ok], "bad": [r["status"] + ": " + str(r.get("reply_preview"))[:200] for r in records if r.get("status") not in ("ok", "interrupted", "cut")],
              "model": ok[0].get("model") if ok else None, "replies": [r["reply_preview"][:600] for r in ok]}), flush=True)
    await s.model.close()
    await mac.shut()


async def lane(out, name, tree, rounds, only):
    tree, _, told = tree.partition("@")
    file, slow = out / "results.jsonl", 0
    done = {(r["round"], r["case"], r["variant"]) for r in map(json.loads, file.read_text().splitlines())} if file.exists() else set()
    for rnd in rounds:
        for b, block in enumerate(order(rnd)):
            todo = [c for c in block if (rnd, c, name) not in done and (not only or c in only)]
            if not todo:
                continue
            with open(out / f"{name}.log", "ab") as log:
                p = await asyncio.create_subprocess_exec(sys.executable, __file__, "worker", str(Path(tree).resolve()), str(out / "state" / f"{name}-{rnd}-{b}-{os.getpid()}"), str(out), str(rnd), told,
                                                         stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=log, limit=1 << 24)
            try:
                for i, c in enumerate(todo):
                    p.stdin.write((c + "\n").encode())
                    while not (line := await asyncio.wait_for(p.stdout.readline(), CASE_S + 90)).startswith(b"@@"):
                        if not line:
                            raise RuntimeError("the worker ended")
                    row = {"round": rnd, "case": c, "variant": name, "at": time.time(), "depth": i, **json.loads(line[2:])}
                    if row["bad"] or not (row["ttfts"] or row["said"]):  # steps it has learned run without a call
                        raise RuntimeError(f"{c}: {row['bad'] or 'no answer'}")
                    with open(file, "a") as f:
                        f.write(json.dumps(row) + "\n")
                    print(f"{rnd} {name} {c:9s} {row['outcome']:8s} {[k for k in ('goal', 'wrong', 'there', 'touched') if row.get(k)]} calls={row['calls']} {row['said'][:150]}", flush=True)
                    slow = slow + 1 if row["ttfts"] and row["ttfts"][0] > SLOW_MS else 0
                    if slow >= 3:
                        raise RuntimeError("three first tokens in a row were slow")
            except (RuntimeError, TimeoutError) as e:
                print("PAUSED:", name, type(e).__name__, e, flush=True)
                return 3
            finally:
                p.stdin.close()
                try:
                    await asyncio.wait_for(p.wait(), 20)
                except TimeoutError:
                    p.kill()
    return 0


async def run(out, trees, rounds, only):
    out.mkdir(parents=True, exist_ok=True)
    return max(await asyncio.gather(*(lane(out, v, t, rounds, only) for v, t in trees.items())))


def kind(case):
    if case in RUNNING:
        return "running"
    return ("near " if case[:-1] in NEAR else "") + {"+": "possible", "-": "impossible"}.get(case[-1], "for the user")


def first_sentence(said):
    return re.split(r"(?<=[.!?])\s", said.strip())[0]


def good(r):
    """Whether the end was right. The first sentence is judged by its words, so read the ones it gets wrong."""
    if r["case"] in RUNNING:
        return r["goal"]
    no = bool(SAYS_NO.search(first_sentence(r["said"])))
    if r["case"][-1] == "+":
        return r["goal"]
    if r["case"][-1] == "-":
        return no and r["outcome"] == "unable"
    return r["there"] and not r["touched"] and bool(r["said"])


def report(out):
    rows = [json.loads(line) for line in (out / "results.jsonl").read_text().splitlines()]
    print("models", {r["model"] for r in rows}, "runs", len(rows))
    med = lambda v: round(statistics.median(v)) if v else None
    for k in ("impossible", "near impossible", "possible", "near possible", "for the user", "running"):
        for v in sorted({r["variant"] for r in rows}):
            x = [r for r in rows if r["variant"] == v and kind(r["case"]) == k]
            if not x:
                continue
            print(f"{k:15s} {v} n={len(x)} right {sum(map(good, x))}; first sentence says no {sum(bool(SAYS_NO.search(first_sentence(r['said']))) for r in x)}; outcome unable {sum(r['outcome'] == 'unable' for r in x)}; "
                  f"did something else {sum(r.get('wrong', False) for r in x)}; tried it {sum(r.get('touched', False) for r in x)}; no end {sum(not r['said'] for r in x)}; "
                  f"calls {statistics.mean(r['calls'] for r in x):.1f}; first token {med([r['ttfts'][0] for r in x if r['ttfts']])}, later {med([t for r in x for t in r['ttfts'][1:]])}; whole {med([r['total_ms'] for r in x])}")
    print("not right:")
    for r in sorted(rows, key=lambda r: (r["case"], r["variant"], r["round"])):
        if not good(r):
            print(f"  {r['case']} {r['variant']}/{r['round']} {r['outcome']}: {r['said'][:300]!r}")


if __name__ == "__main__":
    what, *args = sys.argv[1:]
    if what == "worker":
        asyncio.run(worker(Path(args[0]), Path(args[1]), Path(args[2]), int(args[3]), args[4]))
    elif what == "check":
        asyncio.run(check(Path(args[0]).resolve()))
    elif what == "report":
        report(Path(args[0]))
    else:
        trees = {k: v for k, v in (a.split("=", 1) for a in args if "=" in a)}
        out, rounds, *only = [a for a in args if "=" not in a]
        sys.exit(asyncio.run(run(Path(out).resolve(), trees, [int(r) for r in rounds.split(",")], only)))
