"""Eyes for a running live action: small Claude processes, or further planners of another chosen agent, that watch the screen
or the camera for one thing each and say when it is there. Claude's answer comes about 1.5 s after the event, so what must
move with the user is not for them. An agent that sees no pictures or is too slow does not watch."""
import asyncio
import base64
import collections
import json
import os
import time
from concurrent.futures import ThreadPoolExecutor

import judge

MODEL = os.environ.get("MOONWALK_EYES_MODEL", "sonnet")
MAX_LOOKS = 2  # that run at once; each has a process
MEMORY_S = 10
TILE_W = 426  # pixels; one look shows STRIP of these
STRIP = 8
START_S = 30  # for another agent to start and take its first turn
SLOW_S = 6  # a look of another agent that needs longer comes too late, so it ends
CALL_S = 15  # a process that does not answer in this long is replaced
RENEW_AFTER = 60  # looks one process answers before a new one goes on, so its conversation stays short
MAX_FAILURES = 3  # in a row, before a look ends
MAX_ANSWER = 60  # characters

PROMPT = f"""You are the eyes of a voice assistant on the user's Mac. The first turn says what to watch for. Each later turn \
shows what the screen or the camera showed since the turn before: {STRIP} small pictures in time order, row by row, the last \
one is now. Remember what the earlier turns showed. While the thing has not happened, answer only "-". Once it has, answer \
only with the word asked for, and with "-" again when it no longer holds. Asked for a number, answer with the number so far \
every turn. A turn may ask a question instead: answer it in a few words. Answer at once, without an explanation."""


def tile(frame, screen, region):
    """The part of a video frame at `region`, [x, y, w, h] in global points, or all of it, TILE_W wide, as RGB."""
    w, h = frame.width, frame.height
    x, y, rw, rh = 0, 0, w, h
    if region:
        k, j = w / (screen.get("width") or w), h / (screen.get("height") or h)
        x, y = (region[0] - (screen.get("x") or 0)) * k, (region[1] - (screen.get("y") or 0)) * j
        x0, y0 = min(max(0, x), w - 16), min(max(0, y), h - 16)
        rw, rh = max(16, min(w, x + region[2] * k) - x0), max(16, min(h, y + region[3] * j) - y0)
        x, y = x0, y0
    s = min(1, TILE_W / rw)  # small parts keep their pixels
    a = frame.reformat(width=round(w * s), height=round(h * s), format="rgb24", interpolation="AREA").to_ndarray()
    return a[round(y * s):round((y + rh) * s), round(x * s):round((x + rw) * s)]


def small(a):
    """A tile in 32 x 18 squares, to see whether two differ."""
    import numpy as np
    g = a.mean(2)
    ys, xs = (np.unique(np.linspace(0, size, n + 1).astype(int)) for size, n in zip(g.shape, (18, 32)))
    return np.add.reduceat(np.add.reduceat(g, ys[:-1], 0), xs[:-1], 1) / np.outer(np.diff(ys), np.diff(xs))


def differs(a, b):
    return a is None or a.shape != b.shape or abs(a - b).max() > 10


def evenly(tiles, n=STRIP):
    k = len(tiles) - 1
    return [tiles[max(0, k - round((n - 1 - i) * k / (n - 1)))] for i in range(n)]


def strip(tiles):
    """The tiles as one picture, four in a row, in base64."""
    import av
    import numpy as np
    import claude_cli
    h, w = (v // 2 * 2 for v in tiles[0].shape[:2])
    rows = [np.hstack([t[:h, :w] for t in tiles[i:i + 4]]) for i in range(0, len(tiles), 4)]
    return base64.b64encode(claude_cli.jpeg(av.VideoFrame.from_ndarray(np.ascontiguousarray(np.vstack(rows)), format="rgb24"))).decode()


def allowed(said, answers):
    """What Claude said if it is one of `answers` (any short text without them; "number" allows digits), None if not."""
    word = said.strip().strip('."').strip()
    if word == "-" or not word:
        return "-"
    if not answers:
        return word if len(word) <= MAX_ANSWER else None
    if "number" in answers and word.isdecimal():
        return word
    return next((a for a in answers if a.lower() == word.lower()), None)


class TooSlow(Exception):
    pass


class Look:
    """One thing that is watched for. Its process gets a turn when the picture differs from the last one it saw."""

    def __init__(self, eyes, id, wish, answers=(), source="screen", region=None):
        self.eyes, self.id, self.wish, self.answers, self.source, self.region = eyes, id, wish, list(answers), source, region
        self.tiles = collections.deque()  # (time.monotonic(), RGB, small()), of the last MEMORY_S
        self.new = asyncio.Event()
        self.last = "-"  # the last answer
        self.said = []  # (seconds since the start, answer) at each change, for the process that goes on
        self.began = time.monotonic()
        self.task = asyncio.ensure_future(self.run()) if wish else None

    def add(self, at, rgb):
        self.tiles.append((at, rgb, small(rgb)))
        while at - self.tiles[0][0] > MEMORY_S:
            self.tiles.popleft()
        self.new.set()

    def first_turn(self):
        words = f" Allowed answers: {', '.join(self.answers)}." if self.answers else ""
        text = f"Watch for this: {self.wish}{words}"
        if self.said:
            text += " Others watched before you. Their answers so far: " + ", ".join(f"{a} after {t:.0f} s" for t, a in self.said[-10:]) + "."
        return text + ' Answer "-" to this turn.'

    async def run(self):
        failures, last = 0, None  # last: the newest tile of the last turn
        while failures < MAX_FAILURES:
            p = None
            try:
                p = await self.eyes.process()
                await self.eyes.turn(p, self.first_turn())
                for _ in range(RENEW_AFTER):
                    # Also what came and went during the last turn.
                    while not (part := [t for t in self.tiles if not last or t[0] > last[0]]) or not any(
                            differs(last and last[2], t[2]) for t in part):
                        self.new.clear()
                        await self.new.wait()
                    # No older ones than the last: a new process would count them again.
                    part = ([last] if last else []) + part
                    picture = await asyncio.to_thread(strip, evenly([t[1] for t in part]) if len(part) <= 2 * STRIP else by_change(part, STRIP))
                    answer = allowed(await self.eyes.turn(p, "Now.", picture), self.answers)
                    last, failures = part[-1], 0  # only now: a turn that failed is done again
                    if answer is not None and answer != self.last:
                        self.last = answer
                        self.said.append((time.monotonic() - self.began, answer))
                        if answer != "-":
                            self.eyes.tell(self.id, answer, last[0])
            except TooSlow:
                print(f"eyes: look {self.id}: the agent is too slow to watch", flush=True)
                break
            except (OSError, RuntimeError, ValueError, TimeoutError) as e:
                failures += 1
                print(f"eyes: look {self.id}: {type(e).__name__} {e}", flush=True)
            finally:
                self.eyes.end(p)
        self.eyes.send({"type": "live.seen", "id": self.id, "error": "the look has ended"})


class Eyes:
    """The looks of one live action. `send` takes messages for the client. `make` makes a planner of the chosen agent, None
    for Claude; `off` when that agent cannot watch."""

    def __init__(self, send, screen=dict, make=None, off=False):
        self.send, self.screen, self.make, self.off = send, screen, make, off
        self.closing = set()
        self.looks, self.spare, self.tasks = {}, None, set()
        self.launched = []  # futures of the processes that may still run
        self.memory = None  # a Look without a wish: all of the screen in the last MEMORY_S, for questions
        self.thread = ThreadPoolExecutor(1, "eyes")

    def start(self):
        """Called as soon as a live action is being written that will use looks, so that the first answer comes 2 s sooner."""
        if not self.off:
            self.memory = self.memory or Look(self, None, None)
            self.ready()

    def ready(self):
        if self.spare is None:
            self.spare = asyncio.ensure_future(self.agent() if self.make else judge.launch(MODEL, PROMPT))
            self.launched = [f for f in self.launched if not f.done() or not f.exception() and f.result().returncode is None] + [self.spare]

    async def agent(self):
        p = judge.helper(self.make, PROMPT)
        p.returncode, p.turns = None, 0
        return p

    async def agent_turn(self, p, content):
        p.turns += 1
        try:
            async with asyncio.timeout(START_S if p.turns == 1 else SLOW_S):
                return await p.call(content)
        except TimeoutError:
            raise TooSlow from None

    async def process(self):
        self.ready()
        p, self.spare = self.spare, None
        self.ready()  # for another look, a question, or when this one ends
        return await asyncio.shield(p)

    async def turn(self, p, text, picture=None):
        content = [{"type": "text", "text": text}]
        if picture:
            content.append({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": picture}})
        if self.make:
            return await self.agent_turn(p, content)
        async with asyncio.timeout(CALL_S):
            p.stdin.write((json.dumps({"type": "user", "message": {"role": "user", "content": content}}) + "\n").encode())
            await p.stdin.drain()
            while line := await p.stdout.readline():
                if (e := json.loads(line)).get("type") == "result":
                    if e.get("is_error"):
                        raise RuntimeError(str(e.get("result")))
                    return str(e.get("result") or "")
        raise RuntimeError("the claude process ended")

    def end(self, p):
        if p and p.returncode is None and self.make:
            p.returncode = 0
            t = asyncio.ensure_future(p.close())
            self.closing.add(t)
            t.add_done_callback(self.closing.discard)
        elif p and p.returncode is None:
            p.kill()

    def see(self, frame, at, source="screen"):
        """A new picture. Only the looks at it cost anything."""
        for look in [*self.looks.values(), *([self.memory] if self.memory else [])]:
            if look.source == source:
                asyncio.get_running_loop().run_in_executor(self.thread, tile, frame, self.screen() or {}, look.region).add_done_callback(
                    lambda f, look=look: f.cancelled() or f.exception() or look.add(at, f.result()))

    def see_jpeg(self, data, at, source):
        """A camera picture from the client, which sends them only while a look is at the camera."""
        import av
        try:
            for f in av.CodecContext.create("mjpeg", "r").decode(av.Packet(base64.b64decode(data))):
                self.see(f, at, source)
        except (ValueError, TypeError, av.error.FFmpegError) as e:
            print(f"eyes: a picture that cannot be read: {e}", flush=True)

    def look(self, msg):
        """A live.look message: starts or replaces a look, ends it without a wish, or asks a question about what was."""
        id, wish, region = str(msg.get("id")), msg.get("wish"), msg.get("region")
        if self.off:
            return (wish or msg.get("ask")) and self.send({"type": "live.seen", "id": id, "error": "no looks with this agent"})
        if question := msg.get("ask"):
            t = asyncio.ensure_future(self.ask(id, str(question)))
            self.tasks.add(t)
            return t.add_done_callback(self.tasks.discard)
        if old := self.looks.pop(id, None):
            old.task.cancel()
        if not wish:
            return
        if len(self.looks) >= MAX_LOOKS:
            return self.send({"type": "live.seen", "id": id, "error": f"at most {MAX_LOOKS} looks at once"})
        self.start()
        if not (isinstance(region, list) and len(region) == 4 and all(isinstance(v, (int, float)) for v in region)):
            region = None
        self.looks[id] = Look(self, id, str(wish), [str(a) for a in msg.get("answers") or []], msg.get("from") or "screen", region)

    async def ask(self, id, question):
        self.start()
        tiles, p = list(self.memory.tiles), None
        try:
            if not tiles:
                raise RuntimeError("no picture yet")
            p = await self.process()
            picture = await asyncio.to_thread(strip, by_change(tiles, 12))
            answer = await self.turn(p, f"These 12 pictures show the last {tiles[-1][0] - tiles[0][0]:.0f} seconds, picked where "
                                        f"something changed. {question}", picture)
            self.tell(id, answer.strip()[:300], tiles[-1][0])
        except (OSError, RuntimeError, ValueError, TimeoutError, TooSlow) as e:
            print(f"eyes: question: {type(e).__name__} {e}", flush=True)
            self.send({"type": "live.seen", "id": id, "error": "no answer"})
        finally:
            self.end(p)

    def tell(self, id, answer, at):
        self.send({"type": "live.seen", "id": id, "answer": answer, "age_ms": round((time.monotonic() - at) * 1000)})

    async def close(self):
        tasks = [k.task for k in self.looks.values()] + list(self.tasks)
        for t in tasks:
            t.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self.looks, self.memory, self.spare = {}, None, None
        for p in await asyncio.gather(*self.launched, return_exceptions=True):
            if not isinstance(p, BaseException):
                self.end(p)
                if not self.make:
                    await p.wait()
        await asyncio.gather(*self.closing, return_exceptions=True)
        self.thread.shutdown(wait=False, cancel_futures=True)


def by_change(tiles, n):
    """The n tiles that split the change between neighbours into equal parts, so that nothing short falls between two."""
    if len(tiles) <= n:
        return evenly([t[1] for t in tiles], n)
    total = [0.0]
    for a, b in zip(tiles, tiles[1:]):
        total.append(total[-1] + 0.01 + (max(0, abs(a[2] - b[2]).max() - 3) if a[2].shape == b[2].shape else 0))
    at = [next(i for i, v in enumerate(total) if v >= total[-1] * (k - 0.5) / (n - 1)) for k in range(n - 1)]
    return [tiles[i][1] for i in at] + [tiles[-1][1]]
