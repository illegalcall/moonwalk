"""Reads the planner's replies: JSON or XML, whole or while they arrive, and the points and choices in them."""
import json
import re

XML_PARAM = re.compile(r'<parameter\b[^>]*name=["\']([^"\']+)["\'][^>]*>(.*?)</parameter>', re.S | re.I)
XML_INVOKE = re.compile(r'<invoke\b[^>]*>(.*?)</invoke>', re.S | re.I)
XML_PARAM_OPEN = re.compile(r'<parameter\b[^>]*>[ \t]*$', re.I)
XML_PLAN_OPEN = re.compile(r'<parameter\b[^>]*name=["\']plan["\'][^>]*>[ \t]*$', re.I)


def _xml_reply(text):
    """Recover a reply dict from Claude's XML <invoke><parameter name="...">...</parameter></invoke> wrapper."""
    blocks = [b for b in XML_INVOKE.findall(text) if XML_PARAM.search(b)]
    scope = blocks[-1] if blocks else text
    params = XML_PARAM.findall(scope)
    if not params:
        return None
    for _, raw in params:
        val = raw.strip()
        if val.startswith("{"):
            try:
                obj = json.loads(val)
                if isinstance(obj, dict) and ({"plan", "action", "done", "noop", "agents"} & set(obj)):
                    return obj
            except ValueError:
                pass
    out = {}
    for name, raw in params:
        val = raw.strip()
        try:
            out[name] = json.loads(val)
        except ValueError:
            out[name] = val
    return out if ({"plan", "action", "done", "noop", "agents"} & set(out)) else None


def _reply(text):
    """The first JSON object that starts a line, or one recovered from XML <invoke><parameter> wrappers."""
    for m in re.finditer(r"^[ \t]*\{", text, re.M):
        try:
            obj = json.JSONDecoder().raw_decode(text, m.end() - 1)[0]
            if isinstance(obj, dict):
                return obj
        except ValueError:
            continue
    if (recovered := _xml_reply(text)) is not None:
        return recovered
    raise ValueError("expected one JSON object")


def parse_point(p, elements):
    """{"text"} with its "target" element id, or "frame" [x,y,w,h], when it has one on screen; None if it has no text."""
    if not isinstance(p, dict) or not isinstance(p.get("text"), str) or not p["text"].strip():
        return None
    point, t = {"text": " ".join(p["text"].split())}, p.get("target", p.get("frame"))
    if isinstance(t, str) and t in elements:
        point["target"] = t
    elif isinstance(t, list) and len(t) == 4 and all(isinstance(v, (int, float)) and not isinstance(v, bool) for v in t) \
            and t[2] > 0 and t[3] > 0:
        point["frame"] = [round(v) for v in t]
    return point


MAX_POINTS = 6  # bubbles shown; the joined text keeps every point


def parse_points(points, elements):
    """The points that have text; [] if there are none."""
    return [q for p in points if (q := parse_point(p, elements))] if isinstance(points, list) else []


def parse_choices(choices, message):
    """2 to 4 answers to choose from, when `message` asks something; else []."""
    if not isinstance(choices, list) or "?" not in message:
        return []
    found = list(dict.fromkeys(" ".join(c.split()) for c in choices if isinstance(c, str) and c.strip()))
    return found if 2 <= len(found) <= 4 else []


def points_text(points):
    """The points as the message Chat, history and telemetry keep: one per line."""
    return "\n".join("- " + p["text"] for p in points)


POINT_TARGET = re.compile(r'"(?:target|frame)"\s*:\s*("(?:[^"\\]|\\.)*"|\[[^\]]*\])')
POINT_TEXT = re.compile(r'"text"\s*:\s*"((?:[^"\\]|\\.)*)')


class ReplyScanner:
    """Finds complete JSON objects in a reply while it streams.

    feed() returns ("step", obj) for each element of the top-level "plan" array (obj is None if the element is not
    valid JSON), ("top", obj) when the top-level object closes, and while "message" or "finish" is being written
    ("text", (key, the fields before it, the text so far)). While "points" is being written it is
    ("text", ("points", the fields before it, their text so far, the points so far)): each point once its target and
    some text are known, its text growing. Like _reply, it skips prose until a line that starts with "{".
    A step that fills several fields comes in parts, each field once the next one begins. "part" counts the fields before it.
    """

    def __init__(self):
        self.buf, self.i, self.depth = "", 0, 0
        self.in_str = self.esc = self.off = False
        self.line_start, self.top = True, 0  # only whitespace so far on this line; where the object starts
        self.str_start = self.key = self.elem = None
        self.given = {}  # the fields of the step being written that went out already
        self.in_plan = self.xml_plan = False
        self.in_points, self.point, self.points = False, None, []  # inside "points"; where the point being written starts
        self.value, self.key_at, self.fields = False, 0, None  # after a top-level ":"; where the key starts

    def feed(self, chunk):
        self.buf += chunk
        out = []
        while not self.off and self.i < len(self.buf):
            c, i = self.buf[self.i], self.i
            self.i += 1
            if self.depth == 0:
                if c == "{" and (self.line_start or XML_PARAM_OPEN.search(self.buf[:i])):
                    self.top, self.depth = i, 1
                elif c == "[" and XML_PLAN_OPEN.search(self.buf[:i]):
                    self.depth, self.in_plan, self.xml_plan = 2, True, True
                else:
                    self.line_start = c == "\n" or (self.line_start and c.isspace())
            elif self.in_str:
                if self.esc:
                    self.esc = False
                elif c == "\\":
                    self.esc = True
                elif c == '"':
                    self.in_str = False
                    if self.depth == 1 and not self.value:
                        self.key, self.key_at = self.buf[self.str_start + 1:i], self.str_start
            elif c == '"':
                self.in_str, self.str_start = True, i
                if self.depth == 1 and self.value:
                    self.fields = self._loads(self.buf[self.top:self.key_at].rstrip().rstrip(",") + "}")
            elif c in ":,":
                if self.depth == 1:
                    self.value = c == ":"
                elif c == "," and self.in_plan and self.depth == 4 and self.elem is not None:
                    step = self._loads(self.buf[self.elem:i] + "}}")
                    if isinstance(step, dict) and list(step) == ["action", "fields"] and step["action"] == "type":
                        out.append(("step", self.part(step)))
            elif c in "{[":
                if self.in_plan and self.depth == 2:
                    self.elem = i
                if self.in_points and self.depth == 2 and c == "{":
                    self.point = i
                self.depth += 1
                self.in_plan = self.in_plan or (c == "[" and self.depth == 2 and self.key == "plan")
                if c == "[" and self.depth == 2 and self.key == "points" and not self.in_points:
                    self.in_points, self.points = True, []
                    self.fields = self._loads(self.buf[self.top:self.key_at].rstrip().rstrip(",") + "}")
            elif c in "}]":
                self.depth -= 1
                if self.in_plan and self.depth == 2 and self.elem is not None:
                    step = self._load(self.elem, i)
                    out.append(("step", self.part(step) if self.given and step else step))
                    self.elem, self.given = None, {}
                elif self.in_points and self.depth == 2 and self.point is not None:
                    self.points.append(self._load(self.point, i))
                    self.point = None
                elif self.depth == 1:
                    self.in_plan = self.in_points = False
                    if self.xml_plan:
                        self.depth, self.xml_plan, self.off = 0, False, True
                elif self.depth == 0:
                    out.append(("top", self._load(self.top, i)))
                    self.off = True
        if self.in_str and self.depth == 1 and self.value and self.key in ("message", "finish") and self.fields is not None:
            raw = self.buf[self.str_start + 1:]
            # An escape cut off at the end takes up to 5 characters, or 11 for a pair of \u.
            text = next((t for n in range(12) if (t := self._loads(f'"{raw[:len(raw) - n]}"')) is not None
                         and not "\ud800" <= t[-1:] <= "\udbff"), "")
            if text:
                out.append(("text", (self.key, self.fields, text)))
        if self.in_points and self.fields is not None and (points := self.partial_points()):
            out.append(("text", ("points", self.fields, points_text(points), points[:MAX_POINTS])))
        return out

    def part(self, step):
        """`step` with only the fields that did not go out yet, or the last one again when there is none."""
        fields, count = step["fields"], len(self.given)
        new = {k: v for k, v in fields.items() if k not in self.given} or dict(list(fields.items())[-1:])
        self.given.update(fields)
        return {**step, "fields": new, **({"part": count} if count else {})}

    def partial_points(self):
        """The points written so far, the last one once its target and some text are known; ids are not checked."""
        done = []
        for raw in self.points:
            if isinstance(raw, dict) and isinstance(raw.get("text"), str) and raw["text"].strip():
                done.append(self.anchored(raw))
        if self.point is not None:
            rest = self.buf[self.point:]
            target, text = POINT_TARGET.search(rest), POINT_TEXT.search(rest)
            if target and text:
                raw = text.group(1)
                value = next((t for n in range(12) if (t := self._loads(f'"{raw[:len(raw) - n]}"')) is not None), "")
                if value.strip():
                    done.append(self.anchored({"target": self._loads(target.group(1)), "text": value}))
        return done

    @staticmethod
    def anchored(raw):
        point, t = {"text": " ".join(str(raw["text"]).split())}, raw.get("target", raw.get("frame"))
        if isinstance(t, str) and t:
            point["target"] = t
        elif isinstance(t, list) and len(t) == 4 and all(isinstance(v, (int, float)) for v in t):
            point["frame"] = [round(v) for v in t]
        return point

    def _load(self, start, end):
        return self._loads(self.buf[start:end + 1].lstrip())

    @staticmethod
    def _loads(text):
        try:
            return json.loads(text)
        except ValueError:
            return None
