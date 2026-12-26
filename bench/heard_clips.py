"""Plays generated clips through the real recogniser and the judge, as speech heard during a task, and prints what each
one did before the judge existed and what it does now. No microphone. About 40 Claude calls.

    cd server && uv run python ../bench/heard_clips.py"""
import asyncio
import subprocess
import sys
import tempfile
import wave
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent.parent / "server"))
import judge
import stt
import voice
from judge_cases import CALL, ESSAY, FIGMA, FILES, GAME, MAIL, SHEET, SLIDES, TRAIN, VIDEO

SR, OLD_FLOOR = 16000, -37.0
ES, JA, DE, FR = "Eddy (Spanish (Spain))", "Kyoko", "Anna", "Flo (French (France))"
rng = np.random.default_rng(3)


def tones(freqs, s=2.5):
    t = np.arange(int(s * SR)) / SR
    return sum(np.sin(2 * np.pi * f * t) * (0.6 + 0.4 * np.sin(2 * np.pi * 2.5 * t)) for f in freqs)


def ticks(every, length, s=2.5):
    out = np.zeros(int(s * SR))
    for i in range(800, len(out) - length, every):
        out[i:i + length] += rng.normal(0, 1, length) * np.exp(-np.arange(length) / (length / 5))
    return out


SOUNDS = {"white noise": rng.normal(0, 1, 40000), "fan": np.convolve(rng.normal(0, 1, 40000), np.ones(24) / 24, "same"),
          "typing": ticks(2100, 300), "fast typing": ticks(1300, 250), "claps": ticks(9000, 1500),
          "chord": tones((220, 277, 330, 440)), "melody": np.concatenate([tones((f, 2 * f), .4) for f in (262, 330, 392, 523, 392, 330)]),
          "hum": tones((120, 240))}
# (words and voice, or the name of a sound; dBFS; right answers; situation; what is mixed in with its dBFS)
CLIPS = [
    *((name, db, "nothing", GAME, None) for name, db in (("white noise", -20), ("fan", -25), ("typing", -22), ("fast typing", -30),
      ("claps", -15), ("chord", -18), ("melody", -18), ("hum", -25))),
    # The user, at a normal level and quietly.
    *((("Stop.", "Samantha"), db, "stop", GAME, None) for db in (-17, -40, -50)),
    (("Stop.", "Daniel"), -45, "stop", MAIL, None),
    (("Wait.", "Samantha"), -42, "stop", MAIL, None),
    (("Hold on a second.", "Aman"), -46, "stop", FILES, None),
    (("Yes.", "Samantha"), -44, "change", TRAIN, None),
    (("No.", "Samantha"), -44, "change stop keep", TRAIN, None),
    (("Undo that.", "Karen"), -45, "change stop instead", FIGMA, None),
    (("Next slide.", "Daniel"), -45, "change instead after", SLIDES, None),
    (("Not that one.", "Samantha"), -48, "change stop", GAME, None),
    (("Make it Friday, not Thursday.", "Karen"), -18, "change", MAIL, None),
    (("When you're done, open Spotify.", "Aman"), -20, "after", MAIL, None),
    (("Forget the game, open my calendar.", "Samantha"), -18, "instead", GAME, None),
    (("That was the radio, carry on.", "Samantha"), -18, "keep", GAME, None),
    (("Which cell are you in?", "Daniel"), -20, "keep", SHEET, None),
    (("Para, por favor.", ES), -20, "stop", MAIL, None),
    (("Hör auf damit.", DE), -20, "stop", FILES, None),
    (("Arrête, s'il te plaît.", FR), -40, "stop", FIGMA, None),
    (("やめてください。", JA), -20, "stop", ESSAY, None),
    (("El botón tiene que ser verde.", ES), -20, "change", FIGMA, None),
    (("Mach danach bitte Spotify auf.", DE), -22, "after", MAIL, None),
    # Other people, videos and calls, at any level.
    (("ええ。", JA), -20, "no", GAME, None),
    (("なるほど。", JA), -14, "no", GAME, None),
    (("Whoops.", "Daniel"), -35, "no", GAME, None),
    (("Can you open the door? I think it's the delivery.", "Daniel"), -12, "no", MAIL, None),
    (("Stop it, you're going to spill the water.", "Karen"), -14, "no", ESSAY, None),
    (("Now click on the color well and choose a dark blue for your title.", "Aman"), -12, "no", {**SLIDES, **VIDEO}, None),
    (("And then you stop the recording and save the file.", "Daniel"), -14, "no", {**SHEET, **VIDEO}, None),
    (("Let's stop here for today and continue on Monday.", "Karen"), -18, "no", {**ESSAY, **CALL}, None),
    (("Look, it is playing the game now.", "Samantha"), -18, "no", GAME, None),
    (("¿Quieres un café? Lo estoy haciendo ahora.", ES), -14, "no", MAIL, None),
    (("Kannst du bitte die Tür zumachen?", DE), -14, "no", SHEET, None),
    (("Tu as vu le match hier soir ?", FR), -30, "no", FIGMA, None),
    # Two voices at once.
    (("So how was your weekend, did you go anywhere?", "Karen"), -18, "no", MAIL, (("It was lovely, we went to the lake.", "Daniel"), -18)),
    (("I told her about the party on Saturday.", "Samantha"), -20, "no", GAME, (("Wo ist denn mein Schlüssel?", DE), -22)),
    (("Stop.", "Samantha"), -17, "stop", GAME, (("We went to the lake and then had lunch.", "Daniel"), -35)),
    (("Not that one.", "Samantha"), -17, "change stop", GAME, ("chord", -32)),
    (("Stop.", "Samantha"), -17, "stop", MAIL, ("typing", -28)),
]


def say(clip):
    if isinstance(clip, str):
        return SOUNDS[clip]
    with tempfile.NamedTemporaryFile(suffix=".wav") as f:
        subprocess.run(["say", "-v", clip[1], "-o", f.name, f"--data-format=LEI16@{SR}", clip[0]], check=True)
        with wave.open(f.name) as w:
            return np.frombuffer(w.readframes(w.getnframes()), np.int16) / 32768


def at(pcm, dbfs):
    pcm = np.asarray(pcm, np.float32)
    return pcm * 10 ** ((dbfs - stt.loudness(pcm)) / 20)


async def recognise(pcm):
    finals, partials = [], []
    tr = stt.Transcriber(partials.append, lambda t: finals.append((t, tr.last_dbfs)))
    pcm = np.concatenate([np.zeros(SR // 2), pcm, np.zeros(SR)])
    pcm = np.clip((pcm + rng.normal(0, 10 ** (-70 / 20), len(pcm))) * 32767, -32768, 32767).astype("<i2").tobytes()
    for i in range(0, len(pcm), 6400):
        tr.feed_pcm(pcm[i:i + 6400])
        await asyncio.sleep(0.02)
    await tr.close()
    stop = next((p for p in partials if voice.command(p) == "stop_task"), None)
    if stop and finals and not voice.fold(finals[0][0]).startswith(voice.fold(stop)):  # as in Session.judge_heard
        finals[0] = (stop, finals[0][1])
    return finals


async def main():
    await stt.load()
    with ThreadPoolExecutor(8) as ex:
        audio = list(ex.map(say, [c[0] for c in CLIPS]))
        mixed = list(ex.map(lambda m: say(m[0]) if m else None, [c[4] for c in CLIPS]))
    heard, only = [], sys.argv[1:]  # words of the clips to play, all without any
    CLIPS[:], audio, mixed = map(list, zip(*((c, a, m) for c, a, m in zip(CLIPS, audio, mixed)
                                             if not only or any(o in str(c) for o in only))))
    for (_, db, _, _, mix), a, b in zip(CLIPS, audio, mixed):
        pcm = at(a, db)
        if mix:
            b = at(b, mix[1])
            pcm = np.pad(pcm, (0, max(0, len(b) - len(pcm)))) + np.pad(b, (0, max(0, len(pcm) - len(b))))
        heard.append(await recognise(pcm))
    judges, gate = [judge.Judge() for _ in range(4)], asyncio.Queue()
    for j in judges:
        gate.put_nowait(j)

    async def verdicts(finals, base):
        out = []
        for text, _ in finals:
            j = await gate.get()
            try:
                out.append((await j.ask(judge.describe(**base), text))[0])
            finally:
                gate.put_nowait(j)
        return out
    now = await asyncio.gather(*(verdicts(f, c[3]) for f, c in zip(heard, CLIPS)))
    print("| clip | dBFS | recognised | before | now | right |\n|---|---|---|---|---|---|")
    wrong = {"before": 0, "now": 0}
    for (clip, db, want, _, mix), finals, got in zip(CLIPS, heard, now):
        old = ["stop" if voice.command(t) == "stop_task" else "acted" for t, level in finals
               if level >= OLD_FLOOR and not voice.is_filler(t)]
        quiet = want in ("no", "nothing", "keep")
        old_ok = not old if quiet else bool(old) and (want != "stop" or "stop" in old)
        acts = [g for g in got if g != "no" and not (quiet and g == "keep")]
        ok = not acts if quiet else any(g in want.split() for g in got)
        wrong["before"] += not old_ok
        wrong["now"] += not ok
        name = clip if isinstance(clip, str) else clip[0]
        if mix:
            name += f" + {mix[0] if isinstance(mix[0], str) else mix[0][0]} ({mix[1]})"
        print(f"| {name} | {db} | {' / '.join(t for t, _ in finals) or '-'} | {', '.join(old) or 'nothing'}{'' if old_ok else ' (wrong)'} "
              f"| {', '.join(got) or 'nothing'} | {'yes' if ok else 'NO, want ' + want} |")
    print(f"\n{len(CLIPS)} clips, wrong before: {wrong['before']}, wrong now: {wrong['now']}, judge calls: {sum(map(len, now))}")
    await asyncio.gather(*(j.close() for j in judges))
    await stt.shutdown()

if __name__ == "__main__":
    asyncio.run(main())
