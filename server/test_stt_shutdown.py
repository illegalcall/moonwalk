import asyncio
import os
import threading
from concurrent.futures import ThreadPoolExecutor

import numpy as np
import pytest

import server
import stt


def test_shutdown_closes_engine_after_decode(monkeypatch):
    started, release = threading.Event(), threading.Event()
    events = []
    class Engine:
        def decode(self, pcm, english=False):
            started.set()
            assert release.wait(2)
            events.append(('decode', threading.get_ident()))
            return ''
        def close(self):
            events.append(('close', threading.get_ident()))
    async def scenario():
        with ThreadPoolExecutor(max_workers=1) as executor:
            monkeypatch.setattr(stt, '_executor', executor)
            monkeypatch.setattr(stt, '_engine', Engine())
            decode = asyncio.get_running_loop().run_in_executor(executor, stt._decode, np.zeros(512, np.float32))
            try:
                assert await asyncio.to_thread(started.wait, 1)
                close = asyncio.create_task(stt.shutdown())
                await asyncio.sleep(0.01)
                assert not close.done()
            finally:
                release.set()
            await decode
            await close
            assert stt._engine is None
            await stt.shutdown()
    asyncio.run(scenario())
    assert [event[0] for event in events] == ['decode', 'close']
    assert events[0][1] == events[1][1]


def test_session_close_waits_for_final_writes(tmp_path):
    import memory
    import telemetry
    store = telemetry.Telemetry(str(tmp_path / 'telemetry.db'))
    session = server.Session(None, server.ScriptedModel, telemetry_store=store)
    session.memory = memory.Memory(str(tmp_path / 'memory.db'))
    async def scenario():
        started = asyncio.Event()
        async def pending():
            try:
                started.set()
                await asyncio.Future()
            finally:
                session.memory.note('shutdown note')
                store.begin_request(session.id, 'shutdown request')
        task = session.spawn(pending())
        await started.wait()
        await session.close()
        assert task.done()
        assert session.memory.notes()[0]['text'] == 'shutdown note'
        store.close()
    asyncio.run(scenario())
    reopened = telemetry.Telemetry(str(tmp_path / 'telemetry.db'))
    assert reopened.summary('all')['totals']['requests'] == 1
    reopened.close()
    session.memory.db.close()
    saved = memory.Memory(str(tmp_path / 'memory.db'))
    assert saved.notes()[0]['text'] == 'shutdown note'
    saved.db.close()


@pytest.mark.skipif(os.environ.get('MOONWALK_REAL_STT_SHUTDOWN') != '1', reason='set MOONWALK_REAL_STT_SHUTDOWN=1 to load the speech model')
def test_loaded_server_exits_cleanly_on_stdin_close(tmp_path):
    import socket
    import subprocess
    import sys
    import time
    import urllib.error
    import urllib.request
    from pathlib import Path

    source = Path(os.environ.get('MOONWALK_TEST_VOICE_MODEL', stt.voice_models.CATALOG['cohere-2-nano'].path))
    assert source.is_file(), source
    home = tmp_path / 'home'
    models = home / 'Models'
    models.mkdir(parents=True)
    (models / stt.voice_models.CATALOG['cohere-2-nano'].file).symlink_to(source)
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    env = {**os.environ, 'MOONWALK_MODEL': 'scripted', 'MOONWALK_STT': '1',
           'MOONWALK_STT_MODEL': 'cohere-2-nano', 'MOONWALK_HOME': str(home),
           'MOONWALK_MEMORY': str(home / 'memory.db'), 'MOONWALK_TELEMETRY': str(home / 'telemetry.db'),
           'MOONWALK_PROVIDERS_FILE': str(home / 'providers.json'), 'MOONWALK_ARTIFACTS': str(home / 'Artifacts'),
           'MOONWALK_APPROVALS': str(home / 'approvals.json'), 'MOONWALK_PORT': str(port),
           'TRANSCRIBE_BACKEND': 'metal', 'MOONWALK_TOKEN': 'shutdown-test', 'MOONWALK_EXIT_WITH_STDIN': '1', 'PYTHONDONTWRITEBYTECODE': '1'}
    log_path = tmp_path / 'server.log'
    with log_path.open('w') as log:
        process = subprocess.Popen([sys.executable, 'server.py'], cwd=Path(server.__file__).parent,
                                   env=env, stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 90
            request = urllib.request.Request(f'http://127.0.0.1:{port}/health', headers={'X-Moonwalk-Token': 'shutdown-test'})
            while True:
                assert process.poll() is None, log_path.read_text()
                try:
                    with urllib.request.urlopen(request, timeout=1) as response:
                        assert response.status == 200
                    break
                except (urllib.error.URLError, TimeoutError):
                    assert time.monotonic() < deadline, log_path.read_text()
                    time.sleep(0.1)
            assert 'voice model: Cohere Transcribe 2 Nano' in log_path.read_text().splitlines()
            process.stdin.close()
            assert process.wait(15) == 0, log_path.read_text()
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            if not process.stdin.closed:
                process.stdin.close()


def test_shutdown_cancels_load_before_it_can_create_an_engine(monkeypatch):
    started, release = threading.Event(), threading.Event()
    loaded = []
    def download(*args):
        started.set()
        assert release.wait(2)
    monkeypatch.setattr(stt.voice_models, 'download', download)
    monkeypatch.setattr(stt, '_load', lambda model: loaded.append(model))
    monkeypatch.setattr(stt, '_engine', None)
    async def scenario():
        task = asyncio.create_task(stt.load(object()))
        try:
            assert await asyncio.to_thread(started.wait, 1)
            await stt.shutdown()
            assert task.cancelled() and not stt._loads
        finally:
            release.set()
    asyncio.run(scenario())
    assert not loaded and stt._engine is None
