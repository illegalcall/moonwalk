"""40 made-up screens with one known click target each, for picture_size.py. Headless Chrome draws them at the native
size of a 2560x1440 display (scale 1) or a 1512x982 laptop display (scale 2); nothing appears on the real screen."""
import concurrent.futures, html, json, random, subprocess, sys, tempfile
from pathlib import Path

CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
WORDS = "amber basil cedar delta ember fjord grove hazel indigo jasper kelp linden maple nectar olive pepper quartz raven sable tulip umber violet willow yarrow".split()
PEOPLE = "Ada Ben Cleo Dan Eva Finn Gia Hugo Iris Jon Kira Leo Mona Nils Olga Paul".split()


class Page:
    def __init__(self, seed, laptop, window):
        self.r, self.laptop = random.Random(seed), laptop
        self.w, self.h = (1512, 982) if laptop else (2560, 1440)
        self.parts, self.elements, self.target = [], [], None
        if window:  # an app window that leaves part of the desktop free
            w, h = (1080, 760) if laptop else (1500, 980)
            self.win = [self.r.randrange(20, self.w - w - 20), self.r.randrange(40, self.h - h - 20), w, h]
        else:
            self.win = [0, 24, self.w, self.h - 24]
        self.box(0, 0, self.w, 24, "", "background:#f4f4f6")
        for i, n in enumerate(["Apple", "App", "File", "Edit", "View", "Window"]):
            self.box(10 + i * 58, 3, 50, 18, n, "font-size:13px", "AXMenuBarItem")
        x, y, w, h = self.win
        self.box(x, y, w, h, "", "background:#fff;border-radius:10px;box-shadow:0 8px 40px #0006")
        self.box(x, y, w, 36, "", "background:#e9e9ec;border-radius:10px 10px 0 0")
        for i, (n, c) in enumerate((("Close", "#ff5f57"), ("Minimize", "#febc2e"), ("Zoom", "#28c840"))):
            self.box(x + 14 + i * 20, y + 12, 12, 12, "", f"background:{c};border-radius:6px", "AXButton", n)
        self.x, self.y, self.cw, self.ch = x + 16, y + 48, w - 32, h - 64

    def box(self, x, y, w, h, text="", style="", role=None, name=None, target=False):
        self.parts.append(f'<div style="left:{x}px;top:{y}px;width:{w}px;height:{h}px;line-height:{h}px;{style}">{html.escape(text)}</div>')
        if role:
            self.elements.append({"id": f"e{len(self.elements) + 1}", "role": role, "name": name or text, "enabled": True, "frame": [x, y, w, h]})
        if target:
            self.target = [x, y, w, h]
            self.target_id = self.elements[-1]["id"] if role else None

    def browser(self):
        """Tabs, toolbar and bookmarks: enough elements that the picture shows the whole screen, none of them the target."""
        x, y = self.win[0], self.win[1]
        for i in range(5):
            self.box(x + 90 + i * 190, y + 6, 180, 26, f"{WORDS[i]} page", "background:#fff;border-radius:8px;font-size:12px;padding-left:8px", "AXRadioButton")
        for i, n in enumerate(["Back", "Forward", "Reload", "Home"]):
            self.box(x + 12 + i * 34, y + 42, 28, 26, "‹›↻⌂"[i], "font-size:18px;text-align:center", "AXButton", n)
        self.box(x + 160, y + 42, 900, 26, "example.test/board", "background:#eef;border-radius:13px;font-size:13px;padding-left:12px", "AXTextField", "Address and search bar")
        for i in range(10):
            self.box(x + 16 + i * 100, y + 74, 90, 22, WORDS[i + 8], "font-size:12px", "AXButton")
        self.y, self.ch = self.y + 60, self.ch - 60


def settings(p):
    names = p.r.sample(["Wi-Fi", "Bluetooth", "Network", "Battery", "General", "Sound", "Focus", "Displays", "Wallpaper", "Keyboard", "Trackpad", "Printers", "Privacy", "Siri"], 14)
    for i, n in enumerate(names):
        p.box(p.x, p.y + i * 34, 220, 30, n, "font-size:13px;padding-left:10px", "AXRow", n, target=i == 9)
    for i in range(12):
        n = f"{WORDS[i]} sharing"
        p.box(p.x + 280, p.y + i * 44, 400, 30, n, "font-size:13px", "AXStaticText")
        p.box(p.x + 760, p.y + i * 44 + 4, 38, 22, "", "background:#ccc;border-radius:11px", "AXCheckBox", n)
    return f"Open the {names[9]} settings."


def mail(p):
    for i, n in enumerate(["Reply", "Reply All", "Forward", "Archive", "Delete", "Junk", "Flag"]):
        p.box(p.x + i * 70, p.y, 64, 26, n, "font-size:12px;background:#eee;text-align:center;border-radius:5px", "AXButton")
    who = p.r.sample(PEOPLE, 14)
    for i, n in enumerate(who):
        s = f"{n}, {p.r.choice(WORDS)} plan for {p.r.choice(['Monday', 'Tuesday', 'Friday'])}"
        p.box(p.x, p.y + 40 + i * 42, 380, 38, s, "font-size:13px;border-bottom:1px solid #ddd", "AXRow", s, target=i == 6)
    return f"Click the message from {who[6]}."


def form(p):
    names = ["First name", "Last name", "Email", "Phone", "Street", "City", "Postcode", "Country", "Notes"]
    k = p.r.randrange(2, 8)
    for i, n in enumerate(names):
        p.box(p.x, p.y + i * 48, 120, 30, n, "font-size:14px", "AXStaticText")
        p.box(p.x + 140, p.y + i * 48, 360, 30, "", "border:1px solid #999", "AXTextField", n, target=i == k)
    for i, n in enumerate(["Cancel", "Save draft", "Submit"]):
        p.box(p.x + 140 + i * 110, p.y + 450, 100, 30, n, "background:#dde;text-align:center;font-size:13px", "AXButton")
    return f"Click the {names[k]} field."


def files(p):
    names = [f"{w}-{p.r.randrange(10, 99)}.{p.r.choice(['pdf', 'txt', 'png'])}" for w in p.r.sample(WORDS, 18)]
    for i, n in enumerate(names):
        p.box(p.x, p.y + i * 26, 700, 24, n, f"font-size:13px;background:{'#f6f6f8' if i % 2 else '#fff'}", "AXRow", n, target=i == 11)
        p.box(p.x + 720, p.y + i * 26, 120, 24, f"{p.r.randrange(4, 900)} KB", "font-size:12px", "AXStaticText")
    return f"Select {names[11]}."


def toolbar(p):
    names = ["Bold", "Italic", "Underline", "Strike", "Link", "Quote", "List", "Numbers", "Image", "Table", "Undo", "Redo", "Find", "Share", "Print", "Zoom in"]
    k = p.r.randrange(16)
    for i, n in enumerate(names):
        p.box(p.x + i * 40, p.y, 32, 28, "BIU§∞❝•№▣▦↶↷⌕⇪⎙⊕"[i], "background:#eee;border-radius:5px;text-align:center;font-size:15px", "AXButton", n, target=i == k)
    for i in range(12):
        t = " ".join(p.r.choices(WORDS, k=12))
        p.box(p.x, p.y + 50 + i * 26, 800, 24, t, "font-size:14px", "AXStaticText")
    return f"Press the {names[k]} button."


def pins(p):
    p.box(p.x, p.y, p.cw, p.ch, "", "background:repeating-linear-gradient(37deg,#e8efe0 0 90px,#fff 90px 100px,#dfe9f2 100px 190px,#fff 190px 198px)")
    names = [f"Café {w.title()}" for w in p.r.sample(WORDS, 9)]
    for i, n in enumerate(names):
        x, y = p.x + 60 + (i % 3) * (p.cw - 240) // 3 + p.r.randrange(90), p.y + 40 + (i // 3) * (p.ch - 120) // 3 + p.r.randrange(80)
        p.box(x, y, 26, 26, "", "background:#d33;border:2px solid #fff;border-radius:13px;box-sizing:border-box", target=i == 4)
        p.box(x + 32, y + 2, 130, 20, n, "font-size:13px")
    return f"Click the red pin of {names[4]}."


def chess(p):
    s = min(p.ch // 8, 92) if p.ch > 640 else p.ch // 8
    back = "♜♞♝♛♚♝♞♜"
    sq = {(c, 0): ("#000", back[c]) for c in range(8)} | {(c, 7): ("#fff", back[c]) for c in range(8)}
    sq |= {(c, 1 if c % 3 else 2): ("#000", "♟") for c in range(8)} | {(c, 6 if c % 2 else 4): ("#fff", "♟") for c in range(8)}
    want, name = p.r.choice([((3, 0), "black queen"), ((4, 7), "white king"), ((6, 7), "white knight on g1"), ((2, 0), "black bishop on c8")])
    for c in range(8):
        for r in range(8):
            color, piece = sq.get((c, r), ("#000", ""))
            p.box(p.x + 40 + c * s, p.y + r * s, s, s, piece, f"background:{'#b58863' if (c + r) % 2 else '#f0d9b5'};color:{color};font-size:{int(s * .7)}px;text-align:center;-webkit-text-stroke:1px #333", target=(c, r) == want)
    return f"Click the {name}."


def diagram(p):
    names = [f"{w.title()} service" for w in p.r.sample(WORDS, 9)]
    for i, n in enumerate(names):
        x, y = p.x + 40 + (i % 3) * (p.cw - 100) // 3 + p.r.randrange(60), p.y + 30 + (i // 3) * (p.ch - 60) // 3 + p.r.randrange(60)
        p.box(x, y, 170, 64, n, "border:2px solid #335;border-radius:8px;box-sizing:border-box;line-height:60px;text-align:center;font-size:14px;background:#eef", target=i == 7)
    return f"Select the box {names[7]}."


def shapes(p):
    colors = {"red": "#d22", "green": "#2a2", "blue": "#25d", "yellow": "#ec0", "purple": "#939", "orange": "#f80"}
    kinds = {"circle": "border-radius:50%", "square": "", "triangle": "clip-path:polygon(50% 0,100% 100%,0 100%)"}
    combos = p.r.sample([(c, k) for c in colors for k in kinds], 12)
    for i, (c, k) in enumerate(combos):
        x, y = p.x + 50 + (i % 4) * (p.cw - 160) // 4 + p.r.randrange(80), p.y + 40 + (i // 4) * (p.ch - 120) // 3 + p.r.randrange(80)
        p.box(x, y, 40, 40, "", f"background:{colors[c]};{kinds[k]}", target=i == 5)
    return f"Click the {combos[5][0]} {combos[5][1]}."


def aim(p):
    p.box(p.x, p.y, p.cw, p.ch, "", "background:#2b87d1")
    x, y = p.x + p.r.randrange(100, p.cw - 200), p.y + p.r.randrange(60, p.ch - 160)
    p.box(x, y, 80, 80, "", "border-radius:50%;background:radial-gradient(#95c3e8 0 8px,#fff 8px 18px,#95c3e8 18px 30px,#fff 30px)", target=True)
    return "Hit the target."


def sheet(p):
    cols, rows = min(18, (p.cw - 40) // 76), min(44, p.ch // 17)
    want = (p.r.randrange(2, cols - 1), p.r.randrange(4, rows - 2))
    value = p.r.randrange(1200, 9800)
    near = {value + d for d in (1, 3, 8, 10, 80, 100)}
    for c in range(cols):
        for r in range(rows):
            v = value if (c, r) == want else near.pop() if near and p.r.random() < .05 else p.r.choice([n for n in (p.r.randrange(1000, 9999), p.r.randrange(1000, 9999)) if n != value])
            p.box(p.x + 40 + c * 76, p.y + r * 17, 76, 17, f"{v:,}", "font-size:11px;text-align:right;border:1px solid #ddd;border-width:0 1px 1px 0;box-sizing:border-box;padding-right:4px", target=(c, r) == want)
    return f"Click the cell with {value:,}."


def code(p):
    names = [f"{a}_{b}" for a, b in zip(p.r.choices(["load", "save", "parse", "merge", "check", "fetch"], k=40), p.r.sample([f"{x}{s}" for x in WORDS for s in ("", "s")], 40))]
    n = min(40, p.ch // 17)
    for i, f in enumerate(names[:n]):
        y = p.y + i * 17
        p.box(p.x, y, 30, 17, str(i + 1), "font:11px/17px Menlo;color:#999")
        p.box(p.x + 40, y, 28, 17, "def", "font:11px/17px Menlo;color:#a3a")
        p.box(p.x + 68, y, round(len(f) * 6.63), 17, f, "font:11px/17px Menlo;color:#24c", target=i == n - 7)
        p.box(p.x + 68 + round(len(f) * 6.63), y, 400, 17, f"(self, {p.r.choice(WORDS)}=None): ...", "font:11px/17px Menlo")
    return f"Click the name {names[n - 7]}."


def invoices(p):
    n = min(40, p.ch // 18)
    ids = [f"INV-{x}" for x in p.r.sample(range(48000, 48400), n)]
    for i, v in enumerate(ids):
        y = p.y + i * 18
        for x, w, t in ((0, 80, v), (100, 160, p.r.choice(PEOPLE) + " " + p.r.choice(WORDS).title()), (300, 80, f"{p.r.randrange(9, 900)}.00")):
            p.box(p.x + x, y, w, 18, t, "font-size:11px")
        for j, t in enumerate(("View", "Refund", "Email")):
            p.box(p.x + 420 + j * 52, y + 2, 40, 14, t, "font-size:10px;color:#06c;text-decoration:underline", target=i == n - 9 and t == "Refund")
    return f"Refund invoice {ids[n - 9]}."


def month(p):
    cw, ch = p.cw // 7, p.ch // 5
    names = [f"{a} {b}" for a, b in zip(p.r.choices(["Call", "Lunch", "Review", "Gym", "Dentist"], k=105), p.r.choices(PEOPLE, k=105))]
    pool = [n for n in dict.fromkeys(names)]
    want = pool[17]
    spot = p.r.randrange(30, 75)
    for d in range(35):
        x, y = p.x + d % 7 * cw, p.y + d // 7 * ch
        p.box(x, y, cw, ch, "", "border:1px solid #ddd;box-sizing:border-box")
        p.box(x + 4, y + 2, 30, 14, str(d + 1), "font-size:11px;color:#777")
        for j in range(3):
            k = d * 3 + j
            t = want if k == spot else p.r.choice([n for n in pool if n != want])
            p.box(x + 4, y + 20 + j * 17, cw - 8, 15, f"{8 + j * 3}:00 {t}", "font-size:10px;background:#dce9ff;border-radius:3px", target=k == spot)
    return f"Open the event {want}."


def tree(p):
    n = min(46, p.ch // 16)
    names = [f"report-{p.r.randrange(1, 13):02}-v{i % 9 + 1}{chr(97 + i % 26)}.txt" for i in range(n)]
    names = list(dict.fromkeys(names))
    k = len(names) - 6
    for i, f in enumerate(names):
        p.box(p.x + 20 + (i % 3) * 12, p.y + i * 16, 200, 16, f, "font-size:11px", target=i == k)
    for i in range(20):
        p.box(p.x + 330, p.y + i * 22, 600, 20, " ".join(p.r.choices(WORDS, k=11)), "font-size:13px")
    return f"Select {names[k]}."


KINDS = [(f, "elements", 2) for f in (settings, mail, form, files, toolbar)] + \
    [(f, "no elements", 3) for f in (pins, chess, diagram, shapes, aim)] + \
    [(f, "small text", 3) for f in (sheet, code, invoices, month, tree)]


STYLE = "<!doctype html><meta charset=utf-8><style>body{margin:0;background:linear-gradient(120deg,#456,#89a);overflow:hidden;font-family:system-ui}div{position:absolute;white-space:nowrap;overflow:hidden}</style>"


def draw(out, jobs):
    """Takes the picture of each page: (name, width, height, scale), three at a time."""
    def one(job):
        name, w, h, scale = job
        with tempfile.TemporaryDirectory() as prof:
            subprocess.run([CHROME, "--headless=new", "--disable-gpu", "--no-first-run", "--hide-scrollbars", f"--user-data-dir={prof}", f"--window-size={w},{h}",
                            f"--force-device-scale-factor={scale}", f"--screenshot={out / name}.png", f"file://{out / name}.html"], check=True, capture_output=True, timeout=60)
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        list(pool.map(one, jobs))


def build(out):
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    jobs, cases = [], []
    for f, kind, n in KINDS:
        for i in range(n):
            # Of three: the 2560 display with a browser around it, the laptop with a browser, a free-standing window.
            window = i == 2 or kind == "elements" and i == 1
            k = KINDS.index((f, kind, n))
            laptop = k % 2 == 0 if window else i == 1
            p = Page(f"{f.__name__}{i}", laptop, window)
            if kind != "elements" and not window:
                p.browser()
            text = f(p)
            name = f"{f.__name__}{i}"
            page = STYLE + "".join(p.parts)
            (out / f"{name}.html").write_text(page)
            cases.append({"name": name, "kind": kind, "window": window, "display": "laptop" if laptop else "external", "instruction": text, "screen": [p.w, p.h],
                          "scale": 2 if laptop else 1, "win": p.win, "elements": p.elements, "target": p.target, "target_id": p.target_id})
            jobs.append((name, p.w, p.h, 2 if laptop else 1))

    draw(out, jobs)
    (out / "cases.json").write_text(json.dumps(cases, indent=1))
    print(len(cases), "screens in", out)


if __name__ == "__main__":
    build(sys.argv[1])
