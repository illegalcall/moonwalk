"""Harder made-up screens for picture_size.py: small or similar targets, things to read out, changes over several steps,
and two displays. Drawn like those of picture_screens.py.

    python bench/picture_hard.py OUTDIR"""
import json, sys
from pathlib import Path

from picture_screens import PEOPLE, STYLE, WORDS, Page, chess, code, draw, shapes, sheet

MONO = "font:10px/16px Menlo;"
ICONS = {  # 12 px line icons that differ in a few pixels
    "align left": "M1 2H11M1 5H7M1 8H11M1 11H7", "align center": "M1 2H11M3 5H9M1 8H11M3 11H9", "align right": "M1 2H11M5 5H11M1 8H11M5 11H11",
    "justify": "M1 2H11M1 5H11M1 8H11M1 11H11", "indent": "M1 2H11M5 5H11M5 8H11M1 11H11M1 5L3 6.5L1 8", "outdent": "M1 2H11M5 5H11M5 8H11M1 11H11M3 5L1 6.5L3 8",
    "arrow up": "M6 11V1M2 5L6 1L10 5", "arrow down": "M6 1V11M2 7L6 11L10 7", "plus": "M6 1V11M1 6H11", "cross": "M2 2L10 10M10 2L2 10",
    "circle": "M6 1A5 5 0 1 0 6.01 1", "square": "M1 1H11V11H1Z", "square with a plus": "M1 1H11V11H1ZM6 4V8M4 6H8", "square with a minus": "M1 1H11V11H1ZM4 6H8",
    "check mark": "M1 6L5 10L11 2", "flag": "M2 11V1H10L8 3.5L10 6H2"}


def table(p):
    """A value by its row and column in a dense table."""
    cols, rows = min(24, (p.cw - 90) // 58), min(56, (p.ch - 20) // 15)
    r, c = p.r.randrange(rows // 2, rows - 2), p.r.randrange(cols // 2, cols - 1)
    ids = p.r.sample(range(4100, 4999), rows)
    for j in range(cols):
        p.box(p.x + 70 + j * 58, p.y, 58, 15, f"Q{j + 1}", "font-size:10px;text-align:right;color:#555")
    for i in range(rows):
        p.box(p.x, p.y + 15 + i * 15, 60, 15, f"R-{ids[i]}", "font-size:10px;color:#555")
        for j in range(cols):
            p.box(p.x + 70 + j * 58, p.y + 15 + i * 15, 58, 15, f"{p.r.randrange(10000, 99999)}", "font-size:10px;text-align:right", target=(i, j) == (r, c))
    return f"Click the value in row R-{ids[r]}, column Q{c + 1}."


def alike(p):
    """One code among codes that differ from it in one similar character."""
    swap = {"0": "O", "O": "0", "1": "I", "I": "1", "5": "S", "S": "5", "8": "B", "B": "8", "6": "G", "G": "6", "2": "Z", "Z": "2"}
    want = "".join(p.r.choices("0O1I5S8B6G2Z", k=8))
    codes = {want}
    while len(codes) < 60:
        i = p.r.sample(range(8), p.r.choice([1, 1, 2]))
        codes.add("".join(swap[ch] if k in i else ch for k, ch in enumerate(want)))
        if len(codes) > 30:
            codes.add("".join(p.r.choices("0O1I5S8B6G2Z", k=8)))
    codes = sorted(codes, key=lambda _: p.r.random())
    for i, v in enumerate(codes):
        p.box(p.x + 30 + (i % 6) * 120, p.y + 10 + (i // 6) * 24, 70, 18, v, "font:11px/18px Menlo;border:1px solid #ccc;box-sizing:border-box;text-align:center", target=v == want)
    return f"Click the code {want}. O is the letter and 0 the digit, I is the letter and 1 the digit."


def icons(p):
    """One 12 px icon among similar ones, without space between them."""
    names = p.r.sample(list(ICONS), 16)
    k = p.r.randrange(16)
    for i, n in enumerate(names):
        x, y = p.x + 20 + i * 18, p.y + 8
        p.box(x, y, 18, 18, "", "background:#f3f3f3", target=i == k)
        p.parts.append(f'<div style="left:{x + 3}px;top:{y + 3}px;width:12px;height:12px"><svg width=12 height=12 fill=none stroke="#444" stroke-width=1 style="display:block"><path d="{ICONS[n]}"/></svg></div>')
    for i in range(14):
        p.box(p.x + 20, p.y + 50 + i * 22, 700, 20, " ".join(p.r.choices(WORDS, k=11)), "font-size:13px")
    return f"Click the {names[k]} icon in the tool row."


def faint(p):
    """A name in light gray, small and close to the others."""
    names = [f"{a} {b.title()}" for a in PEOPLE for b in WORDS]
    names = p.r.sample(names, 150)
    k = p.r.randrange(90, 145)
    for i, n in enumerate(names):
        p.box(p.x + 10 + (i // 38) * 150, p.y + (i % 38) * 16, 96, 16, n, "font-size:10px;color:#c2c2c2", target=i == k)
    return f"Click the name {names[k]}."


def boxes(p):
    """A 9 px box beside a name, in rows of boxes for several days."""
    n = min(40, (p.ch - 20) // 15)
    names = p.r.sample([f"{a} {b.title()}" for a in PEOPLE for b in WORDS], n)
    days, r, c = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"], p.r.randrange(n // 2, n - 2), p.r.randrange(1, 6)
    for j, d in enumerate(days):
        p.box(p.x + 150 + j * 24, p.y, 24, 14, d, "font-size:9px;text-align:center;color:#555")
    for i, v in enumerate(names):
        p.box(p.x, p.y + 16 + i * 15, 140, 15, v, "font-size:10px")
        for j in range(7):
            p.box(p.x + 157 + j * 24, p.y + 19 + i * 15, 9, 9, "", "border:1px solid #777;box-sizing:border-box", target=(i, j) == (r, c))
    return f"Tick the box of {names[r]} for {days[c]}."


def serial(p):
    """A serial number out of a list."""
    k = p.r.randrange(10, 30)
    for i in range(34):
        v = "".join(p.r.choices("0123456789ABCDEF", k=12))
        n = f"{WORDS[i % 24]}-{i + 1:02}"
        p.box(p.x, p.y + i * 16, 80, 16, n, MONO)
        p.box(p.x + 100, p.y + i * 16, 100, 16, v, MONO)
        p.box(p.x + 230, p.y + i * 16, 300, 16, f"{p.r.randrange(10, 99)}.{p.r.randrange(10, 99)}.{p.r.randrange(100, 999)}", MONO + "color:#888")
        if i == k:
            p.expect, name = [v], n
    return f"What is the serial number of {name}? It is in the second column."


def print_(p):
    """Two figures in a paragraph of small print."""
    fee, days, ref = f"{p.r.randrange(11, 99)}.{p.r.randrange(11, 99)}", p.r.randrange(11, 99), f"{p.r.randrange(1000, 9999)}-{p.r.randrange(100, 999)}"
    lines = [" ".join(p.r.choices(WORDS, k=16)) for _ in range(12)]
    lines[4] = f"The fee for a late return is {fee} euros and falls due {days} days after the notice, see clause {ref},"
    lines[8] = f"The fee for a lost card is {p.r.randrange(11, 99)}.{p.r.randrange(11, 99)} euros and falls due {p.r.randrange(11, 99)} days after the report,"
    p.box(p.x + 30, p.y + 20, 500, 40, "Your order is complete", "font-size:28px")
    for i, t in enumerate(lines):
        p.box(p.x + 30, p.y + p.ch - 190 + i * 13, 700, 13, t, "font-size:9px;color:#8a8a8a")
    p.expect = [fee, str(days), ref]
    return "Read the small print: what is the fee for a late return, after how many days does it fall due, and which clause is it?"


def board(p):
    """The piece on one square of a board with coordinates."""
    s = min(p.ch // 9, 70)
    kinds = {"king": "♚", "queen": "♛", "rook": "♜", "bishop": "♝", "knight": "♞", "pawn": "♟"}
    spots = p.r.sample([(c, r) for c in range(8) for r in range(8)], 18)
    held = {sp: (p.r.choice(["white", "black"]), p.r.choice(list(kinds))) for sp in spots}
    for c in range(8):
        p.box(p.x + 40 + c * s, p.y + 8 * s, s, 16, "abcdefgh"[c], "font-size:11px;text-align:center")
        p.box(p.x + 20, p.y + c * s, 16, s, str(8 - c), "font-size:11px")
        for r in range(8):
            col, kind = held.get((c, r), ("black", None))
            p.box(p.x + 40 + c * s, p.y + r * s, s, s, kinds.get(kind, ""), f"background:{'#b58863' if (c + r) % 2 else '#f0d9b5'};color:{'#fff' if col == 'white' else '#000'};font-size:{int(s * .72)}px;text-align:center;-webkit-text-stroke:1px #333")
    asked = spots[:3]
    p.expect = [f"{held[sp][0]} {held[sp][1]}" for sp in asked]
    names = ["abcdefgh"[c] + str(8 - r) for c, r in asked]
    return f"Which pieces stand on {names[0]}, {names[1]} and {names[2]}? Answer with colour and piece for each, in this order."


def digits(p):
    """One row of a grid of digits."""
    s, k = 20, p.r.randrange(4, 14)
    rows = [["".join(p.r.choices("0123456789", k=1)) for _ in range(12)] for _ in range(16)]
    for i, row in enumerate(rows):
        p.box(p.x + 10, p.y + 10 + i * s, 22, s, str(i + 1), "font-size:9px;color:#999")
        for j, v in enumerate(row):
            p.box(p.x + 40 + j * s, p.y + 10 + i * s, s, s, v, "font-size:12px;text-align:center;border:1px solid #ddd;box-sizing:border-box;line-height:18px")
    p.expect = ["".join(rows[k])]
    return f"Read me the digits in row {k + 1} of the grid, from left to right."


def hash_(p):
    """A 40 digit hash among 30."""
    k = p.r.randrange(6, 26)
    for i in range(30):
        v = "".join(p.r.choices("0123456789abcdef", k=40))
        p.box(p.x, p.y + i * 14, 90, 14, f"build {i + 301}", "font:9px/14px Menlo;color:#777")
        p.box(p.x + 100, p.y + i * 14, 260, 14, v, "font:9px/14px Menlo;color:#666")
        if i == k:
            p.expect = [v]
    return f"Read me the whole hash of build {k + 301}."


def column(p):
    """Twelve numbers of one column in a dense table."""
    c = p.r.randrange(5, 13)
    rows = [[f"{p.r.randrange(100, 9999) / 100:.2f}" for _ in range(16)] for _ in range(40)]
    for j in range(16):
        p.box(p.x + 40 + j * 44, p.y, 44, 13, "ABCDEFGHIJKLMNOP"[j], "font-size:9px;text-align:right;color:#777")
    for i, row in enumerate(rows):
        p.box(p.x, p.y + 13 + i * 13, 30, 13, str(i + 1), "font-size:9px;color:#777")
        for j, v in enumerate(row):
            p.box(p.x + 40 + j * 44, p.y + 13 + i * 13, 44, 13, v, "font-size:9px;text-align:right;color:#444")
    k = p.r.randrange(8, 26)
    p.expect = [rows[i][c] for i in range(k, k + 12)]
    return f"Read me column {'ABCDEFGHIJKLMNOP'[c]} of the table, rows {k + 1} to {k + 12}."


def handles(p):
    """A 5 px handle on the edge of one of many overlapping boxes."""
    names, spots = p.r.sample([w.title() for w in WORDS], 14), []
    for i in range(14):
        spots.append((p.x + 20 + (i % 7) * 125 + p.r.randrange(20), p.y + 20 + (i // 7) * 170 + p.r.randrange(50), p.r.randrange(70, 105), p.r.randrange(40, 90)))
    k, side = p.r.randrange(14), p.r.choice(["top left", "top right", "bottom left", "bottom right"])
    for i, (x, y, w, h) in enumerate(spots):
        p.box(x, y, w, h, names[i], f"border:1px solid #88a;box-sizing:border-box;font-size:10px;text-align:center;line-height:{h}px")
        for n, (hx, hy) in {"top left": (x, y), "top right": (x + w, y), "bottom left": (x, y + h), "bottom right": (x + w, y + h)}.items():
            p.box(hx - 3, hy - 3, 6, 6, "", "background:#fff;border:1px solid #26c;box-sizing:border-box", target=i == k and n == side)
    return f"Click the {side} handle of the box {names[k]}."


def dots(p):
    """How many dots of one colour lie among others."""
    n = p.r.randrange(14, 24)
    spots = p.r.sample([(c, r) for c in range(26) for r in range(16)], 70)
    for i, (c, r) in enumerate(spots):
        p.box(p.x + 30 + c * 26, p.y + 20 + r * 24, 9, 9, "", f"border-radius:5px;background:{'#d33' if i < n else p.r.choice(['#36c', '#393'])}")
    p.expect = [str(n)]
    return "How many red dots are there?"


def pale(p):
    """One of many 9 px codes in very light gray that differ in two digits."""
    base, vals = p.r.randrange(10, 99), set()
    while len(vals) < 180:
        vals.add(f"{base}{p.r.randrange(100, 999)}-{p.r.choice('ABEFHKPR')}{p.r.choice('ABEFHKPR')}")
    vals = sorted(vals, key=lambda _: p.r.random())
    k = p.r.randrange(180)
    for i, v in enumerate(vals):
        p.box(p.x + 10 + (i % 10) * 72, p.y + 10 + (i // 10) * 15, 52, 15, v, "font:9px/15px Menlo;color:#ccc", target=i == k)
    return f"Click the code {vals[k]}."


def tiny(p):
    """One of many 7 px codes in gray that differ from it in one similar character."""
    pairs = ("8B", "0O", "5S", "6G", "2Z", "1I", "CG", "EF", "PR", "UV", "MN", "38")
    want = "".join(p.r.choices("80562GCEPUM3BSR", k=9))
    codes = {want}
    while len(codes) < 120:
        i = p.r.randrange(9)
        near = [c for pair in pairs if want[i] in pair for c in pair]
        codes.add(want[:i] + p.r.choice(near) + want[i + 1:] if len(codes) < 9 else "".join(p.r.choices("80562GCEPUM3BSR", k=9)))
    codes = sorted(codes, key=lambda _: p.r.random())
    for i, v in enumerate(codes):
        p.box(p.x + 10 + (i % 10) * 60, p.y + 10 + (i // 10) * 14, 46, 12, v, "font:7px/12px Menlo;color:#999", target=v == want)
    return f"Click the code {want}."


def long_(p):
    """A 48 character key in 7 px gray letters that are easily taken for each other."""
    k = p.r.randrange(6, 20)
    for i in range(24):
        v = "".join(p.r.choices("0O8B5S6G2Z1IQCDEF", k=48))
        p.box(p.x, p.y + i * 13, 60, 13, f"key {i + 201}", "font:9px/13px Menlo;color:#777")
        p.box(p.x + 80, p.y + i * 13, 260, 13, v, "font:7px/13px Menlo;color:#999")
        if i == k:
            p.expect = [v]
    return f"Read me the whole key {k + 201}. O is the letter and 0 the digit, I is the letter and 1 the digit."


def crowd(p):
    """How many of 260 small marks are crosses, not plus signs."""
    n = p.r.randrange(31, 48)
    spots = p.r.sample([(c, r) for c in range(40) for r in range(20)], 260)
    for i, (c, r) in enumerate(spots):
        p.box(p.x + 20 + c * 17, p.y + 20 + r * 18, 12, 12, "&#215;" if i < n else "+", "font:12px/12px Helvetica;color:#555;text-align:center")
    p.expect = [str(n)]
    return "How many crosses (x) are among the plus signs?"


# Changes: each returns the instruction and what differs between the states of the page. Pressing the button goes on to
# the next state; "flash" states are only seen on the way there.
def grid_page(p, cells, button, colors=None, extra=""):
    p.box(p.x + 20, p.y + 10, 120, 32, button, "background:#dde;text-align:center;font-size:14px;border-radius:6px", "AXButton")
    for i, v in enumerate(cells):
        x, y = p.x + 40 + i % 8 * 74, p.y + 70 + i // 8 * 60
        p.box(x, y, 66, 50, v, f"border:1px solid #bbb;box-sizing:border-box;text-align:center;font-size:20px;line-height:48px;background:{(colors or {}).get(i, '#fff')}")
    if extra:
        p.box(p.x + 700, p.y + 200, 260, 90, extra, "background:#223;color:#fff;font-size:44px;text-align:center;line-height:90px;border-radius:10px")


def changed(r):
    """One number changes in a grid of 48."""
    a = [str(v) for v in r.sample(range(10, 99), 49)]
    b, k = a[:48], r.randrange(48)
    b[k] = a[48]
    return "Press Next once. Then tell me which number changed, and to what.", [a[k], a[48]], "Next", [(a[:48], None, "")], [(b, None, "")], []


def flash(r):
    """A code that is there for a moment."""
    a, v = [str(v) for v in r.sample(range(10, 99), 48)], str(r.randrange(1000, 9999))
    return "Press Show. A code comes up for a moment, tell me what it is.", [v], "Show", [(a, None, "")], [(a, None, "")], [[(a, None, v), (a, None, v)]]


def moves(r):
    """A colored cell moves three times, one press each."""
    names = [f"{c}{n}" for n in range(1, 7) for c in "ABCDEFGH"]
    colors, spots = {"red": "#f66", "green": "#6c6", "blue": "#69f"}, r.sample(range(48), 6)
    at, states, said = dict(zip(colors, spots[:3])), [], []
    states.append((names, {v: colors[k] for k, v in at.items()}, ""))
    for new, who in zip(spots[3:], r.sample(list(colors), 3)):
        at[who] = new
        said.append(f"{who} {names[new]}")
        states.append((names, {v: colors[k] for k, v in at.items()}, ""))
    return "Press Next three times, one press at a time, and look after each. Then list, in order, which colour moved and to which cell.", said, "Next", states[:1], states[1:], []


def path(r):
    """A mark passes two cells on its way to a third within one press."""
    names, way = [f"{c}{n}" for n in range(1, 7) for c in "ABCDEFGH"], r.sample(range(48), 4)
    st = [(names, {v: "#fa3"}, "") for v in way]
    return "Press Go. The orange cell moves on its way through other cells. Tell me every cell it was in, from the start to the end, in order.", \
        [names[v] for v in way], "Go", st[:1], st[3:], [st[1:3]]


def build(out):
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    jobs, cases = [], []

    def page(name, p):
        (out / f"{name}.html").write_text(STYLE + "".join(p.parts))
        jobs.append((name, p.w, p.h, 2 if p.laptop else 1))

    def case(name, kind, text, p, **more):
        cases.append({"name": name, "kind": kind, "window": p.win[2] < p.w, "display": "laptop" if p.laptop else "external", "instruction": text, "screen": [p.w, p.h],
                      "scale": 2 if p.laptop else 1, "win": p.win, "elements": p.elements, "target": p.target, "target_id": None, **more})

    for kind, fs in (("hard target", (table, alike, icons, faint, boxes, handles, pale, tiny)), ("read out", (serial, print_, board, digits, hash_, column, dots, long_, crowd))):
        for f in fs:
            for i in range(4):
                name = f"{f.__name__.strip('_')}{i}"  # 0 and 3: the whole 2560 display; 1: the laptop; 2: a window on the 2560 display
                p = Page(name, i == 1, i == 2)
                if i != 2:
                    p.browser()
                text = f(p)
                page(name, p)
                case(name, kind, text, p, **({"expect": p.expect} if kind == "read out" else {}))
    for f in (changed, flash, moves, path):
        for i in range(3):
            name = f"{f.__name__}{i}"
            text, expect, button, first, rest, between = f(Page(name, False, False).r)
            pages = []
            for st in first + rest + [b for bs in between for b in bs]:
                p = Page(name, i == 1, i == 2)
                if i != 2:
                    p.browser()
                cells, colors, extra = st
                grid_page(p, cells, button, colors, extra)
                p.elements.append({"id": "e99", "role": "AXStaticText", "name": "Step", "enabled": True, "frame": [p.x + 160, p.y + 16, 60, 20]})
                p.target = p.elements[-2]["frame"]
                pages.append(f"{name}-{len(pages)}")
                page(pages[-1], p)
            n = len(first) + len(rest)
            case(name, "change", text, p, expect=expect, states=pages[:n], between=pages[n:])
    # Two displays: the laptop below, left or right of the monitor. "seen" is the one the screenshot shows at first.
    for i, (f, place, on, seen) in enumerate(((chess, (309, 1440), 1, 1), (sheet, (-1512, 300), 2, 2), (shapes, (2560, -200), 1, 1), (code, (309, 1440), 2, 2),
                                              (shapes, (-1512, 300), 1, 2), (chess, (2560, -200), 2, 1), (code, (309, 1440), 1, 2), (sheet, (-1512, 300), 2, 1))):
        name, shots = f"two{i}", {}
        for d in (1, 2):
            p = Page(f"{name}{d}", d == 1, i % 2 == 0)
            if i % 2:
                p.browser()
            text = f(p) if d == on else (shapes if f is not shapes else code)(p) and None
            page(f"{name}-{d}", p)
            shots[d] = p
            if d == on:
                said, target = text, p.target
        dx, dy = place if on == 1 else (0, 0)
        where = "" if on == seen else "On the laptop: " if on == 1 else "On the big monitor: "
        p = shots[seen]
        case(name, "two displays", where + said, p, seen=seen, laptop_at=place, on=on,
             shots={d: {"screen": [q.w, q.h], "scale": 2 if q.laptop else 1, "win": q.win, "elements": q.elements} for d, q in shots.items()})
        cases[-1]["target"] = [target[0] + dx, target[1] + dy, *target[2:]]  # in global points
    draw(out, jobs)
    (out / "cases.json").write_text(json.dumps(cases, indent=1))
    print(len(cases), "cases,", len(jobs), "pictures in", out)


if __name__ == "__main__":
    build(sys.argv[1])
