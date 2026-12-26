"""Sends commands straight to a dry-run client to see what its guards decide on the real screen; nothing is executed.
usage: cd server && uv run python ../bench/guard_probe.py BENCH_DIR APP 'JSON command' ...   (APP is brought to the front)"""
import asyncio, json, os, subprocess, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../server"))
from aiohttp import web
import server

W, APP, COMMANDS = sys.argv[1], sys.argv[2], [json.loads(c) for c in sys.argv[3:]]
CLIENT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../client/.build/debug/moonwalk")


class Quiet:
    def __init__(self, s): pass
    def start(self): pass
    async def on_text(self, t): pass
    async def close(self): pass


async def main():
    app = server.make_app(Quiet)
    runner = web.AppRunner(app)
    await runner.setup()
    await web.TCPSite(runner, "127.0.0.1", 8799).start()
    subprocess.run(["open", "-a", APP]); await asyncio.sleep(2)
    p = subprocess.Popen([CLIENT, "--server", "http://127.0.0.1:8799/session", "--allow-apps", "TextEdit,Calculator,Safari,Finder,Notes",
                          "--test-scope", W], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)  # no --live: dry-run
    try:
        for _ in range(100):
            await asyncio.sleep(0.1)
            s = next(iter(app[server.SESSIONS]), None)
            if s and s.ax_version: break
        await asyncio.sleep(2)
        print(f"app reported: {s.ax_app!r} window: {s.ax_window!r}")
        print("elements told to the planner:", [(e["id"], e["role"], e["name"][:40]) for e in list(s.ax.values())[:25]], f"({len(s.ax)})")
        for c in COMMANDS:
            r = await s.run_command(c, None)
            print(f"{json.dumps(c):95} -> {'WOULD RUN' if r.get('reason') == 'dry_run' else r.get('detail') or r.get('reason') or r.get('error')}")
    finally:
        p.terminate(); p.wait()
        await runner.cleanup()

asyncio.run(main())
