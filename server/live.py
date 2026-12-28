"""What runs over the screen by itself, a loop or a page: what the planner is told, and its steps that start, change and end one."""
import json
import re
from pathlib import Path

from quote import quote
from safety import RISKY_TEXT, needs_review

LOOP = Path(__file__).with_name("loop.html").read_text()
MAX_PAGE = 100_000
SNAPSHOT_TIMEOUT = 2.0
OWN = ("wish", "loop", "page")  # of a live step, only for the server: the client gets them as part of "html"
INPUTS = {"hands", "screen", "moving", "text", "pointer", "sound", "heard", "seen"}
KINDS = re.compile(r"click|move|scroll|drag|press|key:.+")

TEXT = """{"action":"loop","look":[x,y,w,h],"in":[x,y,w,h],"do":"click"} starts a ready loop on the Mac that sees 60 pictures a second and acts at once, without asking you, until you or the user end it. Use it whenever something has to be done again and again, or as soon as something shows or moves, and it can be said as: look for this, do that. What stands still and is done once goes with ordinary steps. It is short, so it starts seconds before anything you could write yourself: put it first in the plan and write its fields in this order.
"look" is the box tight around the thing in your screenshot, or the id of an element: the loop learns from it how the thing looks and finds it wherever it is, also several of them, and tells it from what looks like it in your screenshot; "turns":true when it can also stand at another angle. For a thing that is not on the screen yet: "look":{"color":[r,g,b],"size":[w,h]}. "in" is the part of the screen where it can be; leave it out for the whole screen; choose it so that nothing else that looks the same is in it.
"do" on the thing itself: "click" each one as it shows, "move" keeps the pointer on it, "hold" keeps the pointer on it with the button held. Or rules with steps of yours: "do":[{"when":"y>400","step":{"action":"click","x":10,"y":10}}, ...]: "when" is "seen", "gone", or x, y, w or h of the thing (x and y are its middle, in pixels of your screenshot) with < or > and a number; the step is repeated as long as that is so, faster by itself while it is not enough and slower when it is too much; "every" (ms) fixes the pace, only for when the user or the screen names one. End the plan with {"action":"watch","ms":2000}: your next turn then shows whether it does what was asked, and a new order corrects it. While it runs, look again and again with {"plan":[{"action":"watch","ms":4000}]}: that does not stop it, and you also get pictures of the last things it clicked. Correct it as soon as it takes a wrong thing. Say done only when what the user wanted is reached, and end the loop first; that it runs is not enough.
Never let a loop or a page send, delete, buy or pay: that takes a step of yours. The loop clicks a thing up to 3 times when it does not react, then leaves it alone. When things that look different fit "look", it clicks nothing and asks you; "all":true takes them all.
When nothing was left to do for "gone_ms" (1500 if you leave it out, which is right for a thing that is always there; longer only when it comes with gaps) you get a turn: look, and go on yourself with what is left, or say done; meanwhile it looks for 10 s more. It ends by itself, with a turn for you, when what it does changes nothing, or after "ms" if you give it. {"action":"loop"} without "look" ends it; a new loop replaces it.

{"action":"page","title":"Following your hand","how":"Two fingers draw","uses":["hands"],"steps":[],"html":"<canvas ...>"}, in this order, shows a page of your own over the whole screen: transparent, always on top, clicks go through it. Use it for what has to react or move at once and the loop cannot do: following the user's hand through the camera, sounds, words, time, counters, effects, games, drawing that moves, several things at once, and to count or time what comes and goes on the screen: "watch" gives you 12 pictures once and misses what is short, the page sees every one. When each thing has to be read or judged and is gone after a few seconds, write a page that reads it and decides by a rule. When the loop does all there is to do, write no page. While a loop runs, the page has to do better than it for 4 s, or the loop goes on; the page's log says which. The screen does not wait for you: you need 5 to 20 s for an answer, so what is faster than that is over before your steps come. The page has to do it all, also to press the start, to go on after what you cannot foresee, and to begin again when it is over. When you must see it running to write the page, start it, then write the page from the next picture at once. A step of the page shows in its pictures about 0.05 s later: so send all steps of one move at once, do not wait for the screen between them, and decide ahead from what it already shows of what comes next. The picture is right, not what the page remembers: it reads everything anew from each picture, checks after each move that the picture shows what it expected, and when it does not, logs what differs with page.log and goes on from the picture. End the plan that starts such a page with {"action":"watch","ms":4000}: your next turn then has 12 pictures and the log. Correct what goes wrong with "change" while it goes on, and look again, until it does it well; if it is over too soon, correct the page and start it again. "title" (what goes on, 2 to 4 words) and "how" (what the user does, at most 5 words) stand in moonwalk's bar at the top centre, 300 wide and 80 high: keep that place free and write no title, hint or state of your own. "uses" names the inputs of the page. It goes on after your reply until {"action":"page","html":""} ends it; a new page replaces it. Write only what goes into <body>, as short as you can, in plain JS, no external URLs. It covers the whole screen, innerWidth x innerHeight, and every place in it is in the pixels of your screenshot; use bright colours with a dark edge, as anything can be behind it. It has:
page.on("hands", hands => {}) 30 times a second once the camera sees something, also with [] when no hand is in view. Each hand, already smoothed and mirrored like a mirror, in page pixels: {id, side:"left"|"right", x, y (index fingertip), up:{thumb,index,middle,ring,little} (true when stretched), count (stretched fingers), pinch (thumb and index tips together), open, fist, size (wrist to middle knuckle), joints:{wrist:[x,y], thumb:[[x,y] x4], index, middle, ring, little (knuckle to tip)}}
page.on("screen", s => {}, {region:[x,y,w,h], width:64}) that part of the screen without this page, 60 times a second, also while nothing changes: {t (ms), light (0 to 1) and color [r,g,b] (the average of the part), changed (share of it that differs from the picture before), w, h, rgb (w*h*3 bytes, row by row)}. Choose the region just around what counts. The first picture shows how it is before anything happens, so take it as the start and count already the first thing that differs from it
page.on("moving", things => {}, {region:[x,y,w,h]}) what moves there now, each thing by itself: {id, x, y, w, h, color [r,g,b]}, the same id while it moves
page.on("text", lines => {}, {region:[x,y,w,h]}) the text that stands there, a few ms after it shows and again with each new picture: [{text, x, y, w, h}], a line each; spaces can be missing
page.follow([x,y,w,h], b => {}) follows the thing that is there now: b is its box {x,y,w,h} in page pixels, null while it is out of sight
page.on("pointer", p => {}) the mouse pointer {x,y,down}. page.on("sound", v => {}) how loud it is in the room, 0 silent, 0.5 normal speech, 1 very loud. page.on("heard", (text, done) => {}) what is being said, the whole sentence so far; done when it is over
page.look({id, wish:"one sentence", answers:["word", ...], from:"screen"|"camera", region:[x,y,w,h]}) has you look yourself, for what only you can tell: what a thing is, what somebody does, what a text means; without "wish" it ends. At most 2 at once. page.on("seen", ({id, answer, at, now, error}) => {}) gives each new answer 1 to 2 s after it happened (at and now are times of performance.now()), so never use it for what has to move with the user. "answers":["number"] is a count, which comes as it grows: ask for the count so far. page.look({id, ask:"What did it say?"}) asks once about the last 10 s of the screen. Put "seen" in "uses"
page.draw(key, x, y, {color, width, erase:false}) adds a point to the line of that key; page.lift(key) ends it, so the next draw begins a new line; page.clear() removes all lines. Use these for user drawing. Use erase:true to erase along a stroke. Call page.lift when a hand disappears or changes between drawing and erasing. Clear with page.clear(), also for a clear gesture. A custom canvas can register page.on('clear', () => {}) to clear its ink and reset stroke state. Clear also reaches registered heard handlers, an overridden page.clear, or a top-level clear function. Keep the diagram on a separate canvas. The host handles the final voice command "clear" and provides a native Clear marks button. HTML buttons cannot receive mouse clicks on this page. For a gesture button, test the fingertip coordinates and trigger once per gesture entry. Use {"action":"page","clear":true} to clear marks without replacing the page. Each planner turn requests current page pixels and a separate drawing layer. Acknowledge visible marks before explaining them. If the snapshot is missing, say that current marks are unavailable. Never claim that drawing is recorded.
page.act({"action":"click","x":10,"y":10}) does a step of yours at once in the same pixels: click, move, scroll (dx, dy), drag, press and release (a held mouse button), key (keys). Name the kinds it may use in "steps", keys with the key, such as ["click","key:right"]; others are refused, and so is what goes beyond 100 keys or 60 clicks a second
page.tell(text) gives you a new turn with that text, page.end() ends the page. A page runs on after you reply done. What is to go on, such as a game you play for the user, runs until it is over or the user says stop: never end it only to finish. page.log(...) keeps a line for you: your next turn has the last 20
To change a page that is running, answer {"action":"page","change":[["old","new"], ...]}: each old is a piece of the page's text that is in it once, new takes its place. The page starts again with it, its lines stay. Send a whole new "html" only when most of it changes."""

WRITTEN = re.compile(r'"action"\s*:\s*"page"\s*,\s*"title"\s*:\s*("(?:[^"\\]|\\.)*")\s*,\s*"how"\s*:\s*("(?:[^"\\]|\\.)*")\s*,\s*'
                     r'"uses"\s*:\s*(\[[^\]]*\])')
CHANGED = re.compile(r'"action"\s*:\s*"page"\s*,\s*"change"\s*:\s*\[')


def words(value, key):
    if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
        raise ValueError(f"{key} must be a list of names")
    return value


def parse(obj):
    """The fields of a live step. Raises ValueError."""
    if obj.get("clear") is True:
        return {"action": "live", "html": "", "clear": True}
    if (change := obj.get("change")) is not None:
        if not isinstance(change, list) or not change or not all(
                isinstance(c, list) and len(c) == 2 and all(isinstance(t, str) for t in c) and c[0] for c in change):
            raise ValueError('change must be a list of ["old", "new"]')
        return {"action": "live", "change": change}
    html = obj.get("html")
    if not isinstance(html, str) or len(html) > MAX_PAGE:
        raise ValueError(f"page needs html of at most {MAX_PAGE} characters")
    if not html.strip():
        return {"action": "live", "html": ""}
    uses = [u for u in words(obj.get("uses", []), "uses") if u in INPUTS]
    steps = [k for k in words(obj.get("steps", []), "steps") if k != "release"]  # goes with press, needs no name
    if bad := [k for k in steps if not KINDS.fullmatch(k)]:
        raise ValueError(f'a page may not do {bad[0]}: name click, move, scroll, drag, press or "key:right"')
    return {"action": "live", "title": str(obj.get("title") or "")[:60], "how": str(obj.get("how") or "")[:60],
            "uses": uses, "steps": steps, "html": html}


WHEN = re.compile(r"seen|gone|[xywh]\s*[<>]\s*-?\d+(\.\d+)?")
TITLES = {"click": "Clicking", "move": "Following", "hold": "Holding"}


def numbers(v, n):
    return isinstance(v, list) and len(v) == n and all(isinstance(x, (int, float)) and not isinstance(x, bool) for x in v)


def loop(obj):
    """The fields of a loop step, with its places still in pixels. Raises ValueError."""
    look, area, do = obj.get("look"), obj.get("in"), obj.get("do", "click")
    if look is None:
        return {"action": "live", "html": ""}
    if not isinstance(look, str) and not numbers(look, 4) and not (
            isinstance(look, dict) and numbers(look.get("color"), 3) and numbers(look.get("size"), 2)):
        raise ValueError('a loop needs "look": [x,y,w,h], an element id, or {"color":[r,g,b],"size":[w,h]}')
    if area is not None and not isinstance(area, str) and not numbers(area, 4):
        raise ValueError('"in" of a loop must be [x,y,w,h]')
    order = {"look": look, **({"in": area} if area else {}), "do": do}
    for k in ("gone_ms", "ms"):
        if isinstance(v := obj.get(k), (int, float)) and v > 0:
            order[k] = v
    for k in ("all", "turns"):
        if obj.get(k) is True:
            order[k] = True
    steps = ["press" if do == "hold" else do, "move"]
    if isinstance(do, list) and do:
        steps, order["do"] = [], []
        for rule in do:
            when, step = (rule.get("when"), rule.get("step")) if isinstance(rule, dict) else (None, None)
            if not isinstance(when, str) or not WHEN.fullmatch(when.strip()) or not isinstance(step, dict):
                raise ValueError('a rule of a loop is {"when":"y>400","step":{...}}, with "when" seen, gone, or x, y, w or h, < or > and a number')
            kind = "key:" + "+".join(words(step.get("keys"), "keys")) if step.get("action") == "key" else str(step.get("action"))
            if not KINDS.fullmatch(kind):
                raise ValueError(f"a loop may not do {kind}: use click, move, scroll, drag, press or key")
            steps.append(kind)
            order["do"].append({"when": when.strip(), "step": step, **({"every": rule["every"]} if isinstance(rule.get("every"), (int, float)) else {})})
    elif not isinstance(do, str) or do not in TITLES:
        raise ValueError('"do" of a loop is "click", "move", "hold" or a list of rules')
    return {"action": "live", "title": str(obj.get("title") or TITLES.get(str(do), "Watching"))[:60], "how": "", "uses": [], "steps": steps, "loop": order}


def placed(order, view, elements, picture):
    """The order with elements as places and the picture of the thing. Raises ValueError, also when it would press what
    sends, deletes or pays."""
    def check(x, y):
        x, y = view.x + x * view.sx, view.y + y * view.sy
        under = [e for e in elements.values() if len(f := e.get("frame") or []) == 4 and 0 <= x - f[0] <= f[2] and 0 <= y - f[1] <= f[3]]
        name = str(min(under, key=lambda e: e["frame"][2] * e["frame"][3]).get("name") or "") if under else ""
        if RISKY_TEXT.search(name):
            raise ValueError(f"a loop may not press {quote(name[:60])}: do that with a step of your own")

    def box(v):
        if not isinstance(v, str):
            return v
        if len(frame := (elements.get(v) or {}).get("frame") or []) != 4:
            raise ValueError(f"no element {v} with a place on screen now")
        return view.pixels(frame)
    order = {**order, **{k: box(order[k]) for k in ("look", "in") if k in order}}
    if isinstance(order["do"], list):
        order["do"] = [dict(r) for r in order["do"]]
        for r in order["do"]:
            if r["step"]["action"] != "key" and not numbers([r["step"].get("x"), r["step"].get("y")], 2):
                x, y, w, h = box(r["step"].get("target") if isinstance(r["step"].get("target"), str) else "")
                r["step"] = {**r["step"], "x": x + w // 2, "y": y + h // 2}
            if needs_review(r["step"]):
                raise ValueError("a loop may not press these keys: do that with a step of your own")
            if r["step"]["action"] in ("click", "press"):
                check(r["step"]["x"], r["step"]["y"])
    if isinstance(order["look"], list):
        if order["do"] in ("click", "hold"):
            x, y, w, h = order["look"]
            check(x + w / 2, y + h / 2)
        order["look"] = picture(order["look"], order.get("in"))
    return order


def fill(step, page, view, screen, elements=None, picture=None, wish=None):
    """The step as the client gets it, with the page's size in pixels of `view`: a change applied to `page`, the step
    that runs; a loop as the page that carries it out; a page beside the loop that runs, which has to do better first.
    `picture` gives what a loop learns its thing from, out of the picture the planner saw. `wish` is another one once the user
    said something new, and None when the loop has nothing left to do: then a page takes its place at once. Raises ValueError."""
    if step.get("action") != "live" or step.get("html") == "" or step.get("clear"):
        return step
    here = {"size": size(view, screen), "corner": corner(view, screen)}
    order = step.pop("loop", None)
    if order:
        (x, y), (w, h) = here["corner"], here["size"]
        order = {"in": [x, y, w, h], **placed(order, view, elements or {}, picture), "screen": [x, y, w, h]}
        a, b, c, d = order["in"]
        x0, y0, x1, y1 = max(x, a), max(y, b), min(x + w, a + c), min(y + h, b + d)
        if min(x1 - x0, y1 - y0) < 2:
            raise ValueError('"in" of a loop is not on the screen')
        order["in"] = [x0, y0, x1 - x0, y1 - y0]
        return {**step, **here, "wish": wish, "loop": order, "html": written(order)}
    beside = page if page and "loop" in page and page["wish"] == wish is not None else None
    if change := step.pop("change", None):
        html = page and (page.get("page") if "loop" in page else page["html"])
        if not html:
            raise ValueError("no page is running to change; send a whole one")
        for old, new in change:
            if html.count(old) != 1:
                raise ValueError(f"{quote(old[:80])} is in the page {html.count(old)} times, not once")
            html = html.replace(old, new)
        step |= {k: page[k] for k in ("title", "how", "uses", "steps")} | {"html": html, "keeps": True}
        step |= {k: page[k] for k in ("size", "corner") if k in page}
    else:
        step |= here
    if beside:
        if any(step[k] != beside[k] for k in here):
            raise ValueError('the loop that runs was made for another picture: end it with {"action":"loop"} before the page')
        step |= {"wish": wish, "loop": beside["loop"], "page": step["html"], "html": written({**beside["loop"], "page": step["html"]}),
                 "steps": step["steps"] + [k for k in beside["steps"] if k not in step["steps"]]}
    return step


def written(order):
    return LOOP.replace("/*ORDER*/null", json.dumps(order).replace("</", "<\\/"))


def size(view, screen):
    return [round(screen["width"] / view.sx), round(screen["height"] / view.sy)]


def corner(view, screen):
    """The screen's top left corner in pixels of `view`, which can show the front window only."""
    return view.pixels([screen.get("x", 0), screen.get("y", 0)])


def places(view, screen, page):
    """What a turn says of the places in a page when its picture is the front window only, or not the one the page
    was written for."""
    (w, h), (x, y) = size(view, screen), corner(view, screen)
    note = f" In a page and a loop, too, places are pixels of this picture; the whole screen is x {x} to {x + w} and y {y} to {y + h}." if x or y else ""
    if page and (was := page.get("corner")) and was != [x, y]:
        note += f" The page that runs was written for an earlier picture: its places are those here plus ({was[0] - x}, {was[1] - y})."
    return note


def early(text):
    """What is known of the page in a reply that is still being written, for the client; None before that."""
    if CHANGED.search(text):
        return {"type": "live.plan", "changing": True}
    if not (m := WRITTEN.search(text)):
        return None
    try:
        title, how, uses = map(json.loads, m.groups())
    except ValueError:
        return None
    return {"type": "live.plan", "title": title, "how": how, "uses": [u for u in uses if u in INPUTS]}


def name(state, page=None):
    return f"Your {'loop' if page and 'loop' in page and 'page' not in page else 'page'} {quote(state.get('title', ''))}"


def note(state, log="", page=None):
    """What each planner turn says of what runs."""
    seen = "" if state.get("ready") else "; it has not seen a hand yet"
    lost = "; the hand is out of view" if state.get("lost") else ""
    refused = f"; refused: {state['refused']}" if state.get("refused") else ""
    return f"{name(state, page)} runs{seen}{lost}{refused}." + (f" The last lines of its log:\n{log}" if log else "")


def ended(state):
    """The turn for a page that failed by itself."""
    why = state.get("why") or "it stopped"
    fix = (" Offer to open the camera settings (open_app System Settings, then Privacy & Security, Camera)."
           if "camera" in why else "")
    return f"{name(state)} ended: {why}. Tell me in one short line.{fix}"


def check_snapshot(value):
    import base64
    import io
    import math

    import av

    if not isinstance(value, dict) or value.get("status") not in ("ok", "closed", "changed", "unavailable"):
        raise ValueError
    if value["status"] != "ok":
        return
    if not isinstance(value.get("generation"), str) or value.get("marks") not in ("visible", "empty", "cleared"):
        raise ValueError
    if not numbers(value.get("size"), 2) or not numbers(value.get("corner"), 2):
        raise ValueError
    if not all(math.isfinite(n) for n in value["size"] + value["corner"]) or min(value["size"]) <= 0:
        raise ValueError
    if value["marks"] == "visible" and not value.get("ink"):
        raise ValueError
    for key in ("jpeg", "ink") if value.get("ink") else ("jpeg",):
        if not isinstance(data := value.get(key), str) or len(data) > 900_000:
            raise ValueError
        try:
            raw = base64.b64decode(data, validate=True)
            if not raw.startswith(b"\xff\xd8"):
                raise ValueError
            with av.open(io.BytesIO(raw)) as source:
                codec = source.streams.video[0].codec_context
                if min(codec.width, codec.height) < 1 or max(codec.width, codec.height) > 1280:
                    raise ValueError
                next(source.decode(video=0))
        except Exception as error:
            raise ValueError from error


def snapshot_content(snapshot, state):
    """Labels current page pixels separately from the desktop and from the ink layer."""
    from claude_cli import image

    status = snapshot.get("status")
    if status != "ok" or not state.get("on") or snapshot.get("generation") != state.get("generation"):
        status = "closed" if not state.get("on") else status if status != "ok" else "changed"
        return [{"type": "text", "text": f"Current live page snapshot: {status}. No current page pixels are attached. "
                 "Do not infer current marks from earlier images. State this limit if asked about marks."}]
    marks = snapshot["marks"]
    text = (f"Current live page with its drawing layer follows. Drawing layer: {marks}. "
            f"Page coordinates: size {snapshot['size']}, corner {snapshot['corner']}. "
            "Page image pixels are separate from desktop action coordinates. Scale them to the page size before adding its corner. "
            "These images contain only Moonwalk's page, even when another app is frontmost. "
            "The desktop screenshot can omit this page. Gray replaces transparent areas. "
            "Use these current images for questions about the page. Do not use earlier page images. ")
    text += ("A second image shows only drawing marks from page.draw. Use it to distinguish marks from the page diagram. "
             "Acknowledge the visible marks and describe their positions before explaining them. Do not invent their meaning."
             if marks == "visible" else
             "The tracked drawing layer has no marks. Say whether this layer is empty or cleared when asked. "
             "Inspect the page image for marks on custom canvases. Their origin is not tracked. State any uncertainty about their origin.")
    blocks = [{"type": "text", "text": text}, image(snapshot["jpeg"])]
    if marks == "visible":
        blocks += [image(snapshot["ink"])]
    return blocks
