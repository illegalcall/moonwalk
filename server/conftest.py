import atexit
import os
import tempfile

_test_data = tempfile.TemporaryDirectory(prefix="moonwalk-pytest-")
atexit.register(_test_data.cleanup)
os.environ["MOONWALK_MEMORY"] = os.path.join(_test_data.name, "memory.db")
os.environ["MOONWALK_TELEMETRY"] = os.path.join(_test_data.name, "telemetry.db")
os.environ["MOONWALK_JUDGE"] = "0"  # it would start a claude process; test_judge.py turns it on
os.environ["MOONWALK_SHORT"] = "0"  # the same

import pytest


@pytest.fixture(autouse=True)
def no_priming(monkeypatch):
    """The fake-CLI tests script every reply; priming would take the first one. test_stream sets it where tested."""
    monkeypatch.setenv("MOONWALK_PRIME", "0")


@pytest.fixture(autouse=True)
def no_user_memory(monkeypatch):
    """Tests never open the user's own memory file."""
    import memory
    monkeypatch.setattr(memory, "PATH", "off")


@pytest.fixture(autouse=True)
def no_user_telemetry(monkeypatch):
    """Tests never open or write to the user's own telemetry database."""
    import telemetry
    monkeypatch.setattr(telemetry, "PATH", ":memory:")


@pytest.fixture(autouse=True)
def no_user_choices(monkeypatch, tmp_path):
    """Tests never read or write the user's own provider, models and lists of models."""
    import claude_cli
    monkeypatch.setenv("MOONWALK_PROVIDERS_FILE", str(tmp_path / "conf" / "providers.json"))
    monkeypatch.setattr(claude_cli, "small_pictures", False)


@pytest.fixture(autouse=True)
def no_user_voice_models(monkeypatch, tmp_path):
    """Tests do not see which voice models the user downloaded."""
    import voice_models
    monkeypatch.setattr(voice_models, "SHARED", tmp_path / "shared")


@pytest.fixture(autouse=True)
def no_user_approvals(monkeypatch, tmp_path):
    """Tests never read or write the user's own always-allow rules."""
    monkeypatch.setenv("MOONWALK_APPROVALS", str(tmp_path / "approvals.json"))


@pytest.fixture(autouse=True)
def no_user_conversation(monkeypatch, tmp_path):
    """Tests never resume or overwrite the user's own planner conversation. Warming and compacting in the background
    run only where test_conversation.py tests them."""
    import claude_cli
    monkeypatch.setattr(claude_cli, "CONVERSATION", str(tmp_path / "conversation.json"))
    monkeypatch.setattr(claude_cli, "CLAUDE_CWD", str(tmp_path / "claude"))
    monkeypatch.setattr(claude_cli, "WARM_S", 1e9)

    async def no_compaction(self):
        pass
    monkeypatch.setattr(claude_cli.ClaudeCLI, "compact", no_compaction)
