#!/usr/bin/env python3
"""Live check of the two-display requests against the running moonwalk.app.

Types each request into the app's composer, adds input marked by bench/poke in the middle, times every step from the
client log, and checks the result with the real window list (bench/winctl). It holds /tmp/mw/screen.lock, starts after
5 minutes without user input, and stops when bench/inputwatch sees input that is neither poke's nor moonwalk's. It
closes only the Chrome windows its requests opened and its own Scratch window.

    python3 bench/live_windows.py [--runs 3] [--only 1,2,3,4] [--log PATH] [--dry] [--replay LOG]

--dry checks the probes, the app, its log and the displays, and posts no input. --replay LOG prints the requests,
steps and endings parsed from a client log.
"""
import argparse
import glob
import json
import os
import re
import subprocess
import sys
import threading
import time

W = os.environ.get("MOONWALK_BENCH_DIR", "/tmp/mw")
LOCK = f"{W}/screen.lock"
# The app is built and run in the main checkout, also when this script runs from a worktree.
GIT = subprocess.run(["git", "-C", os.path.dirname(os.path.abspath(__file__)), "rev-parse", "--path-format=absolute",
                      "--git-common-dir"], capture_output=True, text=True).stdout.strip()
APP_BINARY = os.path.join(os.path.dirname(GIT), "client/dist/moonwalk.app/Contents/MacOS/moonwalk")
IDLE_S, TIMEOUT_S = 300, 150
ENDS = ("done", "takeover", "failed", "error", "unable", "stopped")
NEW_WINDOW = "Open another Chrome window on my laptop display"
SCENARIOS = {
    1: "Which windows are on the laptop, and which are on the monitor?",
    2: NEW_WINDOW,
    3: NEW_WINDOW,
    4: NEW_WINDOW,
}
ALIASES = {"google chrome": "chrome", "visual studio code": "code", "system settings": "settings"}


def sh(*args, check=False):
    r = subprocess.run(args, capture_output=True, text=True)
    if check and r.returncode:
        raise RuntimeError(f"{' '.join(args)}: {r.stdout.strip()} {r.stderr.strip()}")
    return r.stdout.strip()


def idle():
    out = sh("ioreg", "-c", "IOHIDSystem")
    m = re.search(r'"HIDIdleTime" = (\d+)', out)
    return int(m.group(1)) / 1e9 if m else 0


def poke(*args):
    sh(f"{W}/poke", *map(str, args), check=True)


def screen():
    return json.loads(sh(f"{W}/winctl", check=True))


class Watch:
    """inputwatch in the background: `user` is the first line it printed after starting, None while the user is away."""

    def __init__(self):
        self.p = subprocess.Popen([f"{W}/inputwatch"], stdout=subprocess.PIPE, text=True)
        first = self.p.stdout.readline().strip()
        if first != "watching":
            raise RuntimeError(f"inputwatch: {first}")
        self.user = None
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.p.stdout:
            self.user = self.user or line.strip()

    def stop(self):
        self.p.terminate()


class UserBack(Exception):
    pass


class Log:
    """New lines of the client log, each with the time it was read, and the messages in them."""

    def __init__(self, path):
        self.path, self.f = path, open(path, errors="replace")
        self.f.seek(0, os.SEEK_END)
        self.lines = []

    def poll(self):
        now = time.time()
        for line in self.f.readlines():
            self.lines.append((now, line.rstrip("\n")))

    def mark(self):
        self.poll()
        return len(self.lines)


def messages(lines):
    """(time, direction, message) for each JSON message logged as '[moonwalk] <- ' or '[moonwalk] -> '."""
    out = []
    for t, line in lines:
        for arrow in ("<-", "->"):
            prefix = f"[moonwalk] {arrow} "
            if line.startswith(prefix):
                try:
                    out.append((t, arrow, json.loads(line[len(prefix):])))
                except ValueError:
                    pass  # a long message the client logs cut short
    return out


def summarize(msgs, t0):
    """Steps with their times, switch_screen use, the ending phase and the answer."""
    steps, ends, answer, phases, first_plan = {}, [], None, [], None
    for t, arrow, m in msgs:
        kind = m.get("type")
        if kind == "computer.plan":
            first_plan = first_plan or t
            for st in m.get("steps", []):
                label = st.get("action", "") + "".join(f" {k}={st[k]}" for k in ("app", "display", "keys", "position", "name")
                                                       if k in st)
                steps[st.get("id")] = {"id": st.get("id"), "step": label, "sent": t, "end": None, "ok": None}
        elif kind in ("plan.step_result", "plan.check_failed", "computer.input.nack") and m.get("id") in steps:
            s = steps[m["id"]]
            if s["end"] is None:
                s["end"], s["ok"] = t, kind == "plan.step_result" and m.get("ok") is True
                s["detail"] = m.get("detail") or m.get("reason") or m.get("error")
        elif kind == "agent.status" and m.get("phase") in ENDS:
            phases.append((t, m.get("phase"), m.get("detail")))
        elif kind == "agent.message":
            answer = m.get("text")
    out = []
    for s in steps.values():
        out.append({**s, "sent_s": round(s["sent"] - t0, 2), "took_s": round(s["end"] - s["sent"], 2) if s["end"] else None})
    for s in out:
        del s["sent"], s["end"]
    return {"steps": out, "switched": any(s["step"].startswith("switch_screen") for s in out),
            "first_plan_s": round(first_plan - t0, 2) if first_plan else None,
            "ends": [(round(t - t0, 2), p, d) for t, p, d in phases], "answer": answer}


class Run:
    def __init__(self, pid, log, watch):
        self.pid, self.log, self.watch = pid, log, watch
        self.hotkey = composer_hotkey(log.path)

    def check_user(self):
        if self.watch.user:
            raise UserBack(self.watch.user)

    def wait(self, pred, timeout):
        end = time.time() + timeout
        while time.time() < end:
            self.check_user()
            self.log.poll()
            if pred():
                return True
            time.sleep(0.05)
        return False

    def composer_open(self):
        return re.search(r"AXText(Field|Area).*focused", sh(f"{W}/ui", str(self.pid))) is not None

    def say(self, text):
        """Types `text` into the composer: opens it with its hotkey (marked), then sends the keys to moonwalk only."""
        if not self.composer_open():
            poke("combo", self.hotkey)
            if not self.wait(self.composer_open, 3):
                raise RuntimeError("the composer did not open")
        sh(f"{W}/ui", str(self.pid), "type", text, check=True)

    def since(self, mark):
        return messages(self.log.lines[mark:])

    def ended(self, mark, phases=("done",)):
        return any(m.get("type") == "agent.status" and m.get("phase") in phases for _, _, m in self.since(mark))

    def stop_agent(self):
        sh(f"{W}/ui", str(self.pid), "press", "Stop")


def composer_hotkey(path):
    found = re.findall(r"composer hotkey (\S+)", open(path, errors="replace").read())
    return found[-1] if found else "cmd+shift+j"


def chrome_windows(s):
    return {w["id"]: w for w in s["windows"] if w["app"] == "Google Chrome"}


def laptop(s):
    return next((d["id"] for d in s["displays"] if d["builtin"]), None)


def norm(name):
    name = name.lower()
    return ALIASES.get(name, name)


def scenario(r, n, before):
    """Runs scenario n once and returns its result."""
    mark, t0 = r.log.mark(), time.time()
    scratch = None
    if n == 4:
        scratch = subprocess.Popen([f"{W}/Scratch.app/Contents/MacOS/Scratch", "300", "300"])
        r.wait(lambda: any(w["app"] == "Scratch" for w in screen()["windows"]), 5)
        mark, t0 = r.log.mark(), time.time()
    try:
        r.say(SCENARIOS[n])
        done_ok = True
        if n in (2, 4):
            r.wait(lambda: any(m.get("type") == "computer.plan" for _, _, m in r.since(mark)), TIMEOUT_S)
            if n == 2:
                poke("move", 6, 0)
                time.sleep(0.4)
                poke("scroll", 2)
                time.sleep(0.4)
                poke("key", "shift")
            else:
                w = next(w for w in screen()["windows"] if w["app"] == "Scratch")
                poke("click", int(w["x"] + w["w"] / 2), int(w["y"] + w["h"] / 2))
        if n == 3:
            r.wait(lambda: any(m.get("type") in ("plan.step_result", "plan.check_failed") for _, _, m in r.since(mark)), TIMEOUT_S)
            poke("key", "escape")
            r.wait(lambda: r.ended(mark, ENDS), 15)
            r.say("Okay, go on with it.")
        done_ok = r.wait(lambda: r.ended(mark), TIMEOUT_S)
        if not done_ok:
            r.stop_agent()
        r.wait(lambda: False, 1.5)  # the last window and log lines settle
    finally:
        if scratch:
            scratch.terminate()
    after = screen()
    result = summarize(r.since(mark), t0)
    result["total_s"] = round(time.time() - t0 - 1.5, 2)
    new = {i: w for i, w in chrome_windows(after).items() if i not in chrome_windows(before)}
    result["new_chrome_windows"] = [{"display": w["display"], "title": w["title"]} for w in new.values()]
    others = [w for w in after["windows"] if w["id"] not in {x["id"] for x in before["windows"]}
              and w["app"] not in ("Google Chrome", "Scratch", "moonwalk")]
    result["other_new_windows"] = [f'{w["app"]} "{w["title"]}"' for w in others]
    if n == 1:
        truth = {}
        for w in after["windows"]:
            if w["app"] not in ("moonwalk", "Scratch"):
                truth.setdefault(w["display"], []).append(w["app"])
        result["truth"] = {d: sorted(set(a)) for d, a in truth.items()}
        text = norm(result["answer"] or "")
        missing = sorted({a for apps in truth.values() for a in apps if norm(a) not in text})
        result["missing_apps"] = missing
        result["pass"] = done_ok and not result["switched"] and not missing
    else:
        result["pass"] = done_ok and len(new) == 1 and next(iter(new.values()))["display"] == laptop(after)
    for w in new.values():
        result.setdefault("closed", []).append(sh(f"{W}/winctl", "close", str(w["pid"]), *(str(int(w[k])) for k in "xywh")))
    return result


def wait_idle():
    while idle() < IDLE_S:
        time.sleep(5)


def app_pid():
    binary = os.path.realpath(APP_BINARY)
    pids = [int(pid) for pid, _, command in (line.strip().partition(" ") for line in sh("ps", "-axo", "pid=,command=").splitlines())
            if command.strip() == binary]
    if len(pids) != 1:
        raise RuntimeError(f"expected one moonwalk.app process, found {len(pids)}")
    return pids[0]


def default_log():
    logs = sorted(glob.glob(f"{W}/*client*.log"), key=os.path.getmtime)
    return logs[-1] if logs else None


def dry(log):
    problems = []
    for probe in ("poke", "inputwatch", "winctl", "ui", "Scratch.app/Contents/MacOS/Scratch"):
        if not os.access(f"{W}/{probe}", os.X_OK):
            problems.append(f"{probe} is not built: bench/build.sh")
    print(sh(f"{W}/inputwatch", "test"))
    try:
        Watch().stop()
        print("event tap: ok")
    except RuntimeError as e:
        problems.append(str(e))
    try:
        pid = app_pid()
        print("moonwalk.app pid", pid)
        print("app AX elements", len(sh(f"{W}/ui", str(pid)).splitlines()))
    except RuntimeError as e:
        problems.append(str(e))
    if not log or not os.path.exists(log):
        problems.append("no client log")
    else:
        text = open(log, errors="replace").read()
        print("client log", log, "connected" if "data channel events open" in text else "NOT connected",
              "composer hotkey", composer_hotkey(log))
    s = screen()
    print("displays", [(d["id"], "laptop" if d["builtin"] else "monitor", int(d["w"]), int(d["h"])) for d in s["displays"]])
    if laptop(s) is None or len(s["displays"]) < 2:
        problems.append("needs the laptop display and a monitor")
    print("Chrome windows", [(w["display"], w["title"][:30]) for w in chrome_windows(s).values()])
    print("user idle", int(idle()), "s; a run waits for", IDLE_S)
    for n, text in SCENARIOS.items():
        print(f"scenario {n}: {text}")
    print("problems:", problems or "none")
    return not problems


def replay(path):
    lines = [(0.0, line.rstrip("\n")) for line in open(path, errors="replace")]
    starts = [i for i, (_, line) in enumerate(lines) if '"type": "transcript.final"' in line or '"type":"input.text.append"' in line]
    for a, b in zip(starts, starts[1:] + [len(lines)]):
        msgs = messages(lines[a:b])
        said = next((m.get("text") for _, _, m in msgs if m.get("type") in ("transcript.final", "input.text.append")), "")
        s = summarize(msgs, 0.0)
        if s["steps"] or s["ends"]:
            print(json.dumps({"said": said, "steps": [(x["id"], x["step"], x["ok"]) for x in s["steps"]],
                              "switched": s["switched"], "ends": [e[1] for e in s["ends"]]}))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--runs", type=int, default=3)
    p.add_argument("--only", default="1,2,3,4")
    p.add_argument("--log", default=None)
    p.add_argument("--dry", action="store_true")
    p.add_argument("--replay")
    a = p.parse_args()
    if a.replay:
        return replay(a.replay)
    log = a.log or default_log()
    if a.dry:
        sys.exit(0 if dry(log) else 1)
    pid = app_pid()
    wait_idle()
    while True:
        try:
            os.mkdir(LOCK)
            break
        except FileExistsError:
            time.sleep(5)
    results = []
    watch = None
    try:
        with open(f"{LOCK}/owner", "w") as f:
            f.write(os.environ.get("AO_SESSION_ID", f"pid {os.getpid()}") + "\n")
        wait_idle()
        watch = Watch()
        r = Run(pid, Log(log), watch)
        for n in map(int, a.only.split(",")):
            for i in range(1, a.runs + 1):
                before = screen()
                res = {"scenario": n, "run": i, **scenario(r, n, before)}
                results.append(res)
                print(json.dumps(res), flush=True)
                r.wait(lambda: False, 3)
    except UserBack as e:
        print(f"stopped: the user is back ({e})", flush=True)
        sh(f"{W}/ui", str(pid), "press", "Stop")
    finally:
        if watch:
            watch.stop()
        os.remove(f"{LOCK}/owner")
        os.rmdir(LOCK)
        out = f"{W}/live-windows-{time.strftime('%Y%m%d-%H%M%S')}.json"
        with open(out, "w") as f:
            json.dump(results, f, indent=1)
        print("results in", out)


if __name__ == "__main__":
    main()
