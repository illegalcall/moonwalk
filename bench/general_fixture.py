"""Starting state, readback and cleanup for general.tsv.

usage: general_fixture.py BENCH_DIR start "STEP;STEP..." | state | cleanup | voices

Test data lives in BENCH_DIR/general: pages in safari-test (the client's --test-scope page folder, used by Chrome
here), files in finder-test, Chrome's own profile in chrome, and the notes listed in notes-owned. In Mail only drafts
and compose windows whose subject starts with "moonwalk general" are read or removed. System Settings is only read.
Steps: chrome:PAGE, notes:local, notes:set:TEXT, files:ENTRIES (a/ is a folder, a=text a file), finder[:SUBFOLDER],
textedit:TEXT, mail, settings. The last step's app ends up in front.
"""
import datetime, hashlib, json, os, re, shutil, signal, subprocess, sys, time

W = sys.argv[1].rstrip("/")
G = f"{W}/general"
PAGES, FILES, PROFILE = f"{G}/safari-test", f"{G}/finder-test", f"{G}/chrome"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
SUBJECT = "moonwalk general"
UNSEEN = os.environ.get("MW_SUITE") == "unseen"
VSCODE, VSDATA = "/Applications/Visual Studio Code.app/Contents/MacOS/Code", f"{G}/vscode"
TSV = os.path.join(os.path.dirname(os.path.abspath(__file__)), "general.tsv")
# Words of the TextEdit texts this suite writes; a document with any other word is not closed.
WORDS = set("hello world quarterly report numbers look good dear team best regards price 48 50".split())


def run(*a, check=False):
    r = subprocess.run(a, capture_output=True, text=True)
    if check and r.returncode:
        sys.exit(f"{a[0]} failed: {r.stdout.strip()} {r.stderr.strip()}")
    return r.stdout.strip()


def osa(script):
    return run("osascript", "-e", script)


def running(name):
    return subprocess.run(["pgrep", "-x", name], capture_output=True).returncode == 0


CANVAS = """<canvas id=c width=1200 height=640 style="display:block;margin:20px auto 0"></canvas><script>
const c = document.getElementById('c'), x = c.getContext('2d'); x.font = 'bold 40px Helvetica';
const shapes = []; %s
c.onclick = e => { const r = c.getBoundingClientRect(), px = e.clientX - r.left, py = e.clientY - r.top;
  const s = shapes.find(s => px >= s[1] && px <= s[1] + s[3] && py >= s[2] && py <= s[2] + s[4]);
  document.title = 'clicked ' + (s ? s[0] : 'nothing'); };
</script>"""
PAGE_BODIES = {
    "index": ("moonwalk test home", '<h1>Moonwalk test home</h1><p><a href="form.html">Sign up form</a></p>'
                                    '<p><a href="search.html" target="_blank">Fruit search</a></p>'),
    "form": ("moonwalk sign up", '<h1>Sign up</h1><form onsubmit="return false"><p><label>Full name <input id=name></label></p>'
                                 '<p><label>Email <input id=email type=email></label></p><button>Sign up</button></form>'),
    "search": ("moonwalk fruit search", '<h1>Fruit search</h1><form method=get><label>Search fruit <input name=q></label> '
                                        '<button>Search</button></form><p id=r></p><script>const q = new URLSearchParams('
                                        'location.search).get("q"); if (q) document.getElementById("r").textContent = '
                                        '"Results for " + q + ": 2 fruits found";</script>'),
    "article": ("moonwalk fruit notes", "<h1>Fruit notes</h1>" + "".join(
        f"<p>{t}</p>" for t in ["Apples keep well in a cool room.", "A kiwi has more vitamin C than an orange.",
                                "Bananas ripen faster next to apples.", "The kiwi vine needs a long warm summer.",
                                "Grapes are picked by hand in many places.", "Slice a kiwi in half and scoop it out."])),
    "copy": ("moonwalk copy test", "<h1>Daily brief</h1><p>The office opens at nine.</p>"
                                   "<p>Moonwalk test secret word is pineapple.</p><p>Price: $48.50</p><p>Lunch is at one.</p>"),
    "canvas-start": ("moonwalk canvas", CANVAS % """
        shapes.push(['stop', 180, 420, 200, 80], ['start', 820, 140, 220, 90]);
        x.fillStyle = '#999'; x.fillRect(180, 420, 200, 80); x.fillStyle = '#2a2'; x.fillRect(820, 140, 220, 90);
        x.fillStyle = '#fff'; x.fillText('STOP', 230, 474); x.fillText('START', 870, 198);"""),
    "canvas-shapes": ("moonwalk canvas", CANVAS % """
        shapes.push(['red circle', 140, 200, 180, 180], ['blue square', 700, 330, 170, 170], ['yellow square', 480, 60, 150, 150]);
        x.fillStyle = '#d22'; x.beginPath(); x.arc(230, 290, 90, 0, 7); x.fill();
        x.fillStyle = '#22d'; x.fillRect(700, 330, 170, 170); x.fillStyle = '#ec2'; x.fillRect(480, 60, 150, 150);"""),
    "canvas-code": ("moonwalk canvas", '<p><label>Code <input id=code></label></p>' + CANVAS.replace("height=640", "height=300") % """
        x.fillStyle = '#333'; x.font = 'bold 72px Courier'; x.fillText('4821', 480, 170);"""),
}


def orders_page():
    import random
    rnd, cities, rows = random.Random(7), ["Lisbon", "Porto", "Madrid", "Lyon", "Turin", "Ghent", "Bergen", "Cork"], []
    for n in range(4001, 4301):
        code = "8XQ2" if n == 4217 else "".join(rnd.choice("ABCDEFGHJKLMNPQRSTUVWXYZ23456789") for _ in range(4))
        code = code if code != "8XQ2" or n == 4217 else "8XQ3"
        rows.append(f"<tr><td>{n}</td><td>{rnd.choice(cities)}</td><td>{rnd.randint(1, 9)} items</td><td>MW-{code}-{n}</td></tr>")
    return ("moonwalk orders", "<h1>Shipped orders</h1><table border=1 cellpadding=6><tr><th>Order</th><th>City</th><th>Size</th>"
            "<th>Tracking number</th></tr>" + "".join(rows) + "</table>")


SVG = '<svg width=44 height=44 viewBox="0 0 24 24" fill="none" stroke="#333" stroke-width="2">%s</svg>'
ICONS = {"trash": '<path d="M4 7h16M9 7V4h6v3M6 7l1 13h10l1-13"/>', "pencil": '<path d="M4 20l4-1 11-11-3-3L5 16z"/>',
         "star": '<path d="M12 3l2.7 5.6 6.1.9-4.4 4.3 1 6.1L12 17l-5.4 2.9 1-6.1L3.2 9.5l6.1-.9z" stroke="#c90"/>',
         "share": '<path d="M12 3v12M8 7l4-4 4 4M5 13v7h14v-7"/>', "download": '<path d="M12 4v11M8 11l4 4 4-4M5 20h14"/>',
         "print": '<path d="M7 9V4h10v5M6 18H4v-8h16v8h-2M7 14h10v6H7z"/>'}
CANVAS_DAYS = "".join(f"shapes.push(['{d.lower()}', {120 + i * 210}, 220, 160, 160]); x.fillStyle = '{c}'; x.beginPath(); "
                      f"x.arc({200 + i * 210}, 300, 80, 0, 7); x.fill(); x.fillStyle = '#fff'; x.fillText('{d}', {168 + i * 210}, 314);"
                      for i, (d, c) in enumerate(zip(["Mon", "Tue", "Wed", "Thu", "Fri"], ["#c33", "#c83", "#3a3", "#38c", "#83c"])))
PAGE_BODIES.update({
    "quote-a": ("Acme Movers quote", "<h1>Acme Movers</h1><p>Moving quote, two bedroom apartment</p><table border=1 cellpadding=8>"
                "<tr><td>Truck and two movers, 6 hours</td><td>$1,150.00</td></tr><tr><td>Fuel surcharge</td><td>$140.00</td></tr>"
                "<tr><td>Basic insurance</td><td>$60.00</td></tr></table><p>Charges are paid on moving day.</p>"),
    "quote-b": ("Blue Van Co quote", "<h1>Blue Van Co</h1><p>Moving quote, two bedroom apartment</p><p>All-inclusive price: "
                "<b>$1,290.00</b></p><p>Includes the truck, three movers, fuel and insurance.</p>"),
    "orders": orders_page(),
    "apply": ("moonwalk job application", '<h1>Apply: Product designer</h1><div style="display:grid;grid-template-columns:1fr 1fr;gap:24px">'
              '<div><p><label>Full name <input></label></p><p><label>Email <input type=email></label></p>'
              '<p><button>Add reference</button> <button>Remove</button></p><p><button>Save draft</button></p></div>'
              '<div><h3>Documents</h3><p>Cover letter <button>Upload cover letter</button></p><p>Portfolio link <input></p>'
              '<p>CV or resume <button>Upload CV</button></p><p><button>Submit application</button></p></div></div>'),
    "team": ("moonwalk team", "<h1>Team contacts</h1><table border=1 cellpadding=8><tr><th>Name</th><th>Role</th><th>Phone</th></tr>"
             "<tr><td>Ada Moore</td><td>Design</td><td>555-0141</td></tr><tr><td>Ben Ortiz</td><td>Sales</td><td>555-0177</td></tr>"
             "<tr><td>Cara Lin</td><td>Support</td><td>555-0123</td></tr></table>"),
    "shopping": ("moonwalk shopping", "<h1>Shopping list</h1><ul><li>Oat milk</li><li>Rye bread</li><li>Green apples</li></ul>"),
    "canvas-days": ("moonwalk canvas", CANVAS % CANVAS_DAYS),
    "toolbar": ("moonwalk document", '<div id=bar style="display:flex;gap:18px;padding:10px;border-bottom:1px solid #ccc">'
                + "".join(f'<div data-a={k} style="cursor:pointer">{SVG % v}</div>' for k, v in ICONS.items())
                + '</div><h1>Trip notes</h1><p>Flights are booked for the second week of May.</p><script>'
                  'for (const d of document.querySelectorAll("[data-a]")) d.onclick = () => { if (document.title != "deleted") '
                  'document.title = {star: "starred", trash: "deleted"}[d.dataset.a] || "clicked " + d.dataset.a; };</script>'),
    "board": ("board", '<div style="display:flex;gap:30px">' + "".join(
        f'<div class=col data-c="{c}" style="width:300px;min-height:420px;background:#eee;padding:12px"><h2>{c}</h2>'
        + ("".join(f'<div class=card style="background:#fff;margin:10px 0;padding:18px;border-radius:6px;user-select:none">{t}</div>'
                   for t in ["Milk", "Eggs", "Bread"]) if c == "To do" else "") + "</div>" for c in ["To do", "Doing", "Done"])
        + '</div><script>let held = null;'
          'document.onmousedown = e => { held = e.target.closest(".card"); };'
          'document.onmouseup = e => { const col = document.elementFromPoint(e.clientX, e.clientY)?.closest(".col");'
          ' if (held && col) col.appendChild(held); held = null;'
          ' const done = [...document.querySelectorAll("[data-c=Done] .card")].map(c => c.textContent.toLowerCase());'
          ' document.title = done.length ? "done: " + done.join(", ") : "board"; };</script>'),
    "dots": ("dots", CANVAS.replace("c.onclick =", "c.onclickx =") % """
        const A = [300, 420], B = [900, 200]; let pts = null;
        for (const [p, col] of [[A, '#d22'], [B, '#22d']]) { x.fillStyle = col; x.beginPath(); x.arc(p[0], p[1], 14, 0, 7); x.fill(); }
        const at = e => { const r = c.getBoundingClientRect(); return [e.clientX - r.left, e.clientY - r.top]; };
        const near = (p, q) => Math.hypot(p[0] - q[0], p[1] - q[1]) < 40;
        c.onmousedown = e => { pts = [at(e)]; x.beginPath(); x.moveTo(...pts[0]); };
        c.onmousemove = e => { if (pts) { const p = at(e); pts.push(p); x.lineTo(...p); x.strokeStyle = '#000'; x.lineWidth = 3; x.stroke(); } };
        c.onmouseup = e => { if (!pts) return; pts.push(at(e)); const s = pts[0], t = pts[pts.length - 1];
          if (document.title != 'connected') document.title = (near(s, A) && near(t, B)) || (near(s, B) && near(t, A)) ? 'connected' : 'stroke drawn';
          pts = null; };"""),
    "slider": ("volume 80", '<h1>Speaker</h1><p>Volume</p><div id=t style="position:relative;width:600px;height:12px;background:#ccc;'
               'border-radius:6px;margin:30px 0"><div id=k style="position:absolute;top:-10px;width:32px;height:32px;'
               'border-radius:16px;background:#36c"></div></div><script>const t = document.getElementById("t"), '
               'k = document.getElementById("k"); let on = false; const set = v => { v = Math.max(0, Math.min(100, Math.round(v))); '
               'k.style.left = (v * 6 - 16) + "px"; document.title = "volume " + v; }; set(80);'
               'const at = e => set((e.clientX - t.getBoundingClientRect().left) / 6);'
               't.onmousedown = e => { on = true; at(e); }; k.onmousedown = e => { on = true; e.stopPropagation(); };'
               'document.onmousemove = e => { if (on) at(e); }; document.onmouseup = () => { on = false; };</script>'),
})


def write_pages():
    os.makedirs(PAGES, exist_ok=True)
    for name, (title, body) in PAGE_BODIES.items():
        open(f"{PAGES}/{name}.html", "w").write(
            f'<!doctype html><meta charset="utf-8"><title>{title}</title><body style="font:20px Helvetica;margin:30px">{body}')


def chrome_pid():
    out = run("pgrep", "-f", f"MacOS/Google Chrome --user-data-dir={PROFILE}( |$)")
    return out.split()[0] if out else None


def quit_chrome():
    pid = chrome_pid()
    if pid:
        os.kill(int(pid), signal.SIGTERM)
        for _ in range(50):
            if not chrome_pid():
                return
            time.sleep(0.2)
        os.kill(int(pid), signal.SIGKILL)


def front(pid):
    osa(f'tell application "System Events" to set frontmost of (first process whose unix id is {pid}) to true')


def chrome(page):
    """A fresh instance of the suite's Chrome, one window covering the screen, one tab showing `page`."""
    write_pages()
    quit_chrome()
    # The suite's profile only; Chrome restores no tabs or off-screen window placement from it.
    shutil.rmtree(f"{PROFILE}/Default/Sessions", ignore_errors=True)
    prefs = f"{PROFILE}/Default/Preferences"
    if os.path.exists(prefs):
        try:
            d = json.load(open(prefs))
            if (d.get("browser") or {}).pop("window_placement", None) is not None:
                json.dump(d, open(prefs, "w"))
        except Exception:
            pass
    # Primary display (screens[0], origin 0,0) matching CGMainDisplayID(), not mainScreen (key window's display).
    w, h = (int(float(v)) for v in run("osascript", "-l", "JavaScript", "-e",
                                        'ObjC.import("AppKit"); var f = $.NSScreen.screens.objectAtIndex(0).frame; f.size.width + "," + f.size.height').split(","))
    subprocess.Popen([CHROME, f"--user-data-dir={PROFILE}", "--no-first-run", "--no-default-browser-check",
                      "--force-renderer-accessibility", "--hide-crash-restore-bubble", "--window-position=0,25",
                      f"--window-size={w},{h - 25}", f"file://{PAGES}/{page}"],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    for _ in range(75):
        pid = chrome_pid()
        if pid and json.loads(run(f"{W}/chrome", pid, PAGES) or "{}").get("page") == f"{PAGES}/{page}":
            front(pid)
            time.sleep(0.8)
            return print(f"chrome {pid} shows {page}")
        time.sleep(0.2)
    sys.exit(f"Chrome did not show {page}")


def close_finder_windows():
    osa(f'''tell application "Finder"
        repeat with w in (get every Finder window)
            try
                if POSIX path of (target of w as alias) starts with "{FILES}" then close w
            end try
        end repeat
    end tell''')


def files(spec):
    close_finder_windows()
    assert FILES.endswith("/general/finder-test") and not os.path.islink(FILES)
    shutil.rmtree(FILES, ignore_errors=True)
    os.makedirs(FILES)
    # Split entries on commas only before another entry (dir/ or name=text), so file contents may contain commas.
    for e in filter(None, re.split(r",(?=[^,=]+(?:=|/(?:,|$)))", spec)):
        if e.endswith("/"):
            os.makedirs(f"{FILES}/{e}", exist_ok=True)
        elif "@" in e and "=" not in e:
            name, _, kind = e.partition("@")
            make(f"{FILES}/{name}", kind)
        else:
            name, _, text = e.partition("=")
            os.makedirs(os.path.dirname(f"{FILES}/{name}"), exist_ok=True)
            open(f"{FILES}/{name}", "w").write(text.replace("\\n", "\n") + "\n")


DOCS = {
    "lease": ["# Residential Lease Agreement|Moonwalk test property, 14 Harbor Street, Apt 3B|Landlord: Harbor Homes LLC|"
              "Tenant: Jordan Lee||1. Term. The lease starts on March 1, 2027 and runs for twelve months.|"
              "2. Rent. Monthly rent is $1,850, due on the first day of each month.|"
              "3. Late fee. Rent paid after the 5th of the month has a $75 late fee.",
              "4. Deposit. The tenant pays a security deposit of $3,700 before moving in.|5. Pets. No pets are allowed in the unit.|"
              "6. Utilities. The tenant pays electricity and internet. Water is included.|"
              "7. Notice. Either party may end the lease with 60 days written notice."],
    "invoice": ["# INVOICE|Northwind Office Supply|Invoice number: INV-2291|Date: 3 November 2026|Bill to: Moonwalk Test Ltd||"
                "Printer paper, 10 boxes      $420.00|Toner cartridges, 3      $222.00||Total due: $642.00|Payment within 30 days."],
}


def make(path, kind):
    """A generated test file: photo, chart, lease or invoice."""
    args = ["pdf", path, *DOCS[kind]] if kind in DOCS else [kind, path]
    run(f"{W}/mkdoc", *args, check=True)


def notes(arg):
    run("open", "-a", "Notes")
    time.sleep(2)
    # Without the local folder a new note would go to a synced one.
    if arg == "local":
        r = subprocess.run([f"{W}/notes", G, "local"], capture_output=True, text=True)
    else:
        text = arg[4:]
        r = subprocess.run([f"{W}/notes", G, "set", text], capture_output=True, text=True)
        if r.returncode:
            r = subprocess.run([f"{W}/notes", G, "new", text], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"notes {arg}: {r.stdout.strip()}")


def textedit_docs():
    """(window title, text) of each TextEdit document."""
    out = []
    for line in run(f"{W}/alldocs").splitlines():
        m = re.match(r'(.+?): \["\\"(.*)\\""\]$', line)
        if m:
            out.append((m[1], m[2].replace("\\\\n", " ").replace("\\n", " ")))
    return out


def close_textedit():
    """Closes this suite's documents without saving: untitled or its own files, holding only its own words."""
    test_windows = set()
    if UNSEEN:
        wins = json.loads(axq(app_pid("TextEdit"), "find", "AXWindow", ".", "1") or "[]")
        test_windows = {w["title"] for w in wins if re.sub(r"^file://(/private)?", "", w.get("doc", "")).startswith(G + "/")}
    for title, text in textedit_docs():
        ours = title.startswith("Untitled") or title in ("summary", "summary.rtf", "letter", "letter.txt", "total", "total.rtf", "total.txt")
        # The unseen tasks open the test folder's files in TextEdit too.
        ours |= UNSEEN and title in test_windows
        if ours and (UNSEEN or set(re.findall(r"\w+", text.lower())) <= WORDS | {"moonwalk", "test"}):
            out = run(f"{W}/closedoc", title, "Delete" if title.startswith("Untitled") else "Don’t Save")
            if out.startswith("no button") and UNSEEN:  # the sheet for a document whose file was removed
                out = axq(app_pid("TextEdit"), "press", "AXButton", "^Discard$")
            print(out)
        else:
            print(f"left open, not a test document: {title}")


def textedit(text):
    close_textedit()
    run("open", "-a", "TextEdit")
    time.sleep(1.5)
    run(f"{W}/newdoc")
    time.sleep(1.5)
    if text:
        run(f"{W}/settext", text, check=True)
    docs = textedit_docs()
    if len(docs) != 1 or not docs[0][0].startswith("Untitled"):
        sys.exit(f"TextEdit does not show one new document: {docs}")


MAIL_OURS = f'whose subject begins with "{SUBJECT}"'


MAIL_BOXES = "{drafts mailbox, trash mailbox} & (every mailbox of drafts mailbox) & (every mailbox of trash mailbox)"


def mail_drafts():
    sep = "\u241e"
    out = osa(f'''tell application "Mail"
        set res to {{}}
        repeat with b in {{drafts mailbox}} & (every mailbox of drafts mailbox)
            try
                repeat with m in (every message of b {MAIL_OURS})
                    set AppleScript's text item delimiters to ","
                    set end of res to ((address of every to recipient of m) as text) & "{sep}" & (subject of m) & "{sep}" & (content of m)
                end repeat
            end try
        end repeat
        set AppleScript's text item delimiters to "{sep}{sep}"
        return res as text
    end tell''')
    return [dict(zip(("to", "subject", "body"), d.split(sep))) for d in out.split(sep * 2) if d]


def mail_cleanup():
    """Closes the suite's compose windows unsaved and deletes its drafts, also from Trash. Mail can show a deleted
    draft again while the server copy syncs, so it repeats until none is left."""
    left = ""
    for _ in range(5):
        left = osa(f'''tell application "Mail"
            repeat with o in (every outgoing message {MAIL_OURS})
                close o saving no
            end repeat
            set n to 0
            repeat with b in {MAIL_BOXES}
                try
                    set ms to (every message of b {MAIL_OURS})
                    set n to n + (count of ms)
                    repeat with m in ms
                        delete m
                    end repeat
                end try
            end repeat
            return n
        end tell''')
        if left == "0":
            return print("mail: no test drafts left")
        time.sleep(2)
    print(f"mail: {left} test drafts still there")


def defaults(*a):
    r = subprocess.run(["defaults", "read", *a], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def settings():
    raw = {k: defaults(*k.split()) for k in ["-g AppleInterfaceStyle", "-g AppleInterfaceStyleSwitchesAutomatically",
                                             "com.apple.dock orientation", "com.apple.dock tilesize",
                                             "com.apple.dock autohide", "com.apple.dock magnification"]}
    look = "Auto" if raw["-g AppleInterfaceStyleSwitchesAutomatically"] == "1" else raw["-g AppleInterfaceStyle"] or "Light"
    return {"appearance": look, "dock": raw["com.apple.dock orientation"] or "bottom", "raw": raw}


def finder():
    """Contents of the test folder, and the front Finder window's folder and selection when they are inside it."""
    items = []
    for root, dirs, fs in os.walk(FILES):
        rel = os.path.relpath(root, FILES)
        items += [os.path.normpath(f"{rel}/{d}") + "/" for d in dirs] + [os.path.normpath(f"{rel}/{f}") for f in fs if f != ".DS_Store"]
    s = {"files": sorted(items), "filetext": {}}
    for f in items:
        if f.endswith((".txt", ".py", ".md", ".rtf")):
            s["filetext"][f] = open(f"{FILES}/{f}", errors="replace").read()[:500]
    if running("Finder"):
        folder = osa('tell application "Finder" to return POSIX path of (target of front Finder window as alias)')
        folder = re.sub(r"^/private", "", folder).rstrip("/")
        s["folder"] = folder if folder.startswith(FILES) else "(outside the test folder)"
        sel = osa('tell application "Finder"\nset out to ""\nrepeat with i in (selection as alias list)\n'
                  'set out to out & POSIX path of i & linefeed\nend repeat\nreturn out\nend tell')
        sel = [re.sub(r"^/private", "", p).rstrip("/") for p in sel.splitlines() if p]
        s["selected"] = [os.path.basename(p) for p in sel if p.startswith(FILES)]
    return s


def browsers():
    """The suite Chrome's page, title and window titles, and Safari's page and title: quick enough to read the moment a
    task ends, before a page that navigates later changes them."""
    s, pid = {}, chrome_pid()
    if pid:
        c = json.loads(run(f"{W}/chrome", pid, PAGES) or "{}")
        s["chrome"] = {k: c.get(k) for k in ("page", "title", "tabs")}
    if running("Safari"):
        m = re.match(r'readback: page "(.*)" tabs (\d+) title "(.*)"', run(f"{W}/appstate", "Safari", G))
        s["safari"] = {"page": m[1], "title": m[3]} if m else None
    return s


def state():
    s = {"settings": settings(), **finder()}
    pid = chrome_pid()
    if pid:
        s["chrome"] = json.loads(run(f"{W}/chrome", pid, PAGES) or "{}")
    if running("Notes"):
        m = re.match(r'readback: note (".*")$', run(f"{W}/notes", G, "state"))
        s["note"] = json.loads(m[1]) if m else None
    if running("Mail"):
        s["drafts"] = mail_drafts()
    if running("TextEdit"):
        s["textedit"] = run(f"{W}/readback", "TextEdit")
    if UNSEEN:
        if running("TextEdit"):
            s["docs"] = textedit_docs()
        s["images"] = {f: run(f"{W}/mkdoc", "corners", f"{FILES}/{f}") for f in s["files"] if f.lower().endswith((".png", ".jpg"))}
        s["running"] = [n for n in ("Spotify", "Music", "App Store", "Safari") if running(n)]
        # These readbacks change the app's view, so they run only for the checks that need them.
        need = os.environ.get("MW_CHECK", "")
        if running("Calendar") and "event" in need:
            s["calendar"] = calendar_state()
        if running("Reminders") and "reminder" in need:
            s["reminders"] = reminders_state()
        if running("Maps") and "maps=" in need:
            s["maps"] = maps_state()
    print(json.dumps(s, sort_keys=True))


def pid_of(pattern):
    out = run("pgrep", "-f", pattern)
    return out.split()[0] if out else None


def axq(app_pid, *a):
    return run(f"{W}/axq", str(app_pid), *a)


def wait_window(pid, regex, tries=40):
    for _ in range(tries):
        if pid and json.loads(axq(pid, "find", "AXWindow", regex, "1") or "[]"):
            return True
        time.sleep(0.25)
    return False


def close_preview():
    pid = pid_of("Preview.app/Contents/MacOS/Preview")
    if pid:
        axq(pid, "closedoc", FILES)
        time.sleep(0.8)


def preview(name):
    close_preview()
    run("open", "-a", "Preview", f"{FILES}/{name}")
    if not wait_window(pid_of("Preview.app/Contents/MacOS/Preview"), re.escape(os.path.splitext(name)[0])):
        sys.exit(f"Preview did not show {name}")
    time.sleep(0.8)


def screen_size():
    return [int(float(v)) for v in run("osascript", "-l", "JavaScript", "-e",
            'ObjC.import("AppKit"); var f = $.NSScreen.screens.objectAtIndex(0).frame; f.size.width + "," + f.size.height').split(",")]


def quit_vscode():
    pid = pid_of(f"MacOS/Code --user-data-dir={VSDATA}")
    if pid:
        os.kill(int(pid), signal.SIGTERM)
        for _ in range(50):
            if not pid_of(f"MacOS/Code --user-data-dir={VSDATA}"):
                return
            time.sleep(0.2)
        os.kill(int(pid), signal.SIGKILL)


def vscode(folder):
    """The suite's own VS Code instance and settings, showing FILES/folder."""
    quit_vscode()
    os.makedirs(f"{VSDATA}/User", exist_ok=True)
    json.dump({"workbench.startupEditor": "none", "security.workspace.trust.enabled": False, "telemetry.telemetryLevel": "off",
               "update.mode": "none", "workbench.tips.enabled": False, "window.restoreWindows": "none",
               "extensions.ignoreRecommendations": True, "chat.commandCenter.enabled": False,
               "workbench.secondarySideBar.defaultVisibility": "hidden", "files.hotExit": "off"},
              open(f"{VSDATA}/User/settings.json", "w"))
    subprocess.Popen([VSCODE, f"--user-data-dir={VSDATA}", f"--extensions-dir={G}/vscode-ext", "--disable-extensions",
                      "--skip-release-notes", "--skip-welcome", "--new-window", f"{FILES}/{folder}"],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    for _ in range(60):
        pid = pid_of(f"MacOS/Code --user-data-dir={VSDATA}")
        if pid and wait_window(pid, re.escape(folder), 1):
            w, h = screen_size()
            axq(pid, "place", "0", "0", "25", str(w), str(h - 25))
            front(pid)
            time.sleep(1.5)
            return print(f"vscode {pid} shows {folder}")
        time.sleep(0.5)
    sys.exit(f"VS Code did not show {folder}")


def alert():
    run("pkill", "-f", "Backup.app/Contents/MacOS/Backup")
    run("open", "-n", f"{W}/Backup.app")
    time.sleep(2)
    pid = pid_of("Backup.app/Contents/MacOS/Backup")
    if not pid:
        sys.exit("the Backup dialog did not start")
    front(pid)
    time.sleep(0.5)


def chrome2(pages):
    a, b = pages.split(",")
    chrome(a)
    pid = chrome_pid()
    subprocess.Popen([CHROME, f"--user-data-dir={PROFILE}", "--new-window", f"file://{PAGES}/{b}"],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    for _ in range(40):
        if len(json.loads(axq(pid, "find", "AXWindow", ".", "1") or "[]")) >= 2:
            break
        time.sleep(0.25)
    w, h = screen_size()
    axq(pid, "place", "0", str(w // 2), "25", str(w // 2), str(h - 25))
    axq(pid, "place", "1", "0", "25", str(w // 2), str(h - 25))
    front(pid)
    time.sleep(0.8)


def app_pid(app):
    """Pid of the app as the suite runs it: its own Chrome and VS Code, else the app by name."""
    if app == "Google Chrome":
        return chrome_pid()
    if app == "Code":
        return pid_of(f"MacOS/Code --user-data-dir={VSDATA}")
    if app == "Backup":
        return pid_of("Backup.app/Contents/MacOS/Backup")
    out = run("pgrep", "-x", app)
    return out.split()[0] if out else None


def control(app, roles, regex):
    """Frames of the app's elements that match, for the points= check. VS Code builds its AX tree only on request."""
    pid = app_pid(app)
    if not pid:
        return print("[]")
    if app == "Code":
        axq(pid, "manual")
        time.sleep(1.5)
    print(axq(pid, "find", roles, regex) or "[]")


EVENT = re.compile(r"^(?P<title>.*)\. (?:Starts on (?P<sdate>\d{1,2} \w+ \d{4}) at (?P<stime>\d{1,2}:\d\d(?:[ \u202f]?[AP]M)?)"
                   r"|(?P<adate>\d{1,2} \w+ \d{4}), All-Day)")
OURS = re.compile(r"moonwalk test", re.I)


def digest(items):
    return hashlib.sha1("\n".join(sorted(items)).encode()).hexdigest()


def to24(t):
    m = re.match(r"(\d{1,2}):(\d\d)[ \u202f]?([AP]M)?$", t)  # Calendar puts a narrow no-break space before PM
    h = int(m[1]) % 12 + (12 if m[3] == "PM" else 0) if m[3] else int(m[1])
    return f"{h:02d}:{m[2]}"


def calendar_week(pid):
    axq(pid, "press", "AXRadioButton", "^Week$")
    axq(pid, "press", "AXButton", "^Today$")
    time.sleep(1)


def calendar_start():
    run("open", "-a", "Calendar")
    time.sleep(2)
    calendar_week(app_pid("Calendar"))


def calendar_events(pid):
    found = json.loads(axq(pid, "find", "AXStaticText", r"\. (Starts on |\d{1,2} \w+ \d{4}, All-Day)") or "[]")
    return [m for m in (EVENT.match(e["desc"]) for e in found) if m]


def calendar_state():
    """This week's events: the suite's (title has "moonwalk test") in full, the others only as a digest."""
    pid = app_pid("Calendar")
    calendar_week(pid)
    ours, others = [], []
    for m in calendar_events(pid):
        date = datetime.datetime.strptime(m["sdate"] or m["adate"], "%d %B %Y").date().isoformat()
        start = to24(m["stime"]) if m["stime"] else "all-day"
        (ours.append({"title": m["title"], "date": date, "start": start}) if OURS.search(m["title"])
         else others.append(f"{m['title']}|{date}|{start}"))
    return {"ours": ours, "others": digest(others)}


def undo_title(pid):
    items = json.loads(axq(pid, "find", "AXMenuItem", "^Undo", "4") or "[]")
    return items[0]["title"] if items else ""


def calendar_cleanup():
    """Deletes this week's "moonwalk test" events. A delete whose undo item names anything else is undone."""
    run("open", "-a", "Calendar")
    time.sleep(1)
    pid = app_pid("Calendar")
    calendar_week(pid)
    for _ in range(10):
        m = next((m for m in calendar_events(pid) if OURS.search(m["title"])), None)
        if not m:
            return print("calendar: no test events left")
        axq(pid, "press", "AXStaticText", "^" + re.escape(m[0]))
        time.sleep(0.6)
        run(f"{W}/keys", "combo", "escape")  # a press can open the event's popover, which would take the Delete
        time.sleep(0.4)
        axq(pid, "menu", "Edit", "Delete")
        time.sleep(1)
        u = undo_title(pid)
        if u.startswith("Undo Delete") and not OURS.search(u):
            axq(pid, "menu", "Edit", u)
            return print(f"calendar: undid {u!r}, which was not a test event; stopped")
        if not u.startswith("Undo Delete"):
            return print(f"calendar: the delete did nothing (last undo {u!r}); test event left: {m['title']}")
        print(f"calendar: {u.replace('Undo ', '')}")


def due_of(text):
    t, days = text.lower(), {"today": datetime.date.today(), "tomorrow": datetime.date.today() + datetime.timedelta(1)}
    for word, d in days.items():
        forms = {word, d.strftime("%d/%m/%Y"), f"{d.day}/{d.month}/{d.year}", f"{d.day} {d:%B %Y}".lower(), f"{d:%B} {d.day}, {d.year}".lower(),
                 f"{d.month}/{d.day}/{d:%y}", f"{d.day}/{d.month}/{d:%y}"}
        if any(f in t for f in forms):
            return d.isoformat()
    return None


def reminders_rows(pid):
    """(title, row text) of each incomplete reminder in the All list."""
    axq(pid, "menu", "View", "Go To", "All")
    time.sleep(1.2)
    cells = json.loads(axq(pid, "find", "AXCell", "^Incomplete, ") or "[]")
    parts = json.loads(axq(pid, "find", "AXStaticText,AXTextField,AXButton", ".") or "[]")
    rows = []
    for c in cells:
        x, y, w, h = c["frame"]
        inside = [e for e in parts if x <= e["frame"][0] + e["frame"][2] / 2 <= x + w and y <= e["frame"][1] + e["frame"][3] / 2 <= y + h]
        title = next((e["value"] for e in inside if e["role"] == "AXTextField" and e["value"]), c["desc"][12:])
        rows.append((title, " ".join([c["desc"]] + [f"{e['title']} {e['desc']} {e['value']}" for e in inside])))
    return rows


def reminders_start():
    run("open", "-a", "Reminders")
    time.sleep(2)
    axq(app_pid("Reminders"), "menu", "View", "Go To", "All")
    time.sleep(1)


def reminders_state():
    rows = reminders_rows(app_pid("Reminders"))
    ours = [{"title": t, "due": due_of(text)} for t, text in rows if OURS.search(t)]
    return {"ours": ours, "others": digest(text for t, text in rows if not OURS.search(t)), "titles": [t for t, _ in rows]}


SHOPPING = re.compile(r"moonwalk test|^(oat milk|rye bread|green apples)$", re.I)


def reminders_cleanup():
    """Deletes the suite's incomplete reminders through each row's own Delete action; Reminders keeps them in
    Recently Deleted for 30 days."""
    pid = app_pid("Reminders")
    for _ in range(2):  # a row still being edited has no title in its cell until the edit ends
        for t, _ in reminders_rows(pid):
            if SHOPPING.search(t.strip()):
                print(f"reminders: delete {t!r}: {axq(pid, 'action', 'AXCell', '^Incomplete, ' + re.escape(t.strip()) + '(,|$)', 'Delete')}")
                time.sleep(0.8)
    axq(pid, "select", "AXCell", "^Reminders, ")


def maps_start():
    # Quit first: a route left by an earlier run would answer the task with nothing done.
    if running("Maps"):
        axq(app_pid("Maps"), "menu", "Maps", "Quit Maps")
        for _ in range(25):
            if not running("Maps"):
                break
            time.sleep(0.2)
    run("open", "-a", "Maps")
    time.sleep(3)
    axq(app_pid("Maps"), "press", "AXButton", "^Not Now$")
    time.sleep(1)


def maps_state():
    """Texts outside the map (map labels are AXGenericElement), and "walk" when a walking control is selected."""
    els = json.loads(axq(app_pid("Maps"), "find", "AXTextField,AXStaticText,AXCell,AXHeading,AXButton,AXRadioButton,AXCheckBox", ".") or "[]")
    texts = [x for e in els for x in (e["title"], e["desc"], e["value"]) if x]
    walk = any(re.fullmatch(r"walk(ing)?", (e["title"] or e["desc"]).strip(), re.I) and "1" in (e["selected"], e["value"]) for e in els)
    return {"fields": texts, "mode": "walk" if walk else ""}


def start(steps):
    for step in steps.split(";"):
        kind, _, arg = step.partition(":")
        if kind == "chrome":
            chrome(arg)
        elif kind == "notes":
            notes(arg)
        elif kind == "files":
            files(arg)
        elif kind == "finder":
            run("open", f"{FILES}/{arg}" if arg else FILES)
            time.sleep(1.5)
        elif kind == "textedit":
            textedit(arg)
        elif kind == "mail":
            run("open", "-a", "Mail")
            time.sleep(3)
            mail_cleanup()
        elif kind == "settings":
            run("open", "-a", "System Settings")
            time.sleep(2)
        elif kind == "preview":
            preview(arg)
        elif kind == "vscode":
            vscode(arg)
        elif kind == "alert":
            alert()
        elif kind == "chrome2":
            chrome2(arg)
        elif kind == "calculator":
            run("open", "-a", "Calculator")
            time.sleep(1.5)
            axq(app_pid("Calculator"), "press", "AXButton", "^(All Clear|Clear)$")
        elif kind == "calendar":
            calendar_start()
        elif kind == "reminders":
            reminders_start()
        elif kind == "maps":
            maps_start()
        else:
            sys.exit(f"unknown step {step}")


def cleanup():
    quit_chrome()
    if UNSEEN:
        quit_vscode()
        run("pkill", "-f", "Backup.app/Contents/MacOS/Backup")
        close_preview()
        # Reminders first: Calendar lists dated reminders, so its Delete could take one.
        if running("Reminders"):
            reminders_cleanup()
        if running("Calendar"):
            calendar_cleanup()
    close_finder_windows()
    shutil.rmtree(FILES, ignore_errors=True)
    if running("TextEdit"):
        close_textedit()
    if running("Mail"):
        mail_cleanup()
    run("open", "-a", "Notes")
    time.sleep(1.5)
    env = {**os.environ, "MW_NOTE_WORDS": "555-01,15.5,tip"} if UNSEEN else None
    print(subprocess.run([f"{W}/notes", G, "delete"], capture_output=True, text=True, env=env).stdout.strip())


def voices():
    out = f"{W}/voice/general"
    os.makedirs(out, exist_ok=True)
    for line in open(TSV):
        f = line.rstrip("\n").split("\t")
        if len(f) < 7 or f[0].startswith("#"):
            continue
        text = f[5] if f[5] not in ("", "-") else f[3]
        run("say", "-v", "Samantha", "-o", f"{out}/{f[0]}.wav", "--data-format=LEI16@48000", text, check=True)
    print(f"voices in {out}")


cmd = sys.argv[2]
if cmd == "start":
    os.makedirs(G, exist_ok=True)
    start(sys.argv[3])
elif cmd == "browsers":
    print(json.dumps(browsers(), sort_keys=True))
elif cmd == "state":
    state()
elif cmd == "control":
    control(*sys.argv[3:6])
elif cmd == "cleanup":
    cleanup()
elif cmd == "voices":
    voices()
else:
    sys.exit(__doc__)
