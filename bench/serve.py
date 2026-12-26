"""Runs server.py with every overlay.annotate message printed as `annotate: JSON`, for unseen.tsv's points= check.
Run from server/: uv run python ../bench/serve.py"""
import json, os, sys

sys.path.insert(0, os.getcwd())
import server  # noqa: E402

send = server.Session.send


def logged(self, msg):
    if msg.get("type") == "overlay.annotate":
        print("annotate: " + json.dumps(msg), flush=True)
    return send(self, msg)


server.Session.send = logged
server.run()
