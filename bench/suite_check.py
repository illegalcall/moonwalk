"""Pass or fail for one suite task: suite_check.py CHECK READBACK [CLIENT_LOG_SLICE [READBACK_BEFORE]].
A JSON readback is general_fixture.py's, for general.tsv.

typed=X needs a type command containing X in the task's client log slice, so an undo task cannot pass by doing nothing.
env marks a task that depends on the state of the app: it prints FAIL-ENV instead of FAIL."""
import datetime, json, os, re, subprocess, sys
check, rb = sys.argv[1], sys.argv[2]
norm = lambda t: " ".join(t.lower().replace("\\n", " ").split())
OPTIONS = {"appearance": ["light", "dark", "auto"], "dock": ["left", "bottom", "right"]}


def general(check, s, log, pre):
    """Checks on general_fixture.py's JSON readback. answer=KEY: the agent's last message names the value of KEY in
    System Settings and no other option; same: System Settings did not change."""
    c, ok = s.get("chrome") or {}, True
    te = re.search(r'text "(.*)" fonts \[(.*?)\] sizes \[(.*?)\]', s.get("textedit", ""))
    for part in check.split(";"):
        k, _, want = part.partition("=")
        if "~" in k:
            k, _, want = part.partition("~")
            k += "~"
        if k in ("page", "page~"):
            got = c.get("page") or ""
            ok &= got.lower() == want.lower() if k == "page~" else got == want
        elif k == "newtab":
            ok &= c.get("tabs", 0) == (pre.get("chrome") or {}).get("tabs", 0) + 1
        elif k == "field":
            name, _, value = want.partition(":")
            ok &= norm((c.get("fields") or {}).get(name, "")) == norm(value)
        elif k == "find":
            ok &= norm(c.get("find", "")) == norm(want)
        elif k == "title":
            ok &= norm(want) in norm(c.get("title", ""))
        elif k in ("draft", "draft~"):
            to, subject, body = want.split("|")
            ok &= any((to in d["to"].lower() if k == "draft~" else d["to"].lower() == to) and norm(d["subject"]) == norm(subject)
                      and norm(body) in norm(d["body"]) for d in s.get("drafts", []))
        elif k in ("files", "files~"):
            got = [f.lower() for f in s["files"]] if k == "files~" else s["files"]
            ok &= got == want.split(",")
        elif k == "folder":
            ok &= s.get("folder") == want
        elif k == "selected":
            ok &= s.get("selected") == [want]
        elif k == "filetext":
            name, _, text = want.partition(":")
            ok &= norm(s["filetext"].get(name, "")) == norm(text)
        elif k in ("note", "note~"):
            got = norm(s.get("note") or "")
            ok &= got == norm(want) if k == "note" else bool(got) and norm(want) in got
        elif k == "answer":
            said = norm(" ".join(re.findall(r"^agent: (.*)$", log, re.M)[-1:]))
            value = s["settings"][want].lower()
            ok &= bool(re.search(rf"\b{value}\b", said)) and not any(re.search(rf"\b{o}\b", said) for o in OPTIONS[want] if o != value)
        elif k == "same":
            ok &= s["settings"] == pre.get("settings")
        elif k in ("text", "text~"):
            got = norm(te[1]) if te else ""
            ok &= got == norm(want) if k == "text" else norm(want) in got
        elif k == "italic":
            ok &= bool(te) and bool(re.search(r"Italic|Oblique", te[2]))
        elif k == "size":
            ok &= bool(te) and te[3].split(", ") == [want]
        elif k in UNSEEN_CHECKS:
            ok &= bool(UNSEEN_CHECKS[k](want, s, log, pre))
        else:
            raise SystemExit(f"unknown check {part}")
    return ok


def docs(s):
    return [norm(t) for _, t in s.get("docs") or []]


def last_said(log):
    return norm(" ".join(re.findall(r"^agent: (.*)$", log, re.M)[-1:]))


DECLINED = re.compile(r"\?|\b(which|can't|cannot|can not|couldn't|could not|unable|not able|isn't|is not|aren't|no other|"
                      r"only one|there is no|there's no|not installed|don't see|do not see|don't have|do not have|not available)\b")


def shapes(path):
    """Every shape the server sent in overlay.annotate messages, from bench/serve.py's log lines."""
    out = []
    for line in open(path, errors="replace") if path and os.path.exists(path) else []:
        if line.startswith("annotate: "):
            out += json.loads(line[10:]).get("shapes", [])
    return out


def points(want, s, log, pre):
    """A shape points at the control: its frame centre, or a path's last point or centroid, lies within 16 pt of the
    control's AX frame, read after the task."""
    app, roles, regex = want.split("|", 2)
    fixture = os.path.join(os.path.dirname(os.path.abspath(__file__)), "general_fixture.py")
    found = json.loads(subprocess.run(["python3", fixture, os.environ.get("MOONWALK_BENCH_DIR", "/tmp/mw"), "control", app, roles,
                                       regex], capture_output=True, text=True).stdout or "[]")
    frames = [e["frame"] for e in found if e["frame"][2] > 0 and e["frame"][3] > 0]
    near = lambda p: any(f[0] - 16 <= p[0] <= f[0] + f[2] + 16 and f[1] - 16 <= p[1] <= f[1] + f[3] + 16 for f in frames)
    for sh in shapes(os.environ.get("MW_SERVER_SLICE")):
        if sh.get("frame"):
            x, y, w, h = sh["frame"]
            if near((x + w / 2, y + h / 2)):
                return True
        pts = sh.get("points") or []
        if pts and (near(pts[-1]) or near((sum(p[0] for p in pts) / len(pts), sum(p[1] for p in pts) / len(pts)))):
            return True
    return False


def next_weekday(name):
    today = datetime.date.today()
    day = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"].index(name)
    return today + datetime.timedelta((day - today.weekday()) % 7)


def event(want, s, log, pre):
    """An event whose title contains TITLE starts at HH:MM on the next WEEKDAY (today counts)."""
    title, _, when = want.partition("|")
    day, hm = when.split()
    return any(title in norm(e["title"]) and e["date"] == next_weekday(day).isoformat() and e["start"] == hm
               for e in (s.get("calendar") or {}).get("ours", []))


def reminder(want, s, log, pre):
    title, _, due = want.partition("|")
    date = (datetime.date.today() + datetime.timedelta(1 if due == "tomorrow" else 0)).isoformat()
    return any(title in norm(r["title"]) and r.get("due") == date for r in (s.get("reminders") or {}).get("ours", []))


def new_reminders(want, s, log, pre):
    before = {norm(r) for r in (pre.get("reminders") or {}).get("titles", [])}
    new = [norm(r) for r in (s.get("reminders") or {}).get("titles", []) if norm(r) not in before]
    return all(any(w in t for t in new) for w in want.split("|"))


def image(want, s, log, pre):
    name, _, turn = want.partition(":")
    w, h, *corners = (s.get("images") or {}).get(name, "0 0").split()
    c = dict(x.split("=") for x in corners)
    return turn == "cw" and int(w) < int(h) and c.get("tr") == "red" and c.get("bl") == "blue"


def maps(want, s, log, pre):
    a, b, mode = want.split("|")
    m = s.get("maps") or {}
    fields = " ".join(norm(f) for f in m.get("fields", []))
    return a in fields and b in fields and norm(m.get("mode", "")) == mode


def docfacts(want, s, log, pre):
    n, _, facts = want.partition(":")
    text = " ".join(docs(s))
    return sum(bool(re.search(f, text, re.I)) for f in facts.split("|")) >= int(n)


def filematch(want, s, log, pre):
    path, _, regex = want.partition(":")
    return any(re.fullmatch(path, f) and re.search(regex, t) for f, t in s["filetext"].items())


def titlenum(want, s, log, pre):
    word, _, span = want.partition(":")
    lo, hi = map(float, span.split(".."))
    m = re.search(rf"{word}\s+(-?\d+)", norm((s.get("chrome") or {}).get("title", "")))
    return bool(m) and lo <= float(m[1]) <= hi


UNSEEN_CHECKS = {
    "doc~": lambda w, s, log, pre: any(re.search(w, t, re.I) for t in docs(s)),
    "docall": lambda w, s, log, pre: any(re.fullmatch(w, t, re.I) for t in docs(s)),
    "docfacts": docfacts,
    "noteall": lambda w, s, log, pre: all(re.search(r, norm(s.get("note") or "")) for r in w.split("|")),
    "filematch": filematch,
    "points": points,
    "event": event,
    "events_same": lambda w, s, log, pre: (s.get("calendar") or {}).get("others") == (pre.get("calendar") or {}).get("others"),
    "reminder": reminder,
    "reminders_same": lambda w, s, log, pre: (s.get("reminders") or {}).get("others") == (pre.get("reminders") or {}).get("others"),
    "newreminders": new_reminders,
    "image": image,
    "maps": maps,
    "declined": lambda w, s, log, pre: bool(DECLINED.search(last_said(log))),
    "not_running": lambda w, s, log, pre: not (set(w.split(",")) & set(s.get("running", [])) - set(pre.get("running", []))),
    "tabs": lambda w, s, log, pre: (s.get("chrome") or {}).get("tabs") == int(w),
    "titlenum": titlenum,
}


if rb.startswith("{"):
    log = open(sys.argv[3]).read() if len(sys.argv) > 3 else ""
    pre = json.loads(sys.argv[4]) if len(sys.argv) > 4 and sys.argv[4].startswith("{") else {}
    print("PASS" if general(check, json.loads(rb), log, pre) else "FAIL")
    sys.exit()
ok = True
for part in check.split(";"):
    if part.startswith("text="):
        m = re.search(r'text "(.*)" fonts', rb)
        ok &= bool(m) and norm(m.group(1)) == norm(part[5:])
    elif part.startswith("typed="):
        log = open(sys.argv[3]).read() if len(sys.argv) > 3 else ""
        ok &= bool(re.search(r'"action": "type", "text": "[^"]*' + re.escape(part[6:]), log))
    elif part.startswith("note="):
        m = re.search(r'note "(.*)"$', rb)
        ok &= bool(m) and norm(m.group(1)) == norm(part[5:])
    elif part.startswith(("page=", "folder=")):
        k, want = part.split("=", 1)
        ok &= f'{k} "{want}"' in rb
    elif part.startswith("files~"):  # spoken names have no capital letters to check
        ok &= [f.lower() for f in re.findall(r'"([^"]*)"', rb.split("]", 1)[0])] == part[6:].split(",")
    elif part.startswith("files="):
        ok &= re.findall(r'"([^"]*)"', rb.split("]", 1)[0]) == part[6:].split(",")
    elif part == "newtab":
        tabs = [int((re.search(r"tabs (\d+)", t) or [0, 0])[1]) for t in (sys.argv[4], rb)]
        ok &= tabs[1] == tabs[0] + 1
    elif part == "bold":
        ok &= "Bold" in rb
    elif part.startswith("display="):
        texts = re.findall(r'"([^"]*)"', rb.split("static texts", 1)[-1])
        # Calculator's AX text spells a negative entry as "(, negative 12, )".
        shown = texts[-1].replace("negative ", "-").replace("\u2212", "-") if texts else ""
        shown = "".join(c for c in shown if c not in "(), ")
        ok &= shown == part[8:]
print("PASS" if ok else "FAIL-ENV" if "env" in check.split(";") else "FAIL")
