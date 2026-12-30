"""Goes into a copy of the server for dev_app.py. The planner sees a drawn screen: every client message with content of the real screen
is replaced or dropped, every video frame too. Prints when a request came and when the first command for it went out."""
import asyncio, json, os, time


def install(g):
    import av, claude_cli, providers, voice_models
    from pathlib import Path

    async def no_key(name):
        return ""

    async def no_compact(*a, **k):
        pass
    providers.load_key, claude_cli.ClaudeCLI.compact, voice_models.SHARED = no_key, no_compact, Path("/nonexistent")
    S, folder = g["Session"], Path(os.environ["DEV_SCREENS"])
    cases = {c["name"]: c for c in json.loads((folder / "cases.json").read_text())}
    images, real_msg, real_send = {}, S.on_message, S.send

    def image(name):
        if name not in images:
            with av.open(str(folder / f"{name}.png")) as f:
                images[name] = next(f.decode(video=0)).reformat(format="yuv420p")
        return images[name]

    def small(name):
        i = image(name)
        f = min(1, 1440 / i.width, (3600 * 256 / i.width / i.height) ** .5)
        return i.reformat(width=int(i.width * f) // 16 * 16, height=int(i.height * f) // 16 * 16, format="yuv420p")

    def put(s):
        s.frames_seen += 1
        s.frame = g["Frame"](s.dev_small, time.monotonic(), s.frames_seen)
        s.recent.append(s.frame)

    def show(s, name):
        s.dev, s.dev_small, c = name, small(name), cases[name]
        w, h = c["screen"]
        d = {"id": 2, "name": "Display", "main": True, "x": 0, "y": 0, "width": w, "height": h, "scale": c["scale"], "active": True}
        settings = name.startswith("settings")
        app = "System Settings" if settings else "App"
        # The entries of the sidebar are buttons in the real app, see client/Tests/Fixtures/ax_snapshot_system_settings.json.
        elements = [{**e, "role": "AXButton"} if settings and e["role"] == "AXRow" else e for e in c["elements"]]
        real_msg(s, json.dumps({"type": "state_snapshot", "screen": d, "frontmost_app": app, "window_title": "", "window_frame": c["win"], "displays": [d],
                                "tabs": [], "installed_apps": ["App", "Slack", "Notes", "Google Chrome", "System Settings"]}))
        real_msg(s, json.dumps({"type": "ax.snapshot", "app": app, "window": "", "elements": elements}))
        put(s)

    def on_message(s, raw):
        if isinstance(raw, (bytes, bytearray)):
            return
        m = json.loads(raw)
        kind = m["type"]
        if not hasattr(s, "dev"):
            s.dev_t, s.dev_seen = None, set()
            show(s, "files0")
        if kind == "input.text.append":
            name, text = m["text"].split("|", 1)
            show(s, name)
            s.dev_t = time.monotonic()
            print("DEV request", json.dumps([name, text]), flush=True)
            return real_msg(s, json.dumps({"type": kind, "text": text}))
        if kind.startswith("plan.") or kind in ("computer.command.results", "computer.input.nack"):
            return real_msg(s, json.dumps({x: m[x] for x in ("type", "id", "plan_id", "ok", "reason", "error") if x in m}))
        if kind not in s.dev_seen:
            print("DEV dropped", kind, flush=True)
            s.dev_seen.add(kind)

    def send(s, m):
        r = real_send(s, m)
        if m.get("type") in ("computer.plan", "computer.commands") and getattr(s, "dev_t", None):
            ms, s.dev_t = round((time.monotonic() - s.dev_t) * 1000), None
            step = (m.get("steps") or m.get("commands"))[0]
            print("DEV first", json.dumps({"ms": ms, "step": {k: v for k, v in step.items() if k in ("action", "target", "x", "y", "keys", "dy", "dir", "name", "app")}}), flush=True)
            asyncio.get_running_loop().call_later(0.15, lambda: real_msg(s, json.dumps({"type": "user.takeover", "reason": "dev"})))
        elif m.get("type") == "agent.message" and getattr(s, "dev_t", None):
            print("DEV answered", json.dumps({"ms": round((time.monotonic() - s.dev_t) * 1000), "text": m.get("text")}), flush=True)
            s.dev_t = None
        return r

    async def consume(s, track):
        try:
            while True:
                await track.recv()
                if track.kind == "video" and hasattr(s, "dev"):
                    put(s)
        except g["MediaStreamError"]:
            pass

    async def still(s, look=False):
        await asyncio.sleep(0.03)
        return g["Frame"](image(s.dev), time.monotonic(), s.frames_seen, None)
    S.on_message, S.send, S.consume, S.still = on_message, send, consume, still
    print("DEV shim on", flush=True)
