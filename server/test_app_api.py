"""What the Mac app relies on: confirmation of held commands, the token, /health and exiting with the app."""
import asyncio
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

import pytest
from aiohttp import web

import server
from server import make_app
from test_server import Client


async def held(act, monkeypatch, timeout_s=5):
    """Run one risky instruction up to the hold, call act(client, id), return the safety.finished message."""
    monkeypatch.setattr(server, "SAFETY_HOLD_S", timeout_s)
    monkeypatch.setattr(server, "SAFETY_ALLOW", False)
    app = make_app(server.ScriptedModel)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    c = Client()
    try:
        await c.connect(f"http://127.0.0.1:{site._server.sockets[0].getsockname()[1]}/session")
        await c.expect("session.created")
        await c.expect("voice.models")
        await c.expect("voice.id")
        c.send(type="input.text.append", text="send it")
        await c.run_ok("move", "click")
        started = await c.expect("computer.safety.started")
        assert started["what"] == 'type "send it"'
        await asyncio.sleep(0.2)
        assert c.inbox.empty()
        act(c, started["id"])
        finished = await c.expect("computer.safety.finished")
        assert finished["id"] == started["id"]
        return finished
    finally:
        await c.pc.close()
        await runner.cleanup()


@pytest.mark.parametrize("act, allowed, reason", [
    (lambda c, i: c.send(type="computer.safety.decision", id=i, allowed=True), True, None),
    (lambda c, i: c.send(type="computer.safety.decision", id=i, allowed=False), False, "user"),
    (lambda c, i: c.send(type="computer.safety.decision", id=i, allowed="yes"), False, "user"),
    (lambda c, i: c.send(type="user.takeover"), False, "user_takeover"),
    (lambda c, i: c.send(type="input.text.append", text="something else"), False, "replaced"),
])
def test_confirmation(act, allowed, reason, monkeypatch):
    done = asyncio.run(held(act, monkeypatch))
    assert (done["allowed"], done.get("reason")) == (allowed, reason)


def test_confirmation_times_out_to_deny_and_ignores_other_ids(monkeypatch):
    other = lambda c, i: c.send(type="computer.safety.decision", id="c999", allowed=True)
    done = asyncio.run(held(other, monkeypatch, timeout_s=0.8))
    assert (done["allowed"], done["reason"]) == (False, "policy")


def test_token_health_and_exit_with_stdin():
    import socket
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    env = {**os.environ, "MOONWALK_MODEL": "scripted", "MOONWALK_PORT": str(port), "MOONWALK_TOKEN": "t0k",
           "MOONWALK_EXIT_WITH_STDIN": "1", "MOONWALK_STT": "0"}
    p = subprocess.Popen([sys.executable, "server.py"], env=env, stdin=subprocess.PIPE, cwd=os.path.dirname(server.__file__))

    def get(token):
        req = urllib.request.Request(f"http://127.0.0.1:{port}/health", headers={"X-Moonwalk-Token": token})
        return urllib.request.urlopen(req, timeout=2).status
    try:
        for _ in range(100):
            try:
                assert get("t0k") == 200
                break
            except urllib.error.URLError:
                time.sleep(0.1)
        with pytest.raises(urllib.error.HTTPError) as e:
            get("wrong")
        assert e.value.code == 403
        p.stdin.close()
        assert p.wait(5) == 0
    finally:
        p.kill()
