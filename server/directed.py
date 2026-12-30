"""Instructions that name everything they need run here, without a model call: open an app, click a control by its name,
open a link or tab by its name, find on page, zoom, scroll, tabs, navigation, save, undo and copy, in English or Spanish.

parse() is strict: it returns None unless it understands every word, and the planner then gets the instruction. run()
stops at the first thing that is not certain and tells the planner what was already done."""
import asyncio
import re
import time

from observation import CHANGE_TIMEOUT_S, UNCHANGED, UNCONFIRMED, Observation, no_change
from safety import needs_review

SHORTCUTS = {name: phrases.split("|") for name, phrases in {
    "new_tab": "new tab|open a new tab|open new tab|nueva pestaña|abre una nueva pestaña|abre una pestaña nueva",
    "close_tab": "close tab|close this tab|close the tab|close the current tab|cierra la pestaña|cierra esta pestaña",
    "reopen_tab": "reopen tab|reopen the last tab|reopen closed tab|reopen the closed tab|reabre la pestaña",
    "next_tab": "next tab|go to the next tab|switch to the next tab|siguiente pestaña",
    "previous_tab": "previous tab|go to the previous tab|switch to the previous tab|pestaña anterior",
    "reload": "reload|refresh|reload the page|reload this page|refresh the page|refresh this page|recarga|recarga la página",
    "back": "back|go back|go back a page|previous page|vuelve|vuelve atrás|atrás|página anterior",
    "forward": "forward|go forward|next page in history|adelante|ve adelante",
    "address_bar": "focus the address bar|go to the address bar",
    "save": "save|save it|save this|save the file|save the document|guarda|guardar|guárdalo",
    "undo": "undo|undo that|undo it|deshacer|deshaz|deshaz eso",
    "redo": "redo|redo that|rehacer|rehaz",
    "copy": "copy|copy that|copy it|copy this|copy the selection|copia|copia eso|cópialo",
    "select_all": "select all|select everything|selecciona todo",
    "paste": "paste|paste it|paste that|pega|pegar|pégalo",
}.items()}
BY_PHRASE = {p: name for name, ps in SHORTCUTS.items() for p in ps}
# "press command S" is that shortcut by name. Those that close or quit something are left out: the planner's are held.
SPELLED = re.compile(r"(?:press|hit|pulsa) (?:cmd|command|⌘)[ +-]*([a-z])", re.I)
BY_LETTER = {"t": "new_tab", "r": "reload", "s": "save", "z": "undo", "c": "copy", "v": "paste", "a": "select_all"}
ZOOM = {"zoom in": "in", "zoom out": "out", "reset zoom": "reset", "reset the zoom": "reset", "actual size": "reset",
        "zoom in a bit": "in", "zoom in a little": "in", "zoom in more": "in", "zoom in again": "in",
        "zoom out a bit": "out", "zoom out a little": "out", "zoom out more": "out", "zoom out again": "out",
        "acerca": "in", "aleja": "out", "acércate": "in", "aléjate": "out"}
SCROLL = {"down": (0, 600), "up": (0, -600), "right": (600, 0), "left": (-600, 0),
          "abajo": (0, 600), "arriba": (0, -600), "derecha": (600, 0), "izquierda": (-600, 0)}
KEY_PHRASES = {
    "cut": ["cmd", "x"], "cut it": ["cmd", "x"], "cut that": ["cmd", "x"],
    "corta": ["cmd", "x"], "cortar": ["cmd", "x"], "córtalo": ["cmd", "x"],
    "bold": ["cmd", "b"], "make it bold": ["cmd", "b"], "toggle bold": ["cmd", "b"], "negrita": ["cmd", "b"],
    "italic": ["cmd", "i"], "make it italic": ["cmd", "i"], "italicize": ["cmd", "i"],
    "toggle italic": ["cmd", "i"], "cursiva": ["cmd", "i"],
    "scroll to top": ["cmd", "up"], "scroll to the top": ["cmd", "up"],
    "go to top": ["cmd", "up"], "go to the top": ["cmd", "up"],
    "scroll to bottom": ["cmd", "down"], "scroll to the bottom": ["cmd", "down"],
    "go to bottom": ["cmd", "down"], "go to the bottom": ["cmd", "down"],
    "scroll to the end": ["cmd", "down"], "scroll to the top of the page": ["cmd", "up"], "scroll to the bottom of the page": ["cmd", "down"],
    "scroll to the end of the page": ["cmd", "down"],
    "minimize": ["cmd", "m"], "minimize this": ["cmd", "m"], "minimize window": ["cmd", "m"], "minimize this window": ["cmd", "m"],
    "minimize the window": ["cmd", "m"], "minimiza": ["cmd", "m"], "minimiza la ventana": ["cmd", "m"],
    "hide": ["cmd", "h"], "hide app": ["cmd", "h"], "hide this app": ["cmd", "h"], "hide the app": ["cmd", "h"],
}
HIDE = re.compile(r"(?:hide|oculta)(?: the)? (.+)", re.I)
PRESS = {"enter": "return", "return": "return", "escape": "escape", "tab": "tab", "space": "space"}
ROLES = {"button": {"AXButton", "AXMenuButton", "AXPopUpButton"}, "link": {"AXLink"}, "checkbox": {"AXCheckBox", "AXSwitch"},
         "switch": {"AXSwitch", "AXCheckBox"}, "field": {"AXTextField", "AXTextArea", "AXComboBox"}, "tab": {"AXRadioButton", "AXTab"},
         "botón": {"AXButton", "AXMenuButton", "AXPopUpButton"}, "enlace": {"AXLink"}}
CLICKABLE = set().union(*ROLES.values()) | {"AXMenuItem", "AXDisclosureTriangle"}
POLITE = re.compile(r"^(?:(?:hey|ok|okay|alright|all right|so|well|um|uh|er|yeah|yep|please|just|and|now|moonwalk|can you|could you|"
                    r"would you|i want you to|go ahead and|por favor|porfa)[, ]+)+"
                    r"|[, ]+(?:please|now|thanks|thank you|thats all|that's all|por favor|porfa)$", re.I)
# Sites "open youtube" names, opened with open_url without a model call.
SITES = {"excalidraw": "https://excalidraw.com", "excalibur": "https://excalidraw.com",  # what speech hears
         "youtube": "https://www.youtube.com", "gmail": "https://mail.google.com", "google": "https://www.google.com",
         "github": "https://github.com", "reddit": "https://www.reddit.com", "chatgpt": "https://chatgpt.com",
         "x": "https://x.com", "twitter": "https://x.com", "claude": "https://claude.ai",
         "google calendar": "https://calendar.google.com", "calendar": "https://calendar.google.com",
         "google docs": "https://docs.google.com", "docs": "https://docs.google.com",
         "google drive": "https://drive.google.com", "drive": "https://drive.google.com"}
BROWSERS = r"google chrome|chrome|safari|arc|firefox|brave|microsoft edge|edge"
SITE = re.compile(r"(?:open|go to|visit|load|navigate to|take me to|pull up|bring up|abre)(?: up)? (?:the )?(?P<site>.+?)"
                  r"(?: (?:website|site|page|web ?site|homepage))?(?: (?:in|on) (?:a )?new tab)?"
                  rf"(?: (?:in|on|using) (?P<browser>{BROWSERS}))?(?: (?:in|on) (?:a )?new tab)?", re.I)
DOMAIN = re.compile(r"(?:https?://)?(?:[a-z0-9-]+\.)+[a-z]{2,}(?:/\S*)?", re.I)
# "switch screen", "look at my laptop screen", "the other monitor": which display the screenshots show.
SCREENS = {"other": "next", "next": "next", "another": "next", "main": "main", "laptop": "main", "built in": "main",
           "builtin": "main", "primary": "main", "external": "secondary", "second": "secondary", "secondary": "secondary"}
SCREEN = re.compile(r"(?:(?P<verb>switch|change|flip|move|go|look|jump|show me)(?: over)?(?: (?:to|at))? )?(?:the |my )?"
                    r"(?:(?P<which>other|next|another|main|laptop|built[ -]?in|primary|external|second|secondary) )?"
                    r"(?:screen|monitor|display)s?", re.I)
ORDINALS = {"first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8,
            "ninth": 9, "last": 9, "1st": 1, "2nd": 2, "3rd": 3, "4th": 4, "5th": 5, "6th": 6, "7th": 7, "8th": 8, "9th": 9}
TAB = re.compile(r"(?:(?:go|switch|jump|move) to |open |show )?(?:the )?"
                 rf"(?:(?P<nth>{'|'.join(ORDINALS)}) tab|tab (?:number )?(?P<num>[1-9]))"
                 rf"(?: (?:in|on) (?P<browser>{BROWSERS}))?", re.I)
FIND = re.compile(r"(?:find|search for|look for|busca)(?: the (?:words?|text|phrase)| la palabra| el texto)? (.+?) (?:on|in|en) (?:this|the|esta|la) (?:page|p[aá]gina)"
                  r"|find (?:on|in) (?:this |the )?page (.+)", re.I)
CLICK = re.compile(r"(?:click|press|tap|hit|haz clic en|pulsa)(?: on)?(?: the| el| la)? (.+)", re.I)
SCROLL_RE = re.compile(r"(?:scroll|desplaza|baja|sube)(?: (?:hacia )?(\w+))?(?: (?:a (?:bit|little)(?: more)?|some more|more|again|further)| un poco)?", re.I)
OPEN = re.compile(r"(?:open|launch|start|switch to|go to|bring up|pull up|switch over to|abre|[aá]breme|inicia|lanza)(?: up)? (.+)", re.I)
# "open Billing", "go to the Issues tab", "show the Battery settings": something that is on the screen, by its name.
PLACE = re.compile(r"(?:(?P<verb>open|go to|switch to|abre)(?: up)?|show(?= .+ (?:settings|tab)$))(?: (?:the|el|la))? "
                   r"(?P<name>.+?)(?: (?P<kind>settings|tab|page|section))?", re.I)
PLACES = {"AXLink", "AXRadioButton", "AXTab", "AXTabButton"}  # these show something else and change nothing
WITH_APP = [re.compile(r"(?:in|en) (?P<app>.+?)(?:, | )(?P<rest>(?:click|press|tap|hit|find|search|look|scroll|zoom|open a|new|close|reload|refresh|go|save|undo|redo|copy|"
                       r"select|haz|pulsa|busca|abre una|nueva|cierra|recarga|guarda|copia|acerca|aleja|baja|sube).*)", re.I),
            re.compile(r"(?:open|launch|switch to|go to|abre|inicia) (?P<app>.+?)(?:,? and(?: then)? |, then |, | y (?:luego )?)(?P<rest>.+)", re.I),
            re.compile(r"(?P<rest>.+) (?:in|en) (?P<app>[^,]+)", re.I)]


def words(s):
    return re.findall(r"\w+", s.lower())


def match_app(spoken, apps):
    """The installed app `spoken` names: the whole name, else the only one containing its words. The client resolves
    the name again with its own index, so a wrong guess here only costs the local path."""
    w = words(re.sub(r"^(?:the|my|el|la|mi) | (?:app|application)$", "", spoken.strip(), flags=re.I))
    if not w:
        return None
    names = {a: words(a) for a in apps}
    whole = [a for a, n in names.items() if n == w]
    part = [a for a, n in names.items() if any(n[i:i + len(w)] == w for i in range(len(n)))]
    return (whole or (part if len(part) == 1 else [None]))[0]


def clause(text):
    """One step for a single request that names no app, or None."""
    t = text.strip(" .!?,")
    low = t.lower()
    if low in BY_PHRASE:
        return {"action": "shortcut", "name": BY_PHRASE[low]}
    if low in KEY_PHRASES:
        return {"action": "key", "keys": list(KEY_PHRASES[low])}
    if (m := SPELLED.fullmatch(t)) and (name := BY_LETTER.get(m[1].lower())):
        return {"action": "shortcut", "name": name}
    if low in ZOOM:
        return {"action": "zoom", "dir": ZOOM[low]}
    if m := FIND.fullmatch(t):
        what = (m[1] or m[2]).strip(" \"'“”")
        return {"action": "find", "text": what} if what and len(what) <= 80 and what.lower() not in ("it", "that", "this", "something", "eso", "esto") else None
    if m := SCROLL_RE.fullmatch(low):
        way = m[1] or {"baja": "down", "sube": "up"}.get(low.split()[0])
        return {"action": "scroll", **dict(zip(("dx", "dy"), SCROLL[way]))} if way in SCROLL else None
    if m := CLICK.fullmatch(t):
        name = m[1].strip(" \"'“”")
        if low.split()[0] in ("press", "hit", "pulsa") and name.lower() in PRESS:
            return {"action": "key", "keys": [PRESS[name.lower()]]}
        role = None
        if (head := name.rsplit(" ", 1))[-1].lower() in ROLES and len(head) == 2:
            name, role = head[0].strip(" \"'“”"), head[1].lower()
        # "click it" parses too; no control has that name, so the planner gets it.
        return {"action": "click", "name": name, "role": role} if name and len(name) <= 60 else None
    return None


def clauses(text):
    """Steps for one request, or for several joined by "and" or "then", or None. The whole text is tried first, so a
    control named "Terms and Conditions" stays one name unless every part is a request by itself."""
    parts = [p for p in re.split(r",? and then |,? then |,? and |, | y luego | y ", text.strip(" .!?,")) if p.strip()]
    if len(parts) > 1 and all(steps := [clause(p) for p in parts]):
        return steps
    one = clause(text)
    return [one] if one else None


def bare(text):
    """The request without its polite words."""
    t = " ".join(text.split()).strip(" .!?")
    while (u := POLITE.sub("", t).strip(" ,")) != t:
        t = u
    return t


def place(text, elements, front):
    """The id of the link or tab that `text` asks to open by its whole name, or None unless exactly one enabled control has
    that name. In System Settings the places are buttons. Nothing that would be held for approval, and nothing in a frame of another site."""
    if not (m := PLACE.fullmatch(bare(text))):
        return None
    settings, kind = front.lower() == "system settings", (m["kind"] or "").lower()
    if kind == "settings" and not settings:
        return None  # "open the Bluetooth settings" elsewhere means another app
    roles = PLACES - {"AXLink"} if kind == "tab" else PLACES | {"AXButton"} if settings else PLACES
    whole = words(m["name"] + (f" {kind}" if kind else ""))
    hits = [i for i, e in elements.items() if (n := words(str(e.get("name") or ""))) and n in (words(m["name"]), whole)
            and (e.get("role") in CLICKABLE or e.get("role") in roles)]
    if len(hits) != 1 or not (e := elements[hits[0]]).get("enabled", True) or e.get("foreign") or e.get("role") not in roles:
        return None
    return None if needs_review({"action": "click", "target": hits[0]}, elements) else hits[0]


def parse(text, apps):
    """(app to have in front or None, steps), or None when the planner should handle `text`. `apps` are installed names."""
    t = bare(text)
    if not t or len(t) > 160:
        return None
    if (steps := clauses(t)) and not any(s["action"] == "click" and re.search(r" (?:in|en) ", s["name"]) for s in steps):
        return None, steps
    if (m := SCREEN.fullmatch(t)) and (m["verb"] or m["which"]):
        return None, [{"action": "switch_screen", "display": SCREENS.get((m["which"] or "").lower().replace("-", " "),
                                                                          "next")}]
    if m := TAB.fullmatch(t):  # cmd+1 to cmd+8, and cmd+9 for the last tab
        n = ORDINALS[m["nth"].lower()] if m["nth"] else int(m["num"])
        return (match_app(m["browser"], apps) if m["browser"] else None), [{"action": "key", "keys": ["cmd", str(n)]}]
    if (m := OPEN.fullmatch(t)) and (app := match_app(m[1], apps)):
        return app, []
    # A whole request that names one site, so "open youtube and search for cats" still goes to the planner.
    if (m := SITE.fullmatch(t)) and (url := site_url(m["site"])):
        browser = match_app(m["browser"], apps) if m["browser"] else None  # the client opens the app itself
        return None, [{"action": "open_url", "url": url, **({"app": browser} if browser else {})}]
    if (m := HIDE.fullmatch(t)) and (app := match_app(m[1], apps)):
        return app, [{"action": "key", "keys": ["cmd", "h"]}]
    for form in WITH_APP:
        if (m := form.fullmatch(t)) and (app := match_app(m["app"], apps)) and (steps := clauses(m["rest"])):
            return app, steps
    return (None, steps) if steps else None


def site_url(spoken):
    """The URL a spoken site names ("youtube", "youtube dot com", "news.ycombinator.com"), or None."""
    s = re.sub(r" dot ", ".", spoken.strip(" \"'").lower())
    if s in SITES:
        return SITES[s]
    if DOMAIN.fullmatch(s):
        return s if s.startswith(("http://", "https://")) else "https://" + s
    return None


def control(elements, name, role):
    """The one enabled control called `name`: its id, None when there is none yet, or "ambiguous"."""
    want = words(name)
    hits = [i for i, e in elements.items() if e.get("role") in (ROLES[role] if role else CLICKABLE)
            and words(str(e.get("name") or "")) == want]
    if len(hits) > 1:
        return "ambiguous"
    return hits[0] if hits and elements[hits[0]].get("enabled", True) else None


async def until(ok, s):
    end = time.monotonic() + s
    while not (v := ok()) and time.monotonic() < end:
        await asyncio.sleep(0.01)
    return v


DONE = {"new_tab": "Opened a new tab", "close_tab": "Closed the tab", "reopen_tab": "Reopened the tab", "next_tab": "Next tab",
        "previous_tab": "Previous tab", "reload": "Reloaded the page", "back": "Went back", "forward": "Went forward",
        "address_bar": "Focused the address bar", "save": "Saved", "undo": "Undid that", "redo": "Redid that", "copy": "Copied",
        "select_all": "Selected everything", "paste": "Pasted"}
KEY_DONE = {
    ("cmd", "x"): "Cut", ("cmd", "b"): "Toggled bold", ("cmd", "i"): "Toggled italic",
    ("cmd", "up"): "Scrolled to top", ("cmd", "down"): "Scrolled to bottom",
    ("cmd", "m"): "Minimized window", ("cmd", "h"): "Hid app",
}


async def run(s, text):
    """Runs `text` locally on session `s`. Returns (handled, message): handled False gives the planner the instruction,
    with the message, if any, saying what already happened."""
    parsed = parse(text, s.allowed_apps or s.installed_apps)
    front = lambda: (s.ax_app or s.frontmost_app or "").lower()
    if not parsed and (seen := place(text, s.ax, front())):
        parsed = None, [{"action": "click", "name": s.ax[seen]["name"], "role": None, "target": seen}]
    if not parsed:
        return False, ""
    import server
    app, steps = parsed
    done = []
    s.active_mode = "directed"
    planned = ([{"action": "open_app", "app": app}] if app and app.lower() != front() else []) + list(steps)
    s.hide_typed(planned, planned=True)
    s.active_steps = [{"label": server.step_label(st, s.ax), "status": "pending"} for st in planned]
    step_idx = 0

    async def send(cmd, asked=False):
        nonlocal step_idx
        s.local_actions += 1
        label = server.step_label(cmd, s.ax)
        if step_idx < len(s.active_steps):
            s.active_steps[step_idx] = {"label": label, "status": "running"}
        s.emit_status("acting", label)
        res = await s.run_command(cmd, s.frame, asked=asked, via="directed")
        if step_idx < len(s.active_steps):
            from results import mark
            mark(s.active_steps[step_idx], res)
            step_idx += 1
        return res

    def rest():
        if not done:
            return False, ""
        ran = "; ".join(done).replace(UNCONFIRMED, ": " + UNCHANGED)
        left = "; ".join(st["label"] for st in s.active_steps if st["status"] != "done")
        return False, f"Already done for this instruction, do not repeat what worked: {ran}." + (f" Not done yet: {left}." if left else "")

    if app and app.lower() != front():
        before = Observation(s)
        r = await send({"action": "open_app", "app": app})
        if r.get("reason") == "user_takeover":
            return True, "stopped: user takeover"
        if not r.get("ok"):
            return rest()
        if not await before.wait(s, CHANGE_TIMEOUT_S):
            if s.takeover.is_set():
                return True, "stopped: user takeover"
            done.append(no_change({"action": "open_app", "app": app}).removesuffix("."))
            return rest() if steps else (True, done[0] + ".")
        done.append(f"Opened {app}")
        # The app's localized name can differ from its file name; the client checked the bundle id.
        await until(lambda: front() == app.lower(), 2 if steps else 0)
    for n, step in enumerate(steps, 1):
        before = Observation(s)
        if step["action"] == "open_url" and "app" not in step and re.fullmatch(BROWSERS, front(), re.I):
            step = {**step, "app": s.ax_app or s.frontmost_app}  # the browser in front, not the default one
        if step["action"] == "click":
            wait = 1.5 if done else 0  # only a screen that is still loading is worth waiting for
            target = step.get("target") or await until(lambda: control(s.ax, step["name"], step["role"]), wait)
            if target in (None, "ambiguous"):
                return rest()
            before = Observation(s)
            r = await send({"action": "click", "target": target, "hit_test": True})
            said = f'Clicked {s.ax.get(target, {}).get("name") or step["name"]}'
        else:
            # Minimize prefers clicking the window's AX Minimize button when present so it works without cmd+m allowlist.
            if step == {"action": "key", "keys": ["cmd", "m"]}:
                min_btn = control(s.ax, "minimize", "button") or control(s.ax, "minimize window", "button")
                if min_btn not in (None, "ambiguous"):
                    r = await send({"action": "click", "target": min_btn, "hit_test": True})
                    said = "Minimized window"
                else:
                    r = await send(step)
                    said = "Minimized window"
            else:
                # The user asked for exactly this shortcut, so save and close are not held for review.
                r = await send(step, asked=step["action"] == "shortcut")
                key_said = KEY_DONE.get(tuple(step.get("keys") or ()))
                if step["action"] == "key" and len(step["keys"]) == 2 and step["keys"][1].isdigit():
                    key_said = "Switched to the last tab" if step["keys"][1] == "9" else f"Switched to tab {step['keys'][1]}"
                said = DONE.get(step.get("name")) or key_said or {
                    "open_url": "Opened " + server.step_label(step).removeprefix("Open "),
                    "zoom": "Zoomed " + step.get("dir", ""), "scroll": "Scrolled",
                    "key": "Pressed " + "+".join(step.get("keys", [])),
                }.get(step["action"], "")
            if step["action"] == "find":
                said = f'Found "{step["text"]}": {r.get("detail")}'
        if r.get("reason") == "user_takeover":
            return True, "stopped: user takeover"
        if step["action"] == "find" and "not on this page" in str(r.get("error")):
            done.append(f'"{step["text"]}" is not on this page')
            return rest()  # it can be there in other words: "find the cheapest flight on this page"
        if not r.get("ok"):
            if r.get("reason") == "safety" and r.get("detail") != "key_not_allowed":
                return True, "stopped: " + (r.get("detail") or "not allowed")
            return rest()
        done.append(said)
        if step["action"] != "find" and not await before.wait(s, CHANGE_TIMEOUT_S):
            if s.takeover.is_set():
                return True, "stopped: user takeover"
            done[-1] = no_change(step).removesuffix('.')
            if step.get("name") not in ("copy", "save"):
                return rest() if n < len(steps) else (True, ". ".join(done) + ".")
    return True, ". ".join(done) + "."
