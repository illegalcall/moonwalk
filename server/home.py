"""The folder this server keeps its files in. The app passes its own as MOONWALK_HOME; a server started without it gets a
new temporary one, so it never reads or writes the user's data."""
import os
import tempfile
from pathlib import Path

HOME = Path(os.environ.get("MOONWALK_HOME") or tempfile.mkdtemp(prefix="moonwalk-"))
