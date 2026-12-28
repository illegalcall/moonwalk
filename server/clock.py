"""Times in words, so that no model has to work them out."""
import datetime
import time


def day(at):
    d = datetime.datetime.fromtimestamp(at)
    return f"{d:%a} {d.day} {d:%b %Y %H:%M}"


def length(seconds):
    s = max(0, int(seconds))
    for size, unit, small, rest in ((86400, "day", 3600, "h"), (3600, "h", 60, "min"), (60, "min", 1, "s")):
        if s >= size:
            n, left = s // size, s % size // small
            return f"{n} {unit}{'s' * (unit == 'day' and n > 1)}" + (f" {left} {rest}" if left else "")
    return f"{s} s"


def short(at, now=None):
    """The time `at`, with its day when that is not today."""
    text, today = day(at), day(time.time() if now is None else now).rpartition(" ")[0]
    return text.rpartition(" ")[2] if text.rpartition(" ")[0] == today else text


def when(at, now=None):
    """The time `at`, and how long ago it was or how long it is until then."""
    now = time.time() if now is None else now
    return f"{short(at, now)}, " + (f"in {length(at - now)}" if at > now else f"{length(now - at)} ago")


def parse(text, end=False):
    """A local time as "2026-12-25 18:00", or a day; with `end` a day means its end."""
    try:
        d = datetime.datetime.fromisoformat(text.strip())
    except (AttributeError, ValueError):
        raise ValueError('a time must look like "2026-12-25 18:00" or "2026-12-25"') from None
    return (d + datetime.timedelta(days=1) if end and len(text.strip()) <= 10 else d).timestamp()
