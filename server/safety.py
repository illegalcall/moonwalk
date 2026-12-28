"""Which commands wait for the user's approval, and the ones they chose to always allow."""
import json
import os
import re
import time
from urllib.parse import urlsplit

from home import HOME

APPROVALS_PATH = str(HOME / "approvals.json")
RISKY_WORDS = ("send", "submit", "delete", "remove", "purchase", "buy", "pay", "checkout")
RISKY_TEXT = re.compile(rf"\b({'|'.join(RISKY_WORDS)})\b", re.I)


# URL schemes that only show something. Others can call, message or run something, so they wait for the approval.
SHOW_SCHEMES = ("http", "https", "file", "maps", "x-apple.systempreferences")


def needs_review(cmd, elements=None):
    """`elements` maps AX ids to elements, for commands that carry a target."""
    target = cmd.get("target")
    if cmd["action"] == "click" and isinstance(target, dict):
        # The client matches part of a name (protocol.md v1), so check every known element the target can reach,
        # and a fragment such as "sen" that can reach an element not seen yet.
        name, role = str(target.get("name") or "").lower(), str(target.get("role") or "").lower()
        names = [name] + [str(e.get("name") or "") for e in (elements or {}).values()
                          if (not role or str(e.get("role") or "").lower() == role)
                          and name in str(e.get("name") or "").lower()]
        return any(RISKY_TEXT.search(n) for n in names) or (len(name) >= 3 and any(name in w for w in RISKY_WORDS))
    if cmd["action"] == "click" and target is not None:
        return bool(RISKY_TEXT.search(str((elements or {}).get(target, {}).get("name", ""))))
    if cmd["action"] == "type":
        return bool(RISKY_TEXT.search(cmd.get("text", "")))
    if cmd["action"] == "key":
        keys = {k.lower() for k in cmd.get("keys", [])}
        # Same aliases the client accepts.
        cmd_keys = keys & {"cmd", "command"}
        # cmd+s, cmd+w, cmd+q save, close and quit.
        return (bool(cmd_keys or keys & {"ctrl", "control"})
                and bool(keys & {"return", "enter", "delete", "backspace", "forwarddelete"})
                or bool(cmd_keys and keys & {"s", "w", "q"}))
    if cmd["action"] == "shortcut":
        return cmd.get("name") in ("save", "close_tab")
    if cmd["action"] == "open_url":
        return urlsplit(str(cmd.get("url", ""))).scheme.lower() not in SHOW_SCHEMES
    return False


def review_rule(cmd, elements=None):
    """The kind of held action "always allow" approves, such as "shortcut:close_tab", "key:cmd+w", "click:send",
    "type:delete" or "drop:files", or None when the action is not one needs_review holds."""
    a = cmd.get("action")
    if a == "open_url":
        scheme = urlsplit(str(cmd.get("url", ""))).scheme.lower()
        return None if scheme in SHOW_SCHEMES else f"open:{scheme}"
    if a == "shortcut":
        return f"shortcut:{cmd.get('name')}"
    if a == "key":
        alias = {"command": "cmd", "control": "ctrl", "option": "alt", "opt": "alt"}
        keys = [alias.get(k.lower(), k.lower()) for k in cmd.get("keys", [])]
        order = ["cmd", "ctrl", "alt", "shift"]
        keys = sorted(keys, key=lambda k: order.index(k) if k in order else len(order))
        return "key:" + "+".join(keys)
    if a == "drag" and cmd.get("files"):
        return "drop:files"
    if a == "type":
        m = RISKY_TEXT.search(cmd.get("text", ""))
        return f"type:{m[1].lower()}" if m else None
    if a == "click":
        t = cmd.get("target")
        name = t.get("name") if isinstance(t, dict) else (elements or {}).get(t, {}).get("name") if t else None
        m = RISKY_TEXT.search(str(name or ""))
        return f"click:{m[1].lower()}" if m else None
    return None


class Approvals:
    """Held actions the user chose to always allow, in MOONWALK_APPROVALS (0600). `rules` maps a review_rule() string
    to {"rule", "label", "app", "created_at"}. A file that cannot be read or written leaves the rules for this run only."""

    def __init__(self, path=None):
        self.path = path or os.environ.get("MOONWALK_APPROVALS") or APPROVALS_PATH
        self.rules = {}
        try:
            with open(self.path) as f:
                saved = json.load(f).get("rules", [])
        except (OSError, ValueError, AttributeError):
            saved = []
        for r in saved if isinstance(saved, list) else []:
            item = {"rule": r} if isinstance(r, str) else r  # rule strings are the first file format
            if isinstance(item, dict) and isinstance(item.get("rule"), str):
                self.rules[item["rule"]] = {"rule": item["rule"], "label": str(item.get("label") or item["rule"]),
                                            "app": item.get("app") or None, "created_at": item.get("created_at") or 0.0}

    def items(self):
        return sorted(self.rules.values(), key=lambda r: (r["created_at"], r["rule"]))

    def _save(self):
        try:
            os.makedirs(os.path.dirname(self.path) or ".", mode=0o700, exist_ok=True)
            tmp = self.path + ".tmp"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump({"rules": self.items()}, f, indent=1)
            os.replace(tmp, self.path)
        except OSError as e:
            print(f"warning: could not save approvals to {self.path}: {e}", flush=True)

    def add(self, rule, label="", app=None):
        """Saves rule with how the held action was described ("Close tab") and the app it was in."""
        if rule and rule not in self.rules:
            self.rules[rule] = {"rule": rule, "label": label[:1].upper() + label[1:] if label else rule,
                                "app": app or None, "created_at": time.time()}
            self._save()
