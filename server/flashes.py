"""Texts that came and went on the screen between two of the planner's pictures."""
import collections
import json

MAX_CHARS = 60  # a longer text is content, not a message
MOST = 4  # told in one turn
AT_ONCE = 5  # more texts than this leaving together are a page that changed
MOVING = 3  # more texts than this in one place are a clock or a counter


def shown(e):
    return str(e.get("name") or e.get("value") or "").strip() if e.get("role") in ("AXStaticText", "AXHeading") else ""


def gap(a, b):
    """The distance between two frames [x, y, w, h], 0 when they touch."""
    dx, dy = (max(0, a[i] - b[i] - b[i + 2], b[i] - a[i] - a[i + 2]) for i in (0, 1))
    return (dx * dx + dy * dy) ** 0.5


class Flashes:
    def __init__(self):
        self.on = {}  # element id: (text, frame, when it came), for texts the last picture did not show
        self.gone = collections.deque(maxlen=200)  # (text, frame, when it came, when it left)
        self.told, self.told_acted = [], None
        self.known = set()  # texts on the screen at the last picture
        self.places = collections.deque(maxlen=6)  # frames the task's last steps were about
        self.acted = None  # when the first plan since the last picture started

    def update(self, changed, removed, now):
        """One message of the client: elements that are new or changed, and ids that left."""
        left = [self.on.pop(i) for i in removed if i in self.on]
        for e in changed:
            text = shown(e)
            if (old := self.on.get(e["id"])) and old[0] != text:
                left.append(self.on.pop(e["id"]))
            if text and text not in self.known and e["id"] not in self.on and e.get("frame"):
                self.on[e["id"]] = text, e["frame"], now
        if len(left) <= AT_ONCE:
            self.gone += [(*old, now) for old in left if len(old[0]) <= MAX_CHARS]

    def ran(self, now):
        self.acted = self.acted or now

    def note(self, elements, view, now):
        """The line for a turn whose picture shows `elements`, "" when there is nothing to tell."""
        on_screen = {text for e in elements if (text := shown(e))}
        groups = []
        for item in {i[0]: i for i in self.gone if i[0] not in on_screen}.values():
            group = next((g for g in groups if any(not gap(item[1], other[1]) for other in g)), None)
            group.append(item) if group else groups.append([item])
        found = []
        for g in groups:
            if len(g) > MOVING:  # of these only one that stayed much longer, such as a code after a countdown
                g.sort(key=lambda i: i[2] - i[3])
                g = g[:1] if g[0][3] - g[0][2] >= 2 * (g[1][3] - g[1][2]) else []
            found += g
        found.sort(key=lambda i: min((gap(i[1], p) for p in self.places), default=0))
        self.told, self.known, self.on = found[:MOST], on_screen, {}
        self.told_acted, self.acted = self.acted, None
        self.gone.clear()
        if not self.told:
            return ""
        return "\nCame and went since your last turn, so not in the screenshot: " + "; ".join(
            f"{json.dumps(text, ensure_ascii=False)} at [{','.join(map(str, view.pixels(frame)))}], there for {left - came:.1f} s, "
            f"gone {now - left:.1f} s ago{', before your last plan ran' * (left < (self.told_acted or 0))}" for text, frame, came, left in self.told)

    def untell(self):
        """The turn did not reach the planner: tell the same again."""
        self.gone.extendleft(reversed(self.told))
        self.told, self.acted = [], self.told_acted or self.acted
