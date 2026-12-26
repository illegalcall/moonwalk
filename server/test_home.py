"""Where a server keeps its files: the folder the app names, else a new temporary one."""
import os
import subprocess
import sys
from pathlib import Path

import pytest

WRITE = """
import types
import artifacts, claude_cli, home, memory, models, providers, server, telemetry, voice_models
server.Approvals().add("click|Mail|Archive")
artifacts.ArtifactStore().create("markdown", "Plan", "text")
memory.Memory()
telemetry.Telemetry()
providers.save_settings(id="claude-cli")
providers.LISTS.save("claude-cli", {})
voice_models.choose(voice_models.DEFAULT)
voice_models.save_languages(["en"])
planner = claude_cli.ClaudeCLI(types.SimpleNamespace(memory=None))
planner.system_prompt = lambda: ""
planner.save()
assert claude_cli.CLAUDE_CWD == str(home.HOME / "claude")
assert all(m.path.is_relative_to(home.HOME) for m in voice_models.CATALOG.values())
print(home.HOME)
"""
FILES = {"approvals.json", "Artifacts", "memory.db", "telemetry.db", "providers.json", "models.json", "voice-model",
         "voice-languages", "conversation.json"}


@pytest.mark.parametrize("named", [False, True], ids=["alone", "from the app"])
def test_files_go_to_the_folder_the_app_names_else_to_a_temporary_one(tmp_path, named):
    user, tmp = tmp_path / "user", tmp_path / "tmp"
    support = user / "Library/Application Support/moonwalk"
    support.mkdir(parents=True)
    tmp.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("MOONWALK_")}
    env |= {"HOME": str(user), "TMPDIR": str(tmp), "PYTHONDONTWRITEBYTECODE": "1"}
    if named:
        env["MOONWALK_HOME"] = str(support)
    r = subprocess.run([sys.executable, "-c", WRITE], cwd=Path(__file__).parent, env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    home = Path(r.stdout.splitlines()[-1])
    assert home == support if named else home.parent == tmp
    assert FILES <= set(os.listdir(home))
    assert named or not list((user / "Library").rglob("*.*")) and not os.listdir(support)
