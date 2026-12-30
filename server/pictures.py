"""Pictures of the screen for the planner: their size, sharp pieces, the coordinate grid, and places in them."""
import base64
import math
import re
from typing import NamedTuple

# Claude scales down pictures over 2576 px or 4784 tokens of 28x28 px, which would shift the coordinates it reads.
LONG_EDGE, MAX_IMAGE_TOKENS = 2576, 4784
SMALL_PICTURE = 1568  # both limits for the models that take less (models.shrinks_pictures)
small_pictures = False  # whether the Claude model in use is one of them
PICTURE_LONG_EDGE = 1280  # the screenshot of each turn; a sharp piece of it goes up to LONG_EDGE
# A screenshot that would lose detail in more than FINE_TILES places no element describes (small text on a canvas) gets
# LONG_EDGE instead: Claude would have to ask for a sharp piece, which costs a call.
FINE_TILES = 120
TILE = 16  # points


def fit(w, h, long_edge):
    """The largest size of a w x h picture within long_edge and what the model reads, even for the JPEG encoder."""
    long_edge, tokens = (min(long_edge, SMALL_PICTURE), SMALL_PICTURE) if small_pictures else (long_edge, MAX_IMAGE_TOKENS)
    s = min(1, long_edge / max(w, h))
    while math.ceil(w * s / 28) * math.ceil(h * s / 28) > tokens:
        s *= 0.998
    return max(2, round(w * s) // 2 * 2), max(2, round(h * s) // 2 * 2)


class View(NamedTuple):
    """Where a picture lies on the screen: its pixel (u, v) is global point (x + u * sx, y + v * sy)."""
    x: float = 0
    y: float = 0
    sx: float = 1
    sy: float = 1

    def pixels(self, place):
        """A place in global points, [x, y] or [x, y, w, h], in pixels of the picture."""
        out = [(place[0] - self.x) / self.sx, (place[1] - self.y) / self.sy]
        return [round(v) for v in out + [v / k for v, k in zip(place[2:], (self.sx, self.sy))]]

    def result(self, text):
        """The client's words on how steps went, with the places it names in pixels instead of global points."""
        def place(m):
            return "{}({}, {})".format(m[1], *self.pixels([int(m[2]), int(m[3])]))
        text = re.sub(r"((?:began|picture|input), at |\bpoint )\((-?\d+), (-?\d+)\)", place, text)
        return re.sub(r"( outside the screen) \d+x\d+", r"\1", text)

    def points(self, obj, pieces=()):
        """A step, shape or reply from the planner with every position in global points instead of pixels. A dict with
        "piece" n has pixels of the nth sharp piece; `pieces` are their views."""
        if isinstance(obj, list):
            return [self.points(o, pieces) for o in obj]
        if not isinstance(obj, dict):
            return obj
        if obj.get("action") == "loop":  # stays in pixels, as the page that carries it out counts in them
            return obj
        if (n := obj.get("piece")) in range(1, len(pieces) + 1):
            return pieces[int(n) - 1].points({k: v for k, v in obj.items() if k != "piece"})
        return {k: self._place(k, v, pieces) for k, v in obj.items()}

    def _place(self, key, v, pieces):
        def number(n):
            return isinstance(n, (int, float)) and not isinstance(n, bool)
        if number(v) and key in POSITION_KEYS:
            across, moved = POSITION_KEYS[key]
            return v * (self.sx if across else self.sy) + (0 if moved else self.x if across else self.y)
        if isinstance(v, list) and all(map(number, v)) and len(v) == {"from": 2, "region": 4, "frame": 4, "target": 4}.get(key):
            return [self.x + v[0] * self.sx, self.y + v[1] * self.sy] + [n * k for n, k in zip(v[2:], (self.sx, self.sy))]
        if key == "points" and isinstance(v, list):
            return [self._place("from", p, pieces) if isinstance(p, list) else self.points(p, pieces) for p in v]
        return self.points(v, pieces)


# Fields of a step that are a position or a distance: (across, distance).
POSITION_KEYS = {"x": (True, False), "to_x": (True, False), "dx": (True, True),
                 "y": (False, False), "to_y": (False, False), "dy": (False, True)}


def jpeg(frame, long_edge=LONG_EDGE, webp=False):
    """The picture as JPEG, or as WebP, which has about half the bytes and takes about 40 ms longer."""
    import av
    from fractions import Fraction
    w, h = fit(frame.width, frame.height, long_edge)
    ctx = av.CodecContext.create("libwebp" if webp else "mjpeg", "w")
    ctx.width, ctx.height, ctx.pix_fmt, ctx.time_base = w, h, "yuv420p" if webp else "yuvj420p", Fraction(1, 1)
    if webp:
        ctx.options = {"quality": "75", "compression_level": "0"}
    else:
        ctx.qmin = ctx.qmax = 3  # without a fixed quality the encoder blurs detailed screens
    small = frame.reformat(width=w, height=h, format=ctx.pix_fmt)
    small.pts = 0
    return b"".join(bytes(packet) for packet in ctx.encode(small) + ctx.encode(None))


def image(b64):
    """The block of a message for a picture from encode_frame."""
    kind = "webp" if b64.startswith("UklG") else "jpeg"
    return {"type": "image", "source": {"type": "base64", "media_type": f"image/{kind}", "data": b64}}


SPARSITY_AX_MAX = 15  # <= this many AX elements counts as a sparse/canvas window eligible for cropped framing
CANVAS_HINTS = ("excalidraw", "figma", "tldraw", "miro", "freeform", "sketch", "canvas", "photoshop",
                "pixelmator", "draw", "markup", "preview", "whiteboard", "paint")


def is_canvas_context(app, window_title, elements):
    label = f"{app or ''} {window_title or ''}".lower()
    if any(h in label for h in CANVAS_HINTS):
        return True
    return len(elements) <= SPARSITY_AX_MAX


def should_crop_window(app, window_title, elements, window_frame, screen):
    """True when cropping screenshots to window_frame gives sharper detail on a sparse-AX or canvas app."""
    if not window_frame or len(window_frame) != 4 or not screen:
        return False
    sw, sh = screen.get("width") or 0, screen.get("height") or 0
    _, _, ww, wh = window_frame
    if sw <= 0 or sh <= 0 or ww < 120 or wh < 120:
        return False
    if ww * wh >= 0.85 * sw * sh:
        return False
    return is_canvas_context(app, window_title, elements)


# 5x7 digits for the grid labels, drawn twice as large.
GLYPHS = {c: rows.split() for c, rows in {
    "0": "01110 10001 10011 10101 11001 10001 01110", "1": "00100 01100 00100 00100 00100 00100 01110",
    "2": "01110 10001 00001 00010 00100 01000 11111", "3": "11110 00001 00001 01110 00001 00001 11110",
    "4": "00010 00110 01010 10010 11111 00010 00010", "5": "11111 10000 11110 00001 00001 10001 01110",
    "6": "00110 01000 10000 11110 10001 10001 01110", "7": "11111 00001 00010 00100 01000 01000 01000",
    "8": "01110 10001 10001 01110 10001 10001 01110", "9": "01110 10001 10001 01111 00001 00010 01100",
    "-": "00000 00000 00000 11111 00000 00000 00000"}.items()}
GRID_COLOR, GRID_ALPHA, LABEL_SCALE = (0, 170, 255), 0.35, 2


def _label(arr, text, x, y):
    """Draws text in white on a dark strip with its top-left at pixel (x, y), clipped to arr."""
    import numpy as np
    s = LABEL_SCALE
    mask = np.hstack([np.pad(np.kron(np.array([[c == "1" for c in row] for row in GLYPHS[ch]]), np.ones((s, s))),
                             ((0, 0), (0, s))) for ch in text]).astype(bool)
    mask = np.pad(mask, s)  # room for the strip around the digits
    h, w = arr.shape[:2]
    mh, mw = min(mask.shape[0], h - y), min(mask.shape[1], w - x)
    if mh <= 0 or mw <= 0:
        return
    box = arr[y:y + mh, x:x + mw]
    box[:] = (box * 0.45).astype(arr.dtype)  # the dark strip keeps white digits readable on light screens
    box[mask[:mh, :mw]] = 255


def draw_grid(arr, x0, y0, sx, sy):
    """Draws a faint grid on an RGB array: pixel (u, v) is labeled (x0 + u*sx, y0 + v*sy).
    Lines every 200 (100 when the view spans under 1000), labeled with x along the top and y down the left."""
    import numpy as np
    h, w = arr.shape[:2]
    step = 200 if max(w * sx, h * sy) >= 1000 else 100
    # (pixel, the place it marks): labels show the place itself, not one recomputed from a rounded pixel.
    cols = [(round((x - x0) / sx), x) for x in range(math.ceil(x0 / step) * step, math.floor(x0 + w * sx) + 1, step)]
    rows = [(round((y - y0) / sy), y) for y in range(math.ceil(y0 / step) * step, math.floor(y0 + h * sy) + 1, step)]
    cols, rows = [(u, x) for u, x in cols if 0 <= u < w], [(v, y) for v, y in rows if 0 <= v < h]
    color = np.array(GRID_COLOR, dtype=np.float32)
    for marks, axis in ((cols, 1), (rows, 0)):
        lines = [p for p, _ in marks]
        if lines:
            band = arr[:, lines] if axis else arr[lines]
            band = (band * (1 - GRID_ALPHA) + color * GRID_ALPHA).astype(arr.dtype)
            if axis:
                arr[:, lines] = band
            else:
                arr[lines] = band
    pad = 7 * LABEL_SCALE + 2 * LABEL_SCALE + 2  # a label's height, so left labels clear the top row of labels
    for u, x in cols:
        _label(arr, str(x), u + 2, 1)
    for v, y in rows:
        if v >= pad:
            _label(arr, str(y), 1, v + 2)


def names_element(words, elements):
    """Whether the words name one of the elements, not counting the menu bar: its File and Edit are in many requests."""
    plain = lambda t: " ".join(re.findall(r"\w+", t.lower()))
    said = f" {plain(words)} "
    return any(len(name := plain(e.get("name") or "")) > 2 and f" {name} " in said for e in elements if e.get("role") != "AXMenuBarItem")


def lost_tiles(img, rect, elements, long_edge):
    """How many TILE squares of a picture lose detail when it is scaled to long_edge, outside the named elements. rect is
    the part of the screen `img` shows, in global points."""
    import numpy as np
    w, h = fit(img.width, img.height, long_edge)
    if w >= img.width:
        return 0
    side = max(1, round(TILE * img.width / rect[2]))
    rows, cols = img.height // side, img.width // side

    def gray(f, size, how):
        f = f.reformat(*size, "gray", interpolation=how)
        return f, np.frombuffer(f.planes[0], np.uint8).reshape(f.height, -1)[:, :f.width]

    def tiles(a):
        return a[:rows * side, :cols * side].reshape(rows, side, cols, side)
    full = (img.width, img.height)
    whole, sharp = gray(img, full, "AREA")
    _, soft = gray(gray(whole, (w, h), "AREA")[0], full, "BICUBIC")
    lost = tiles(np.abs(sharp.astype(np.int16) - soft)).mean((1, 3))
    contrast = tiles(sharp).max((1, 3)).astype(np.int16) - tiles(sharp).min((1, 3))
    fine = (contrast >= 10) & (lost > 0.05 * contrast)
    for e in elements:
        f = e.get("frame") or []
        if len(f) == 4 and e.get("name") and f[2] * f[3] <= 0.1 * rect[2] * rect[3]:
            x, y = (f[0] - rect[0]) / TILE, (f[1] - rect[1]) / TILE
            fine[max(0, int(y)):max(0, int(y + f[3] / TILE) + 1), max(0, int(x)):max(0, int(x + f[2] / TILE) + 1)] = False
    return int(fine.sum())


def changed_places(a, b):
    """Which 16 px squares of two pictures differ, both scaled to PICTURE_LONG_EDGE; all of them when the shapes differ."""
    import numpy as np
    size = fit(a.width, a.height, PICTURE_LONG_EDGE)
    rows, cols = size[1] // 16, size[0] // 16
    if (a.width, a.height) != (b.width, b.height):
        return np.ones((rows, cols), bool)

    def gray(f):
        f = f.reformat(*size, "gray", interpolation="AREA")
        return np.frombuffer(f.planes[0], np.uint8).reshape(f.height, -1)[:rows * 16, :cols * 16].astype(np.int16)
    return np.abs(gray(a) - gray(b)).reshape(rows, 16, cols, 16).max((1, 3)) > 40


def differ(a, b):
    """Whether two uncompressed pictures of the screen show anything different."""
    import numpy as np
    if (a.width, a.height) != (b.width, b.height):
        return True

    def gray(f):
        f = f.reformat(format="gray")
        return np.frombuffer(f.planes[0], np.uint8).reshape(f.height, -1)[:, :f.width].astype(np.int16)
    return bool((np.abs(gray(a) - gray(b)) > 8).any())


def step_showed(before, after):
    """Whether the steps between two turns changed the screen. Each turn is (picture at its start, video frames of the
    time Claude thought); places that change in those frames, like a clock, a caret or a video, do not count."""
    import numpy as np
    if not before or not after or before[0] is None or after[0] is None:
        return False
    changed = changed_places(before[0].image, after[0].image)
    for _, frames in (before, after):
        for a, b in zip(frames, frames[1:]):
            for y, x in np.argwhere(changed_places(a.image, b.image)):
                changed[max(0, y - 1):y + 2, max(0, x - 1):x + 2] = False  # and the squares around it
    return bool(changed.any())


def draw_mark(arr, u, v):
    """Draws a ring around pixel (u, v) of an RGB array, open in the middle, visible on light and dark screens."""
    import numpy as np
    top, left = max(0, int(v) - 20), max(0, int(u) - 20)
    box = arr[top:max(0, int(v) + 21), left:max(0, int(u) + 21)]
    ys, xs = np.ogrid[top:top + box.shape[0], left:left + box.shape[1]]
    r = np.hypot(ys - v, xs - u)
    box[(r >= 12) & (r <= 19)] = 255
    box[(r >= 14) & (r <= 17)] = (255, 0, 160)


def _jpeg(frame, long_edge, region, grid=False, mark=None, webp=False):
    """JPEG or WebP of frame at most long_edge px on its long side. region=(x0, y0, w_pt, h_pt) is what frame shows in global
    points. The grid and the mark, a global point, are drawn after scaling, so they stay sharp."""
    if not grid and mark is None:
        return jpeg(frame, long_edge, webp)
    import av
    w, h = fit(frame.width, frame.height, long_edge)
    arr = frame.reformat(width=w, height=h, format="rgb24").to_ndarray()
    x0, y0, pw, ph = region
    if grid:
        shown = View(x0, y0, pw / w, ph / h) if grid is True else grid
        draw_grid(arr, (x0 - shown.x) / shown.sx, (y0 - shown.y) / shown.sy, pw / w / shown.sx, ph / h / shown.sy)
    if mark is not None:
        draw_mark(arr, (mark[0] - x0) * w / pw, (mark[1] - y0) * h / ph)
    return jpeg(av.VideoFrame.from_ndarray(arr, format="rgb24"), long_edge, webp)


MAX_PIC = 100_000  # characters; with a page of live.MAX_PAGE it is under the 262,144 bytes that one message can have


def cut(frame, screen, crop_rect, long_edge, box, area=None):
    """What a loop learns a thing from: a JPEG of the screenshot, where in the screenshot it lies, and where `box` is in
    it. It shows `area`, or as much of it around the box as fits into the message to the client: what looks like the
    thing and is not in the box tells the loop what not to take. Raises ValueError."""
    import av
    img = crop(frame, screen, crop_rect)[0]
    w, h = fit(img.width, img.height, long_edge)
    x, y, bw, bh = map(round, box)
    if min(bw, bh) < 2 or min(w - x, x + bw, h - y, y + bh) < 2:
        raise ValueError(f"the box {box} of a loop is not in the screenshot")
    whole = img.reformat(width=w, height=h, format="rgb24").to_ndarray()
    ax, ay, aw, ah = map(round, area or (0, 0, w, h))
    around = [max(6, x - ax), max(6, y - ay), max(6, ax + aw - x - bw), max(6, ay + ah - y - bh)]
    while True:
        x0, y0, x1, y1 = max(0, x - around[0]), max(0, y - around[1]), min(w, x + bw + around[2]), min(h, y + bh + around[3])
        part = whole[y0:y1, x0:x1].copy()
        pic = "data:image/jpeg;base64," + base64.b64encode(jpeg(av.VideoFrame.from_ndarray(part, format="rgb24"), max(part.shape))).decode()
        if len(pic) < MAX_PIC or max(around) == 6:
            return {"box": [x - x0, y - y0, bw, bh], "at": [x0, y0], "pic": pic}
        around = [max(6, round(min(v, max(w, h)) * .7)) for v in around]


def crop(frame, screen, crop_rect=None):
    """The part of a video Frame at display-point crop_rect=[x,y,w,h], or all of it without one or when that lies on
    another display: (picture, (x, y, w, h) in global points, cropped)."""
    img = frame.image
    fw, fh = img.width, img.height
    sw = (screen or {}).get("width") or fw
    sh = (screen or {}).get("height") or fh
    # The captured display's top-left in global points; crop_rect is global too.
    dx, dy = float((screen or {}).get("x") or 0), float((screen or {}).get("y") or 0)
    if crop_rect and len(crop_rect) == 4:
        wx, wy, ww, wh = (float(v) for v in crop_rect)
        wx, wy = wx - dx, wy - dy
        x0, y0 = max(0.0, wx), max(0.0, wy)
        x1, y1 = min(float(sw), wx + ww), min(float(sh), wy + wh)
        if x1 - x0 >= 16 and y1 - y0 >= 16:
            px0 = max(0, min(fw - 16, round(x0 * fw / sw)))
            py0 = max(0, min(fh - 16, round(y0 * fh / sh)))
            px1 = max(px0 + 16, min(fw, round(x1 * fw / sw)))
            py1 = max(py0 + 16, min(fh, round(y1 * fh / sh)))
            cw, ch = (px1 - px0) // 2 * 2, (py1 - py0) // 2 * 2
            import av
            arr = img.to_ndarray(format="rgb24")[py0:py0 + ch, px0:px0 + cw].copy()
            return av.VideoFrame.from_ndarray(arr, format="rgb24"), (
                dx + px0 * sw / fw, dy + py0 * sh / fh, cw * sw / fw, ch * sh / fh), True
    return img, (dx, dy, sw, sh), False


def encode_frame(frame, screen, crop_rect=None, long_edge=None, grid=False, mark=None, webp=False):
    """Encode a video Frame to base64 JPEG or WebP, optionally cropped to display-point crop_rect=[x,y,w,h], at most long_edge
    pixels on its long side (LONG_EDGE by default); grid draws a coordinate grid on it, labeled in its own pixels, or
    in those of another picture when grid is that one's View; mark draws a ring around a global point.

    Returns (b64, scale_x, scale_y, origin_x, origin_y, cropped) where screen points are:
        x = origin_x + px * scale_x,  y = origin_y + py * scale_y
    """
    long_edge = long_edge or LONG_EDGE
    img, (x, y, w, h), cropped = crop(frame, screen, crop_rect)
    jw, jh = fit(img.width, img.height, long_edge)
    data = _jpeg(img, long_edge, (x, y, w, h), grid, mark, webp)
    return base64.b64encode(data).decode(), w / jw, h / jh if cropped else w / jw, x, y, cropped
