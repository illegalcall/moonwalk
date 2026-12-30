"""MEASURED: from a typed request to the first command that the server sends to the client, in the dev app, for two versions of the
server and two planner models. See README.md.

    python bench/latency/dev_app.py setup            # copies the two servers into $W/dev and adds dev_shim.py
    python bench/latency/dev_app.py ROUND [ROUND..]  # one session for each of the four variants in a round
    python bench/latency/dev_app.py clicks ROUND ..  # the same with only the two clicks that Claude plans
    python bench/latency/dev_app.py table

$W: work folder. $W/screens: from `python bench/picture_screens.py $W/screens`. $DEV_CLIENT: the client built with `swift build`."""
import json, os, re, signal, sqlite3, statistics as st, subprocess, sys, time
from pathlib import Path

HERE, W = Path(__file__).resolve().parent, Path(os.environ.get("W", "/tmp/mwdev"))
OUT, BEFORE = HERE / "dev_app.jsonl", "be20777"
VARIANTS = [("before", "opus"), ("after", "opus"), ("before", "sonnet"), ("after", "sonnet")]
WARM = ("files0", "Select willow-75.png.")  # the first request of a session, not in the table
QUICK = [("settings0", "open General"), ("settings0", "go to Focus"), ("mail0", "scroll down more"), ("mail0", "zoom in a bit"),
         ("mail0", "bring up Slack"), ("files0", "scroll to the end")]
ORDINARY = [("mail0", "Click the message from Dan."), ("chess0", "Click the black queen."), ("form0", "Click the Phone field."),
            ("mail0", "scroll down to the older messages"), ("files0", "scroll a little in this list")]


def setup():
    for version in ("before", "after"):
        to = W / "dev" / version
        to.mkdir(parents=True)
        if version == "before":
            tar = subprocess.run(["git", "archive", BEFORE, "server"], cwd=HERE.parents[1], stdout=subprocess.PIPE, check=True).stdout
            subprocess.run(["tar", "-x", "-C", str(to)], input=tar, check=True)
        else:
            subprocess.run(["cp", "-R", str(HERE.parents[1] / "server"), str(to / "server")], check=True)
        (to / "server/devshim.py").write_text((HERE / "dev_shim.py").read_text())
        main, start = to / "server/server.py", 'if __name__ == "__main__":\n'
        text = main.read_text()
        assert text.count(start) == 1
        main.write_text(text.replace(start, start + "    import devshim; devshim.install(globals())\n"))


def models_of(pid):
    """The --model of every claude process below pid."""
    rows = [line.split(None, 2) for line in subprocess.run(["ps", "-axo", "pid=,ppid=,command="], stdout=subprocess.PIPE, text=True).stdout.splitlines()]
    below, found = {str(pid)}, []
    while more := [r for r in rows if r[1] in below and r[0] not in below]:
        below |= {r[0] for r in more}
        found += [m[1] for r in more if (m := re.search(r"--model[ =](\S+)", r[2])) and "claude" in r[2]]
    return sorted(found)


def calls(home):
    """Calls to Claude so far, by purpose and model."""
    db = home / "telemetry.db"
    if not db.exists():
        return {}
    with sqlite3.connect(db) as c:
        return {f"{p} {m}": n for p, m, n in c.execute("select purpose, model, count(*) from model_calls group by 1, 2")}


def session(version, planner, rnd, requests):
    home, name = W / "dev" / f"home-{version}-{planner}", f"{version}-{planner}-{rnd}"
    log = home / "server.log"
    log.unlink(missing_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("MOONWALK_", "CLAUDE", "ANTHROPIC")) and k != "UV_PROJECT_ENVIRONMENT"}
    env.update(MOONWALK_DRY_RUN="1", MOONWALK_SUPPORT_DIR=str(home), MOONWALK_DEFAULTS="mwdev-speed", MOONWALK_CLAUDE_CWD=str(home / "claude"),
               MOONWALK_MODEL="claude-cli", MOONWALK_CLAUDE_MODEL=planner, DEV_SCREENS=str(W / "screens"))
    old, start = calls(home), time.monotonic()
    with open(W / "dev" / f"app-{name}.txt", "w") as out:
        app = subprocess.Popen([os.environ["DEV_CLIENT"], "--app", str(W / "dev" / version / "server")], stdin=subprocess.PIPE, stdout=out,
                               stderr=subprocess.STDOUT, env=env, text=True)
    print(name, "app pid", app.pid, flush=True)
    text = lambda: log.read_text(errors="replace") if log.exists() else ""
    answers = lambda: re.findall(r"^DEV (first|answered) (.*)$", text(), re.M)

    def until(ready, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if app.poll() is not None:
                raise SystemExit("the app ended")
            if r := ready():
                return r
            time.sleep(0.02)
    try:
        if not until(lambda: "DEV dropped" in text(), 90):
            raise SystemExit("no session")
        rows = []
        for case, request in [WARM] + requests[::1 if rnd % 2 else -1]:
            n = len(answers())
            app.stdin.write(f"{case}|{request}\n")
            app.stdin.flush()
            kind, body = until(lambda: answers()[n:], 25)[0] if until(lambda: answers()[n:], 25) else ("none", "{}")
            rows.append({"round": rnd, "version": version, "planner": planner, "screen": case, "request": request, "warm_up": request == WARM[1],
                         "result": kind, **json.loads(body), "load": round(os.getloadavg()[0], 1)})
            print(" ", request, kind, body, flush=True)
            time.sleep(1.2)
        used = {k: n - old.get(k, 0) for k, n in calls(home).items() if n > old.get(k, 0)}
        models = models_of(app.pid)
        with open(OUT, "a") as f:
            for r in rows:
                f.write(json.dumps({**r, "process_models": models}) + "\n")
            f.write(json.dumps({"round": rnd, "version": version, "planner": planner, "session": True, "at": time.strftime("%Y-%m-%d %H:%M %z"),
                                "seconds": round(time.monotonic() - start), "process_models": models, "claude_calls": used}) + "\n")
        print("  models", models, "calls", used, flush=True)
    finally:
        app.send_signal(signal.SIGTERM)
        try:
            app.wait(10)
        except subprocess.TimeoutExpired:
            print("still running", app.pid)


def table():
    rows = [json.loads(line) for line in open(OUT)]
    left_out = {r["round"] for r in rows if r.get("left_out")}
    print("| Request | " + " | ".join(f"{p.title()} {v}" for v, p in VARIANTS) + " |\n|---|" + "---|" * len(VARIANTS))

    def line(name, requests):
        cells = []
        for v, p in VARIANTS:
            ms = [r["ms"] for r in rows if r.get("request") in requests and (r["version"], r["planner"]) == (v, p) and r["result"] == "first" and r["round"] not in left_out]
            none = sum(r.get("request") in requests and (r["version"], r["planner"]) == (v, p) and r["result"] != "first" and r["round"] not in left_out for r in rows)
            cells.append((f"**{st.median(ms):.0f}** ({min(ms)} to {max(ms)}, n={len(ms)})" if ms else "no command") + (f", {none} without a command" if none else ""))
        print(f"| {name} | " + " | ".join(cells) + " |")
    for _, q in QUICK + ORDINARY:
        line(q, [q])
    line("the two clicks Claude plans, together", [q for _, q in ORDINARY[:2]])
    line("two free scrolls together", [q for _, q in ORDINARY[3:]])
    print("\nClaude calls:", sum(sum(r["claude_calls"].values()) for r in rows if r.get("session")))


if sys.argv[1] == "setup":
    setup()
elif sys.argv[1] == "table":
    table()
else:
    clicks = sys.argv[1] == "clicks"
    for n in map(int, sys.argv[1 + clicks:]):
        turn = n % len(VARIANTS)  # another variant first in each round
        for variant in VARIANTS[turn:] + VARIANTS[:turn]:
            session(*variant, n, ORDINARY[:2] if clicks else QUICK + ORDINARY)
