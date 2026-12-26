"""Live checks of the client's capabilities in Chrome, Safari and Finder, against a page and files of its own.

uv run python ../bench/caps.py [-k REGEX] [-n REPEATS] [--app chrome|safari|finder]   (from server/)

Runs the real client with --live, so it takes /tmp/mw/screen.lock, waits for 60 s without user input, and stops a task
when the user takes over. Chrome runs as a separate instance with a profile of its own. Results come from what the page
or the file system saw, not from the client's answer.
"""
import argparse, asyncio, json, os, re, shutil, signal, statistics, subprocess, sys, time
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "../server"))
from aiohttp import web
os.environ["MOONWALK_MEMORY"] = "off"  # not the user's
import server

W, PORT, PAGE_PORT = "/tmp/mw/caps", 48917, 48918
BASE = f"http://127.0.0.1:{PAGE_PORT}/caps/"
LOCK = "/tmp/mw/screen.lock"
APPS = {"chrome": "Google Chrome", "safari": "Safari", "finder": "Finder"}


def idle():
    out = subprocess.run("ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print $NF/1e9; exit}'", shell=True, capture_output=True, text=True)
    return float(out.stdout)


class NoModel:
    """The tests send the commands themselves."""
    def __init__(self, session): pass
    def start(self): pass
    async def close(self): pass
    async def on_text(self, text): pass


class Bench:
    def __init__(self, model=NoModel):
        self.events, self.app, self.page_app, self.chrome, self.client = [], server.make_app(model), web.Application(), None, None
        self.page_app.router.add_get("/caps/page", self.page)
        self.page_app.router.add_post("/caps/event", self.event)

    async def page(self, r):
        return web.Response(text=open(f"{HERE}/caps.html").read(), content_type="text/html",
                            headers={"Cache-Control": "no-store"})

    async def event(self, r):
        self.events.append({**json.loads(await r.text()), "t": time.monotonic()})
        return web.Response()

    @property
    def s(self):
        return next(iter(self.app[server.SESSIONS]), None)

    async def until(self, ok, s=3.0):
        end = time.monotonic() + s
        while time.monotonic() < end:
            if v := ok():
                return v
            await asyncio.sleep(0.01)
        return ok()

    def seen(self, kind, since=0.0, **want):
        return next((e for e in reversed(self.events) if e["t"] >= since and e["kind"] == kind and all(e.get(k) == v for k, v in want.items())), None)

    async def start(self, *flags):
        self.runner = web.AppRunner(self.app)
        await self.runner.setup()
        await web.TCPSite(self.runner, "127.0.0.1", PORT).start()
        self.page_runner = web.AppRunner(self.page_app)
        await self.page_runner.setup()
        await web.TCPSite(self.page_runner, "127.0.0.1", PAGE_PORT).start()
        self.log = open(f"{W}/client.log", "w")
        self.client = await asyncio.create_subprocess_exec(
            f"{HERE}/../client/.build/debug/moonwalk", "--live", "--server", f"http://127.0.0.1:{PORT}/session", *flags,
            stdin=asyncio.subprocess.PIPE, stdout=self.log, stderr=self.log)
        assert await self.until(lambda: self.s and self.s.ax_version and self.s.screen, 15), "the client did not connect"

    async def stop(self):
        if self.client and self.client.returncode is None:
            self.client.terminate()
            await self.client.wait()
        if self.chrome:
            self.chrome.terminate()
            self.chrome.wait()
        if hasattr(self, "page_runner"):
            await self.page_runner.cleanup()
        if hasattr(self, "runner"):
            await self.runner.cleanup()

    async def open(self, app, query=""):
        """Shows a fresh copy of the test page in `app` and waits until the server sees it in front."""
        t = time.monotonic()
        url = f"{BASE}page?{query}"
        if app == "chrome":
            args = ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", f"--user-data-dir={W}/chrome", "--no-first-run",
                    "--no-default-browser-check", "--force-renderer-accessibility", "--window-size=1200,900", url]
            if self.chrome is None:
                self.chrome = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            else:
                subprocess.run(args, capture_output=True, timeout=15)  # opens a tab in the running instance
        else:
            subprocess.run(["open", "-a", "Safari", url], check=True)
        assert await self.until(lambda: self.seen("show", t), 15), f"{app} did not load the page"
        ok = lambda: self.s.ax_app == APPS[app] and "mwcaps" in (self.s.ax_window or "") and any(e.get("name") == "Save draft" for e in self.s.ax.values())
        assert await self.until(ok, 10), f"front is {self.s.ax_app} {self.s.ax_window!r}, not the test page in {app}"
        await asyncio.sleep(0.3)

    async def cmd(self, **c):
        """`asked`: the instruction named this very command, as directed.py passes it."""
        assert not self.s.takeover.is_set(), "user takeover"
        t = time.monotonic()
        asked = c.pop("asked", False)
        r = await self.s.run_command(c, None, asked=asked)
        r["ms"], r["t0"] = (time.monotonic() - t) * 1000, t
        return r

    def element(self, name, role=None):
        return next(e for e in self.s.ax.values() if e.get("name") == name and (role is None or e["role"] == role))


def drop_file(name="mw drop.bin", size=64 * 1024):
    os.makedirs(f"{W}/files", exist_ok=True)
    data = os.urandom(size)
    open(f"{W}/files/{name}", "wb").write(data)
    s = 0
    for x in data:
        s = (s * 31 + x) & 0xFFFFFFFF
    return f"{W}/files/{name}", [name, size, s]


async def new_tab(b, app):
    await b.open(app)
    r = await b.cmd(action="shortcut", name="new_tab")
    e = await b.until(lambda: b.seen("visible", r["t0"], state="hidden"))
    return bool(r.get("ok") and e), e and (e["t"] - r["t0"]) * 1000, r


async def close_tab(b, app):
    await b.open(app)
    r = await b.cmd(action="shortcut", name="close_tab", asked=True)
    e = await b.until(lambda: b.seen("hide", r["t0"]))
    return bool(r.get("ok") and e), e and (e["t"] - r["t0"]) * 1000, r


async def reload(b, app):
    await b.open(app)
    r = await b.cmd(action="shortcut", name="reload")
    e = await b.until(lambda: b.seen("show", r["t0"], type="reload"))
    return bool(r.get("ok") and e), e and (e["t"] - r["t0"]) * 1000, r


async def back(b, app):
    await b.open(app)
    t = time.monotonic()
    await b.cmd(action="click", target={"role": "AXLink", "name": "Second page"})
    assert await b.until(lambda: b.seen("show", t, n="2"), 5), "the link did not open"
    await asyncio.sleep(0.5)
    r = await b.cmd(action="shortcut", name="back")
    e = await b.until(lambda: b.seen("show", r["t0"], n="1"))
    return bool(r.get("ok") and e), e and (e["t"] - r["t0"]) * 1000, r


async def copy(b, app):
    """The clipboard is put back afterwards; the check compares hashes so its content is never printed."""
    await b.open(app)
    saved = subprocess.run(["pbpaste"], capture_output=True).stdout
    try:
        await b.cmd(action="shortcut", name="select_all")
        r = await b.cmd(action="shortcut", name="copy")
        got = subprocess.run(["pbpaste"], capture_output=True, text=True).stdout
        return bool(r.get("ok") and "copy this sentence" in got), r["ms"], r
    finally:
        subprocess.run(["pbcopy"], input=saved)


async def find(b, app):
    await b.open(app)
    r = await b.cmd(action="find", text="lunar")
    return r.get("ok") is True and r.get("detail") == "4 matches", r["ms"], r


async def find_missing(b, app):
    await b.open(app)
    r = await b.cmd(action="find", text="zeppelin")
    return r.get("ok") is False and "not on this page" in r.get("error", ""), r["ms"], r


async def zoom(b, app):
    await b.open(app)
    shown = b.seen("show")
    x, y, w, h = b.element("Upload area")["frame"]
    r = await b.cmd(action="zoom", dir="in", x=x + w // 2, y=y + h // 2)
    await asyncio.sleep(0.5)
    z = [e for e in b.events if e["t"] >= r["t0"] and e["kind"] == "zoom"]
    r["initial_scale"] = shown and round(shown.get("scale", 0), 2)
    r["scales"] = [round(e["scale"], 2) for e in z]
    ok = bool(z) and 1.3 < z[-1]["scale"] < 1.7
    r2 = await b.cmd(action="zoom", dir="reset", x=x + w // 2, y=y + h // 2)
    await asyncio.sleep(0.5)
    last = b.seen("zoom", r2["t0"]) or b.seen("zoom")
    r["reset_scale"] = last and round(last["scale"], 2)
    return ok and bool(last) and last["scale"] == 1, r["ms"], r


async def drop(b, app, mode="armed", count=1):
    await b.open(app, f"mode={mode}")
    # Refused, a browser shows a text file in a tab; another type would become a download.
    files = [drop_file(f"mw drop {i}.{'txt' if mode == 'reject' else 'bin'}", 2000 if mode == "reject" else 65536) for i in range(count)]
    b.s.instruction = "drop " + ", ".join(f[1][0] for f in files)  # a file the user named is not held for review
    r = await b.cmd(action="drag", files=[f[0] for f in files], target={"name": "Upload area", "role": "AXButton"})
    e = await b.until(lambda: b.seen("drop", r["t0"]), 1.5)
    if mode == "reject":
        return not e and r.get("ok") is False, r["ms"], r
    return bool(r.get("ok") and e and sorted(map(list, e["files"])) == sorted(f[1] for f in files)), r["ms"], r


async def drop_three(b, app): return await drop(b, app, count=3)
async def drop_reject(b, app): return await drop(b, app, mode="reject")


async def covered(b, app):
    await b.open(app, "cover=1")
    r = await b.cmd(action="click", target={"name": "Hidden action", "role": "AXButton"}, hit_test=True)
    await asyncio.sleep(0.4)
    return r.get("detail") == "covered" and not b.seen("click", r["t0"]), r["ms"], r


async def uncovered(b, app):
    await b.open(app)
    r = await b.cmd(action="click", target={"name": "Save draft", "role": "AXButton"}, hit_test=True)
    e = await b.until(lambda: b.seen("click", r["t0"], name="Save draft"))
    return bool(r.get("ok") and e), e and (e["t"] - r["t0"]) * 1000, r


async def finder_window(path, bounds):
    """Shows `path`, a folder of this bench, in a Finder window of its own."""
    assert path.startswith(W + "/")
    await asyncio.to_thread(subprocess.run, ["open", path], check=True)
    await asyncio.sleep(1.5)
    await asyncio.to_thread(subprocess.run, ["osascript", "-e", f'''tell application "Finder"
        if POSIX path of (target of front Finder window as alias) starts with "{os.path.realpath(path)}" then
            set current view of front Finder window to icon view
            set bounds of front Finder window to {{{", ".join(map(str, bounds))}}}
        end if
    end tell'''], check=True, capture_output=True, timeout=15)
    await asyncio.sleep(0.2)


def owner(x, y):
    """App that owns the element at (x, y), from an AX hit test."""
    out = subprocess.run(["/tmp/mw/hit", str(x), str(y)], capture_output=True, text=True).stdout
    return re.search(r"-> (.*?) (?:AX\w+)?$", out.splitlines()[0])[1].strip()


USER_DIRS = [os.path.expanduser(d) for d in ("~", "~/Desktop", "~/Documents", "~/Downloads")] + ["/Applications"]


def strays(since):
    """Files of this bench that turned up in the user's folders since `since`."""
    return [f"{d}/{n}" for d in USER_DIRS for n in os.listdir(d)
            if re.match(r"mw(drag|move|target|inner| drop)", n) and os.stat(f"{d}/{n}").st_mtime >= since]


def front(app_name, pid=None):
    """Brings the app forward, so the user's Finder windows go behind it."""
    who = f"unix id is {pid}" if pid else f'name is "{app_name}"'
    subprocess.run(["osascript", "-e", f'tell application "System Events" to set frontmost of (first process whose {who}) to true'],
                   capture_output=True, timeout=10)
    time.sleep(0.5)


def close_finder_windows():
    subprocess.run(["osascript", "-e", f'''tell application "Finder"
        repeat with w in (get every Finder window)
            try
                if POSIX path of (target of w as alias) starts with "{os.path.realpath(W)}" then close w
            end try
        end repeat
    end tell'''], capture_output=True, timeout=15)


async def finder_item(b, name, bounds, window=None):
    """Centre of the icon of `name` in the front Finder window, once the server's elements show it inside `bounds`."""
    def inside(f):
        return bounds[0] <= f[0] and f[0] + f[2] <= bounds[2] and bounds[1] <= f[1] and f[1] + f[3] <= bounds[3]

    def look():
        if b.s.ax_app != "Finder" or (window and b.s.ax_window != window):
            return None
        hits = [e for e in b.s.ax.values() if e.get("name") == name and e["role"] != "AXRadioButton" and e["frame"][3] > 5 and inside(e["frame"])]
        return sorted(hits, key=lambda e: e["role"] != "AXImage")[0] if hits else None  # the icon, not the name label
    e = await b.until(look, 5)
    print(f"  finder item {name}: {e and (e['role'], e['frame'])}", flush=True)
    f = e and e["frame"]
    assert f, f"Finder does not show {name}: {[e.get('name') for e in b.s.ax.values()][:20]}"
    return f[0] + f[2] // 2, f[1] + f[3] // 2


async def finder_to_page(b, app):
    """Drags a file from a Finder window into the page beside it."""
    shutil.rmtree(f"{W}/files", ignore_errors=True)
    path, want = drop_file("mwdrag.bin")
    await b.open(app)
    x, y, w, h = b.element("Upload area")["frame"]
    try:
        box = (1350, 100, 1950, 560)
        await finder_window(f"{W}/files", box)
        fx, fy = await finder_item(b, "mwdrag.bin", box, window="files")
        front(APPS[app], b.chrome.pid if app == "chrome" else None)
        tx, ty = x + w // 2, y + h // 2
        if (owner(fx, fy), owner(tx, ty)) != ("Finder", APPS[app]):
            return False, None, {"error": f"not dragged: the points are in {owner(fx, fy)} and {owner(tx, ty)}"}
        r = await b.cmd(action="drag", x=fx, y=fy, to_x=tx, to_y=ty)
        e = await b.until(lambda: b.seen("drop", r["t0"]), 1.5)
        r["page"] = [(x["kind"], x.get("files"), x.get("state")) for x in b.events if x["t"] >= r["t0"]]
        return bool(r.get("ok") and e and e["files"] == [want] and os.path.exists(path)), r["ms"], r
    finally:
        close_finder_windows()


async def finder_to_folder(b, app):
    """Drags a file onto a folder in the same Finder window."""
    shutil.rmtree(f"{W}/files", ignore_errors=True)
    path, _ = drop_file("mwmove.bin")
    os.makedirs(f"{W}/files/mwtarget")
    try:
        box = (300, 100, 1100, 600)
        await finder_window(f"{W}/files", box)
        a, c = await finder_item(b, "mwmove.bin", box, window="files"), await finder_item(b, "mwtarget", box, window="files")
        await asyncio.sleep(0.3)
        if b.s.ax_window != "files" or owner(*a) != "Finder" or owner(*c) != "Finder":
            return False, None, {"error": f"not dragged: front window {b.s.ax_window}"}
        r = await b.cmd(action="drag", x=a[0], y=a[1], to_x=c[0], to_y=c[1])
        ok = await b.until(lambda: os.path.exists(f"{W}/files/mwtarget/mwmove.bin") and not os.path.exists(path), 2)
        return bool(r.get("ok") and ok), r["ms"], r
    finally:
        close_finder_windows()


async def finder_back(b, app):
    os.makedirs(f"{W}/files/mwinner", exist_ok=True)
    try:
        box = (300, 100, 1100, 600)
        await finder_window(f"{W}/files", box)
        x, y = await finder_item(b, "mwinner", box, window="files")
        await b.cmd(action="click", x=x, y=y, count=2)
        assert await b.until(lambda: b.s.ax_window == "mwinner", 3), f"window is {b.s.ax_window}"
        await asyncio.sleep(0.3)
        r = await b.cmd(action="shortcut", name="back")
        ok = await b.until(lambda: b.s.ax_window == "files", 2)
        r["window"] = b.s.ax_window
        return bool(r.get("ok") and ok), (time.monotonic() - r["t0"]) * 1000, r
    finally:
        close_finder_windows()


LAUNCH = {"chess": "Chess", "the dictionary app": "Dictionary", "Font Book.": "Font Book"}


async def launch(b, app):
    """Apps that were not running before, by the words a person says. Quits each again."""
    out, ms = [], []
    for spoken, name in LAUNCH.items():
        assert subprocess.run(["pgrep", "-x", name], capture_output=True).returncode, f"{name} is already running"
        r = await b.cmd(action="open_app", app=spoken)
        ok = r.get("ok") and await b.until(lambda: b.s.ax_app == name or b.s.frontmost_app == name, 3)
        out.append(bool(ok))
        ms.append(round(r["ms"]))
        subprocess.run(["pkill", "-x", name])
        await asyncio.sleep(0.7)
    return all(out), statistics.median(ms), {"each_ms": ms}


async def say(b, text, timeout=60):
    """Types `text` as the user would and waits for the server's task line."""
    calls0 = len(getattr(b.s.model, "calls", []))
    b.s.reply, t = None, time.monotonic()
    b.client.stdin.write((text + "\n").encode())
    await b.client.stdin.drain()
    assert await b.until(lambda: b.s.model_task and b.s.instructed_at >= t, 5), "the instruction did not arrive"
    await asyncio.wait({b.s.model_task}, timeout=timeout)
    first = next((d for d in b.s.dispatched if d >= t), None)
    calls = len(getattr(b.s.model, "calls", [])) - calls0
    return t, {"reply": (b.s.reply or {}).get("text"), "first_command_ms": first and round((first - t) * 1000),
               "local": b.s.reply is not None and calls == 0}


def spoken(text, kind, query="", **want):
    """A task that gives an instruction and passes when the page reports `kind`."""
    async def task(b, app):
        await b.open(app, query)
        await asyncio.sleep(0.5)
        t, r = await say(b, text.format(app=APPS[app], w=W))
        e = await b.until(lambda: b.seen(kind, t, **want), 3)
        r["t0"] = t
        return bool(e), e and (e["t"] - t) * 1000, r
    return task


async def say_find(b, app):
    await b.open(app)
    t, r = await say(b, "find lunar on this page")
    return "4 matches" in (r["reply"] or ""), (time.monotonic() - t) * 1000, r


async def say_drop(b, app):
    """The planner has to choose the file drop itself."""
    _, want = drop_file("moon photo.bin")
    await b.open(app)
    t, r = await say(b, f"Upload the moon photo, {W}/files/moon photo.bin, to the upload area on this page.")
    e = await b.until(lambda: b.seen("drop", t), 2)
    return bool(e and e["files"] == [want]), e and (e["t"] - t) * 1000, r


SAID = {"say_click": spoken("In {app}, click Save draft", "click", name="Save draft"),
        "say_new_tab": spoken("open a new tab", "visible", state="hidden"), "say_reload": spoken("reload the page", "show", type="reload"),
        "say_find": say_find, "say_link": spoken("click the Second page link", "show", n="2"),
        "say_plan": spoken("Press the button that stores a draft.", "click", name="Save draft"), "say_drop": say_drop}
FINDER = {"launch": launch, "finder_to_folder": finder_to_folder, "finder_back": finder_back}
TASKS = {f.__name__: f for f in (finder_to_page, new_tab, close_tab, reload, back, copy, find, find_missing, zoom, drop, drop_three, drop_reject, covered, uncovered)}


async def wait_idle(b):
    """The agent's own events reset the idle time too, so this is only for the start and after a takeover."""
    if b.s and not b.s.takeover.is_set():
        return
    while idle() < 60:
        await asyncio.sleep(3)
    if b.s and b.s.takeover.is_set():
        b.s.takeover.clear()
        b.client.stdin.write(b"resume\n")  # an instruction ends the client's takeover state; NoModel ignores it
        await b.client.stdin.drain()
        await asyncio.sleep(0.3)


async def run(args):
    os.makedirs(W, exist_ok=True)
    if args.said:
        from claude_cli import ClaudeCLI
    b = Bench(ClaudeCLI if args.said else NoModel)
    rows = []
    task = asyncio.current_task()
    for sig in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(sig, task.cancel)
    while True:
        try:
            os.mkdir(LOCK)
            open(f"{LOCK}/owner", "w").write(os.environ.get("AO_SESSION_ID", "caps.py") + "\n")
            break
        except FileExistsError:
            await asyncio.sleep(2)
    try:
        await wait_idle(b)
        await b.start()
        for app in args.app or list(APPS):
            for name, task in (FINDER if app == "finder" else SAID if args.said else TASKS).items():
                if not re.search(args.k, name):
                    continue
                for i in range(args.n):
                    for _ in range(4):  # a takeover is the user's, not a failure: run the task again
                        await wait_idle(b)
                        t0 = time.time()
                        try:
                            ok, ms, r = await task(b, app)
                        except AssertionError as e:
                            ok, ms, r = False, None, {"error": str(e)}
                        if found := strays(t0 - 1):
                            raise SystemExit(f"STOP: {name} left test files in the user's folders: {found}")
                        if not b.s.takeover.is_set():
                            break
                    rows.append((name, app, ok, ms))
                    info = {k: v for k, v in r.items() if k not in ("type", "id", "t0", "ms")}
                    print(f"{'PASS' if ok else 'FAIL'} {name} {app} {ms and round(ms)} ms {json.dumps(info)[:260]}", flush=True)
    finally:
        await b.stop()
        os.remove(f"{LOCK}/owner")
        os.rmdir(LOCK)
    print("\ntask app pass ms(p50) ms(max)")
    for key in dict.fromkeys((r[0], r[1]) for r in rows):
        v = [r for r in rows if (r[0], r[1]) == key]
        ms = [r[3] for r in v if r[2] and r[3]]
        print(*key, f"{sum(r[2] for r in v)}/{len(v)}", *(f"{f(ms):.0f}" for f in (statistics.median, max)) if ms else ("-", "-"))


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("-k", default=".")
    p.add_argument("-n", type=int, default=1)
    p.add_argument("--said", action="store_true", help="give instructions to the claude-cli planner instead of single commands")
    p.add_argument("--app", action="append", choices=list(APPS))
    asyncio.run(run(p.parse_args()))
