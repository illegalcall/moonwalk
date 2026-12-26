"""What a server does when it starts, for whoever else uses this Mac: the token, the rights of its files, the logs."""
import asyncio
import os
import subprocess
import sys
from pathlib import Path

import pytest
from aiohttp.test_utils import TestClient, TestServer

import providers
import server
import voice_models

ROOT = Path(__file__).parent.parent


@pytest.fixture
def start(monkeypatch):
    """Starts the server as `python server.py` does, without serving. Returns its app."""
    monkeypatch.setenv("MOONWALK_MODEL", "scripted")
    monkeypatch.setenv("MOONWALK_TOKEN", "")
    apps, mask = [], os.umask(0o022)
    monkeypatch.setattr(server.web, "run_app", lambda app, **_: apps.append(app))
    yield lambda: server.run() or apps[-1]
    os.umask(mask)


@pytest.mark.parametrize("given", [None, "", "mine"])
def test_a_server_always_has_a_token(monkeypatch, capsys, start, given):
    if given is None:
        monkeypatch.delenv("MOONWALK_TOKEN")
    elif given:
        monkeypatch.setenv("MOONWALK_TOKEN", given)
    app = start()
    token, out = os.environ["MOONWALK_TOKEN"], capsys.readouterr().out
    assert token == given and token not in out if given else len(token) >= 32 and f"MOONWALK_TOKEN={token}\n" in out

    async def statuses():
        async with TestClient(TestServer(app)) as c:
            return [(await c.get("/telemetry/summary", headers=h)).status for h in ({}, {"X-Moonwalk-Token": token})]
    assert asyncio.run(statuses()) == [403, 200]


def test_only_the_user_can_read_what_the_server_writes(monkeypatch, tmp_path, start):
    home = tmp_path / "home"
    monkeypatch.setattr(voice_models, "HOME", home)
    monkeypatch.setattr(voice_models, "LANGUAGES", home / "voice-languages")
    monkeypatch.setenv("MOONWALK_PROVIDERS_FILE", str(home / "providers.json"))
    start()
    voice_models.save_languages(["en"])
    providers.save_settings(id="x")
    assert {p.name: oct(p.stat().st_mode & 0o777) for p in [home, *home.iterdir()]} == {
        "home": "0o700", "voice-languages": "0o600", "providers.json": "0o600"}


def test_clearing_the_logs_empties_the_open_one_and_deletes_the_last(tmp_path):
    (tmp_path / "server.log.1").write_text("old words")
    code = "import server; print('old words', flush=True); server.clear_logs(); print('new', flush=True)"
    with open(tmp_path / "server.log", "w") as log:
        subprocess.run([sys.executable, "-c", code], cwd=ROOT / "server", env={**os.environ, "MOONWALK_HOME": str(tmp_path)},
                       stdout=log, stderr=log, check=True, timeout=60)
    assert (tmp_path / "server.log").read_text() == "new\n" and not (tmp_path / "server.log.1").exists()


def test_output_to_a_file_of_someone_else_is_not_cleared(tmp_path):
    code = "import server; print('kept', flush=True); server.clear_logs()"
    with open(tmp_path / "mine.txt", "w") as out:
        subprocess.run([sys.executable, "-c", code], cwd=ROOT / "server", env={**os.environ, "MOONWALK_HOME": str(tmp_path)},
                       stdout=out, check=True, timeout=60)
    assert (tmp_path / "mine.txt").read_text() == "kept\n"


def test_only_codesign_may_use_the_key_of_the_development_certificate(tmp_path):
    """Runs client/setup-dev-cert.sh with a stand-in for `security`, so no keychain is touched."""
    fake, calls = tmp_path / "security", tmp_path / "calls"
    fake.write_text(f'#!/bin/sh\necho "$@" >> {calls}\ncase $1 in find-identity) grep -q ^import {calls} && echo \'"Test Cert"\';; esac\nexit 0\n')
    fake.chmod(0o755)
    (tmp_path / "keychain").touch()
    subprocess.run([ROOT / "client/setup-dev-cert.sh"], check=True, timeout=60, capture_output=True, env={
        **os.environ, "PATH": f"{tmp_path}:{os.environ['PATH']}", "MOONWALK_KEYCHAIN": str(tmp_path / "keychain"), "MOONWALK_DEV_CERT_NAME": "Test Cert"})
    imported = next(line.split() for line in calls.read_text().splitlines() if line.startswith("import"))
    assert [b for a, b in zip(imported, imported[1:]) if a == "-T"] == ["/usr/bin/codesign"]
