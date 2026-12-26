"""Compare the voice models on generated commands: decode time and word error rate.

    cd server && uv run python ../bench/stt_models.py [MODEL ...] [--say] [--endpoint | --commands]

--say prints every transcript. --endpoint plays the English commands through stt.Transcriber at real-time pace and
reports the silence before the endpoint and how long after it the final text is ready, without and with the early decode.
--commands speaks stop phrases, yes/no answers and commands that name a site, and checks what server/voice.py makes of them. MODEL "parakeet-v2-mlx" is the old MLX build (add `--with mlx-audio` to uv run).
References list the accepted spellings of a word as a|b, in either script, because the planner reads them the same.
"""
import asyncio
import re
import statistics
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

import av
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
import stt
import voice
import voice_models

RUNS = 5
PLUS, CALC = "plus|+|प्लस", "calculator|कैलकुलेटर|कैल्कुलेटर|केलकुलेटर|केल्क्युलेटर|कैलक्युलेटर|कैल्क्युलेटर"
KHOLO, KARO, AUR = "खोलो|kholo|kolo", "करो|karo", "और|aur|or"
ENGLISH = [  # spoken, reference
    ("In Calculator, compute 15 plus 27.", f"in calculator compute 15|fifteen {PLUS} 27"),
    ("In TextEdit, type moonwalk test alpha.", "in textedit type moonwalk test alpha"),
    ("In Calculator, clear it and compute 81 divided by 9.", "in calculator clear it and compute 81 divided by 9|nine"),
    ("Open Calculator and multiply 6 by 7.", "open calculator and multiply 6|six by 7|seven"),
    ("In TextEdit, type line two.", "in textedit type line two|2"),
    ("In Calculator, what is 50 percent of 80?", "in calculator what is 50|fifty percent of 80|eighty"),
    ("Open TextEdit and write moonwalk plan test.", "open textedit and write moonwalk plan test"),
    ("Clear the calculator.", "clear the calculator"),
]
HINDI = [
    ("कैलकुलेटर खोलो।", f"{CALC} {KHOLO}"),
    ("नोट्स में एक नया नोट बनाओ।", "नोट्स|notes में|mein|me एक|ek|1 नया|naya नोट|note बनाओ|banao"),
    ("सफारी में आज का मौसम देखो।", "सफारी|सफ़ारी|safari में|mein|me आज|aaj का|ka मौसम|mausam देखो|dekho"),
    ("सुनना बंद करो।", f"सुनना|sunna बंद|band {KARO}"),
]
HINGLISH = [
    ("Calculator खोलो और 15 plus 27 करो।", f"{CALC} {KHOLO} {AUR} 15|fifteen|पंद्रह|फिफ्टीन {PLUS} 27 {KARO}"),
    ("Safari खोलो और YouTube पर जाओ।", f"safari|सफारी|सफ़ारी {KHOLO} {AUR} youtube|यूट्यूब|यूट्युब पर|par जाओ|jao"),
    ("Notes app में meeting tomorrow लिखो।",
     "notes|नोट्स app|ऐप|एप में|mein|me meeting|मीटिंग tomorrow|टुमारो|टुमॉरो|टुमोरो लिखो|likho"),
    ("यह window बंद करो।", f"यह|ye|yeh|ये window|विंडो बंद|band {KARO}"),
]
PAUSED = [  # [[slnc ms]] is a pause; these must stay one utterance
    ("Open Calculator [[slnc 250]] and multiply 6 by 7.", "open calculator and multiply 6|six by 7|seven"),
    ("In TextEdit, [[slnc 220]] type line two.", "in textedit type line two|2"),
]
STOP = [("Stop listening.", "stop_listening"), ("Turn off.", "stop_listening"), ("Turn off the microphone.", "stop_listening"),
        ("Okay, stop listening please.", "stop_listening"), ("Stop.", "stop_task"), ("Cancel that.", "stop_task"),
        ("Never mind.", "stop_task"), ("Turn off dark mode.", None), ("Stop the music in Spotify.", None),
        ("Cancel the meeting tomorrow.", None)]
ANSWERS = [("Yes.", True), ("Yeah, go ahead.", True), ("Yes, send it.", True), ("No.", False), ("No, don't send it.", False),
           ("Cancel.", False), ("Yes, but change the title first.", None), ("No, click reply instead.", None)]
SITES = [("Open YouTube and search for lo-fi music.", "www.youtube.com"), ("Go to Gmail and open the latest message.", "mail.google.com"),
         ("Open YouTube Music and play something calm.", "music.youtube.com"), ("Open GitHub and show my pull requests.", "github.com"),
         ("Go to Netflix and continue watching.", "www.netflix.com"), ("Open Google Calendar and go to next week.", "calendar.google.com"),
         ("Open Wikipedia in Safari and search for Saturn.", "www.wikipedia.org"), ("Open Reddit and scroll down.", "www.reddit.com"),
         ("Open YouTube.", "www.youtube.com"), ("Open Gmail.", "mail.google.com"), ("Go to Netflix.", "www.netflix.com"),
         ("Open Reddit in Safari.", "www.reddit.com"), ("In TextEdit, type line two.", None), ("Open Calculator and multiply 6 by 7.", None)]
SETS = [("english US", "Samantha", ENGLISH), ("english IN", "Rishi", ENGLISH), ("hindi", "Lekha", HINDI), ("hinglish", "Lekha", HINGLISH)]


def words(text):
    text = re.sub(r"(?<=\d)\s*\+\s*(?=\d)", " + ", text.lower()).replace("%", " percent ")
    text = text.replace("text edit", "textedit").replace("twenty-seven", "27").replace("twenty seven", "27") \
        .replace("eighty-one", "81").replace("eighty one", "81").replace("you tube", "youtube").replace("यू ट्यूब", "यूट्यूब")
    return re.sub(r"[^\w\s+\u0900-\u097f]|।", " ", text).split()


def wer(ref, hyp):
    """Word errors of hyp and the number of reference words; a reference word may be a|b."""
    ref, hyp = [w.split("|") for w in ref.split()], words(hyp)
    prev = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        cur = [i]
        for j, h in enumerate(hyp, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (h not in r)))
        prev = cur
    return prev[-1], len(ref)


def say(text, voice):
    """16 kHz mono float32 speech with 192 ms of silence around it, as the endpointer cuts it."""
    with tempfile.NamedTemporaryFile(suffix=".wav") as f:
        subprocess.run(["say", "-v", voice, "-o", f.name, "--data-format=LEI16@16000", text], check=True)
        with wave.open(f.name) as w:
            x = np.frombuffer(w.readframes(w.getnframes()), np.int16) / np.float32(32768)
    loud = np.flatnonzero(np.abs(x) > 0.01)
    return np.pad(x[loud[0]:loud[-1] + 1], 3072)


def engine(name):
    """Return (decode, close)."""
    if name == "parakeet-v2-mlx":
        import mlx.core as mx
        from mlx_audio.stt import load
        m = load("mlx-community/parakeet-tdt-0.6b-v2")
        return lambda pcm: m.generate(mx.array(pcm)).text.strip(), lambda: None
    e = voice_models.Engine(voice_models.CATALOG[name])
    return e.decode, e.close


async def replay(clips, early):
    """Play clips 1.2 s apart. Return the transcripts, endpoint silences and final delays in ms, and the counters."""
    finals, silences, delays, at = [], [], [], {}

    def final(text):
        delays.append((time.perf_counter() - at["endpoint"]) * 1000)
        finals.append(text)
    tr = stt.Transcriber(lambda t: None, final, early=early)
    finish = tr._finish

    def finished():
        at["endpoint"] = time.perf_counter()
        silences.append((at["fed"] - at["speech_end"]) / 16)
        finish()
    tr._finish = finished
    at["fed"], gap, t0, pos = 0, np.zeros(19200, np.float32), time.perf_counter(), 0
    for pcm in clips:
        at["speech_end"] = pos + len(pcm) - 3072  # say() pads 192 ms
        x = np.concatenate([pcm, gap])
        for i in range(0, len(x) - 319, 320):
            await asyncio.sleep(max(0, t0 + (pos + i) / 16000 - time.perf_counter()))
            frame = av.AudioFrame.from_ndarray((x[i:i + 320] * 32767).astype(np.int16).reshape(1, -1), format="s16", layout="mono")
            frame.sample_rate, at["fed"] = 16000, pos + i + 320
            tr.feed(frame)
        pos += len(x) // 320 * 320
    await tr.close()
    return finals, silences, delays, tr.stats


def endpoint(names):
    rows = [(say(t, voice), ref) for voice in ("Samantha", "Rishi") for t, ref in ENGLISH + PAUSED]
    print("| model | early decode | silence before endpoint ms p50 / max | final after endpoint ms p50 / p95 | finals | reused | revoked | WER |")
    print("|---" * 8 + "|")
    for name in names:
        async def run():
            await stt.load(voice_models.CATALOG[name])
            for early in (9, 0.192):
                finals, silences, delays, stats = await replay([pcm for pcm, _ in rows], early)
                errors = [wer(ref, hyp) for (_, ref), hyp in zip(rows, finals)] if len(finals) == len(rows) else [(1, 1)]
                print(f"| {name} | {'yes' if early < 1 else 'no'} | {statistics.median(silences):.0f} / {max(silences):.0f} | "
                      f"{statistics.median(delays):.1f} / {statistics.quantiles(delays, n=20, method='inclusive')[-1]:.1f} | "
                      f"{len(finals)} of {len(rows)} | {stats['reused']} | {stats['revoked']} | "
                      f"{sum(e for e, _ in errors) / sum(n for _, n in errors):.1%} |", flush=True)
        asyncio.run(run())


async def prepared(clips):
    """Per clip: the final text and {host: ms before the final text that a partial first named it}."""
    rows, seen = [], {}

    def partial(text):
        for h in voice.hosts(text):
            seen.setdefault(h, time.perf_counter())

    def final(text):
        rows.append((text, {h: (time.perf_counter() - t) * 1000 for h, t in seen.items()}))
        seen.clear()
    tr = stt.Transcriber(partial, final)
    for pcm in clips:
        x, t0 = np.concatenate([pcm, np.zeros(19200, np.float32)]), time.perf_counter()
        for i in range(0, len(x) - 319, 320):
            await asyncio.sleep(max(0, t0 + i / 16000 - time.perf_counter()))
            frame = av.AudioFrame.from_ndarray((x[i:i + 320] * 32767).astype(np.int16).reshape(1, -1), format="s16", layout="mono")
            frame.sample_rate = 16000
            tr.feed(frame)
    await tr.close()
    return rows


def commands(names):
    for name in names:
        async def run():
            await stt.load(voice_models.CATALOG[name])
            for label, rows, check in (("stop phrases", STOP, voice.command), ("answers", ANSWERS, voice.answer)):
                for speaker in ("Samantha", "Rishi"):
                    texts = [stt._decode(say(t, speaker)) for t, _ in rows]
                    wrong = [(hyp, check(hyp)) for (_, want), hyp in zip(rows, texts) if check(hyp) is not want and check(hyp) != want]
                    print(f"{name} {label}, {speaker}: {len(rows) - len(wrong)} of {len(rows)} right {wrong or ''}", flush=True)
            got = await prepared([say(t, "Samantha") for t, _ in SITES])
            leads = [lead[want] for (_, want), (_, lead) in zip(SITES, got) if want in lead]
            extra = [h for (_, want), (_, lead) in zip(SITES, got) for h in lead if h != want]
            print(f"{name} sites: {len(leads)} of {sum(h is not None for _, h in SITES)} named in a partial, "
                  f"ms before the final text p50 {statistics.median(leads):.0f} min {min(leads):.0f}; other hosts looked up: {extra}")
        asyncio.run(run())


def main():
    if "--commands" in sys.argv:
        return commands([a for a in sys.argv[1:] if a in voice_models.CATALOG] or [voice_models.chosen().id])
    if "--endpoint" in sys.argv:
        return endpoint([a for a in sys.argv[1:] if a in voice_models.CATALOG] or [voice_models.chosen().id])
    names = [a for a in sys.argv[1:] if a != "--say"] or [m.id for m in voice_models.CATALOG.values() if m.installed]
    clips = [(label, [(say(t, voice), ref) for t, ref in rows]) for label, voice, rows in SETS]
    print(f"| model | load s | first decode ms | decode ms p50 / p95 | " + " | ".join(f"WER {label}" for label, _ in clips) + " |")
    print("|---" * (4 + len(clips)) + "|")
    for name in names:
        t = time.perf_counter()
        decode, close = engine(name)
        load = time.perf_counter() - t
        t = time.perf_counter()
        decode(clips[0][1][0][0])
        first, times, rates, texts = time.perf_counter() - t, [], [], []
        for label, rows in clips:
            errors = total = 0
            for pcm, ref in rows:
                for _ in range(RUNS):
                    t = time.perf_counter()
                    text = decode(pcm)
                    times.append((time.perf_counter() - t) * 1000)
                e, n = wer(ref, text)
                errors, total = errors + e, total + n
                texts.append(f"    {label}: {e}/{n} {text!r}")
            rates.append(f"{errors / total:.0%}")
        close()
        p95 = statistics.quantiles(times, n=20, method="inclusive")[-1]
        print(f"| {name} | {load:.2f} | {first * 1000:.0f} | {statistics.median(times):.1f} / {p95:.1f} | " + " | ".join(rates) + " |", flush=True)
        if "--say" in sys.argv:
            print("\n".join(texts), flush=True)


if __name__ == "__main__":
    main()
