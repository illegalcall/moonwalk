"""Which language setup writes English, Hindi and mixed speech as spoken, and never writes noise or other people's speech
in a language the user does not speak. Generated speech, clean and with background speech, music and room noise.

    cd server && MOONWALK_HOME=<dir with Models/> uv run python ../bench/stt_lang.py CONFIG [CONFIG ...] [--say]

CONFIG is one of CONFIGS below, or engine:MODEL for voice_models.Engine with MOONWALK_LANGUAGES. The clips are generated once into $MOONWALK_HOME/stt-lang-clips.npz.
"""
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "server"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import voice_models
from stt_models import say, wer

SR = 16000
ENGLISH = [  # spoken, reference; a|b accepts either spelling
    ("Open a new tab and search for the weather tomorrow.", "open a new tab and search for the weather tomorrow"),
    ("Turn the volume down a little.", "turn the volume down a little"),
    ("Click the second result.", "click the second|2nd result"),
    ("Scroll down to the comments.", "scroll down to the comments"),
    ("Type hello world in the search box.", "type hello world in the search box"),
    ("Go back to the previous page.", "go back to the previous page"),
    ("Play the next video.", "play the next video"),
    ("Pause the music.", "pause the music"),
    ("Close this window.", "close this window"),
    ("Reply to the last message and say that I am running late.",
     "reply to the last message and say that i am running late"),
    ("What time is it in London right now?", "what time is it in london right now"),
    ("Make the text bigger.", "make the text bigger"),
    ("Draw an arrow to the settings button.", "draw an arrow to the settings button"),
    ("Move this file to the downloads folder.", "move this file to the downloads folder"),
    ("Show me the battery level.", "show me the battery level"),
    ("Keep going until the end.", "keep going until the end"),
    ("Read the first paragraph out loud.", "read the first|1st paragraph out loud"),
    ("Add milk and bread to the shopping list.", "add milk and bread to the shopping list"),
    ("Select all and copy it.", "select all and copy it"),
    ("Zoom in on the map.", "zoom in on the map"),
    ("Find a cheap flight to Delhi next Friday.", "find a cheap flight to delhi next friday"),
    ("Who is winning the game right now?", "who is winning the game right now"),
    ("Set a timer for ten minutes.", "set a timer for ten|10 minutes"),
    ("Explain what is on the screen.", "explain what is on the screen"),
]
SHORT_EN = [(w + ".", ref) for w, ref in (("Yes", "yes"), ("No", "no"), ("Stop", "stop"), ("Okay", "okay|ok"),
            ("Next", "next"), ("Back", "back"), ("Done", "done"), ("Cancel", "cancel"), ("Wait", "wait"),
            ("Again", "again"))]
HINDI = [
    ("अगला वीडियो चलाओ।", "अगला|agla वीडियो|video चलाओ|chalao"),
    ("आवाज़ थोड़ी कम करो।", "आवाज़|आवाज|awaaz|awaz थोड़ी|थोडी|thodi कम|kam करो|karo"),
    ("पिछले पेज पर वापस जाओ।", "पिछले|pichhle|pichle पेज|page पर|par वापस|wapas जाओ|jao"),
    ("यह खिड़की बंद करो।", "यह|ये|ye|yeh खिड़की|खिडकी|khidki बंद|band करो|karo"),
    ("नीचे स्क्रॉल करो।", "नीचे|niche स्क्रॉल|स्क्रोल|scroll करो|karo"),
    ("मुझे कल का मौसम बताओ।", "मुझे|mujhe कल|kal का|ka मौसम|mausam बताओ|batao"),
    ("गाना रोक दो।", "गाना|gaana|gana रोक|rok दो|do"),
    ("पहला नतीजा खोलो।", "पहला|pehla नतीजा|natija|nateeja खोलो|kholo"),
    ("दस मिनट का टाइमर लगाओ।", "दस|das|10 मिनट|minute|minutes का|ka टाइमर|timer लगाओ|lagao"),
    ("सारा टेक्स्ट कॉपी करो।", "सारा|sara टेक्स्ट|text कॉपी|copy करो|karo"),
    ("स्क्रीन पर तीर बनाओ।", "स्क्रीन|screen पर|par तीर|teer बनाओ|banao"),
    ("अब कौन जीत रहा है?", "अब|ab कौन|kaun जीत|jeet रहा|raha है|hai"),
]
SHORT_HI = [("हाँ।", "हाँ|हां|haan|han"), ("नहीं।", "नहीं|नही|nahi|nahin"), ("रुको।", "रुको|ruko"), ("बस।", "बस|bas"),
            ("ठीक है।", "ठीक|theek|thik है|hai"), ("आगे।", "आगे|aage"), ("चलो।", "चलो|chalo")]
HINGLISH = [  # as Devanagari with English words, as romanized, reference
    ("दो notebook order करो।", "Do notebook order karo.", "दो|do|2 notebook|नोटबुक order|ऑर्डर करो|karo"),
    ("इसको print करना है।", "Isko print karna hai.", "इसको|isko print|प्रिंट करना|karna है|hai"),
    ("volume थोड़ा कम करो।", "Volume thoda kam karo.", "volume|वॉल्यूम थोड़ा|थोडा|thoda कम|kam करो|karo"),
    ("next video चलाओ।", "Next video chalao.", "next|नेक्स्ट video|वीडियो चलाओ|chalao"),
    ("इस page को scroll करो।", "Is page ko scroll karo.", "इस|is page|पेज को|ko scroll|स्क्रॉल करो|karo"),
    ("main problem क्या है?", "Main problem kya hai?", "main|मेन|में problem|प्रॉब्लम|प्रोब्लम क्या|kya है|hai"),
    ("search box में weather लिखो।", "Search box mein weather likho.",
     "search|सर्च box|बॉक्स में|mein|me weather|वेदर लिखो|likho"),
    ("यह window बंद करो।", "Yeh window band karo.", "यह|ये|ye|yeh window|विंडो बंद|band करो|karo"),
    ("second result पे click करो।", "Second result pe click karo.",
     "second|सेकंड|2nd result|रिजल्ट पे|pe|पर|par click|क्लिक करो|karo"),
    ("कल सुबह का alarm set करो।", "Kal subah ka alarm set karo.", "कल|kal सुबह|subah का|ka alarm|अलार्म set|सेट करो|karo"),
    ("सबसे सस्ता option दिखाओ।", "Sabse sasta option dikhao.", "सबसे|sabse सस्ता|sasta option|ऑप्शन दिखाओ|dikhao"),
    ("मम्मी को message भेजो कि मैं late हूँ।", "Mummy ko message bhejo ki main late hoon.",
     "मम्मी|mummy को|ko message|मैसेज भेजो|bhejo कि|ki मैं|main late|लेट हूँ|हूं|hoon|hun"),
    ("थोड़ा zoom in करो।", "Thoda zoom in karo.", "थोड़ा|थोडा|thoda zoom|ज़ूम|जूम in|इन करो|karo"),
    ("नाम और नंबर भी add करो।", "Naam aur number bhi add karo.",
     "नाम|naam और|aur|or नंबर|number भी|bhi add|ऐड करो|karo"),
    ("settings button पे arrow बना दो।", "Settings button pe arrow bana do.",
     "settings|सेटिंग्स button|बटन पे|pe|पर|par arrow|एरो|ऐरो बना|bana दो|do"),
    ("अभी कौन जीत रहा है?", "Abhi kaun jeet raha hai?", "अभी|abhi कौन|kaun जीत|jeet रहा|raha है|hai"),
]
BACKGROUND = [  # other people near the Mac
    ("Mónica", "Mañana vamos a la playa con mis primos y después comemos en casa de la abuela."),
    ("Kyoko", "今日はとても寒いので、温かいお茶を飲みながら家で映画を見ましょう。"),
    ("Thomas", "Nous avons regardé le match hier soir et tout le monde était très content du résultat."),
    ("Tingting", "我们明天早上八点在公司门口见面，然后一起去开会。"),
    ("Majed", "سنذهب إلى السوق غدا لشراء الخضار والفواكه الطازجة للعائلة."),
]
SETS = [  # label, voices, rows of (spoken, reference)
    ("english US", ("Samantha", "Flo (English (US))"), ENGLISH),
    ("english IN", ("Rishi", "Aman (English (India))"), ENGLISH),
    ("short english", ("Samantha", "Rishi"), SHORT_EN),
    ("hindi", ("Lekha",), HINDI),
    ("short hindi", ("Lekha",), SHORT_HI),
    ("hinglish", ("Lekha",), [(d, ref) for d, _, ref in HINGLISH]),
    ("hinglish roman", ("Rishi",), [(r, ref) for _, r, ref in HINGLISH]),
]
CONDITIONS = ("clean", "speech", "music", "room")
SNR_DB = 10
# A letter in neither the Latin nor the Devanagari script: speech written in a language nobody here spoke.
FOREIGN = re.compile(r"[^\W\d_a-zA-Z\u00c0-\u024f\u0900-\u097f]")
ACCENTED = re.compile(r"[\u00c0-\u024f]")  # Latin letters English and romanized Hindi do not use: Spanish, French


def rms(x):
    return float(np.sqrt(np.mean(x ** 2))) + 1e-9


def music(n, seed):
    """Chords with a beat, like a song playing in the room."""
    rng, t = np.random.default_rng(seed), np.arange(n) / SR
    out = np.zeros(n, np.float32)
    for k, start in enumerate(range(0, n, SR // 2)):
        root = 110 * 2 ** (rng.integers(0, 12) / 12)
        seg = slice(start, min(n, start + SR // 2))
        env = np.exp(-3 * (t[seg] - t[start]))
        for ratio in (1, 1.26, 1.5, 2):
            out[seg] += (np.sin(2 * np.pi * root * ratio * t[seg]) * env).astype(np.float32)
        out[start:start + 800] += rng.normal(0, 0.6, min(800, n - start)).astype(np.float32) * np.exp(-np.arange(min(800, n - start)) / 150)
    return out


def room(n, seed):
    """Fan or traffic hiss with mains hum."""
    rng = np.random.default_rng(seed)
    white = np.fft.rfft(rng.normal(0, 1, n))
    pink = np.fft.irfft(white / np.sqrt(np.arange(1, len(white) + 1)), n)
    return (pink / rms(pink) + 0.3 * np.sin(2 * np.pi * 50 * np.arange(n) / SR)).astype(np.float32)


def loop(x, n, offset):
    return np.resize(np.roll(x, -offset), n)


def clips():
    """{(set, condition): [(pcm, reference)]}, and the noise-alone clips [(label, pcm)]; cached."""
    import os
    cache = Path(os.environ.get("MOONWALK_HOME", "/tmp")) / "stt-lang-clips.npz"
    if cache.exists():
        data = np.load(cache, allow_pickle=True)
        return data["speech"].item(), list(data["alone"])
    babble = [say(text, v) for v, text in BACKGROUND]
    speech, k = {}, 0
    for label, voices, rows in SETS:
        clean = [(say(text, voices[i % len(voices)]), ref) for i, (text, ref) in enumerate(rows)] + (
            [(say(text, voices[1]), ref) for text, ref in rows] if len(voices) > 1 and label.startswith("english ") else [])
        for cond in CONDITIONS:
            out = []
            for pcm, ref in clean:
                k += 1
                if cond == "clean":
                    out.append((pcm, ref))
                    continue
                bg = {"speech": lambda: loop(babble[k % len(babble)], len(pcm), k * 997),
                      "music": lambda: music(len(pcm), k), "room": lambda: room(len(pcm), k)}[cond]()
                out.append(((pcm + bg * rms(pcm) / rms(bg) / 10 ** (SNR_DB / 20)).astype(np.float32), ref))
            speech[(label, cond)] = out
    level = 0.05
    alone = [(f"speech {v}", (loop(b, 2 * SR, 0) * level / rms(b)).astype(np.float32)) for (v, _), b in zip(BACKGROUND, babble)]
    alone += [(f"{name} {s}", (f(2 * SR, s) * level / rms(f(2 * SR, s))).astype(np.float32))
              for name, f in (("music", music), ("room", room)) for s in (1, 2)]
    alone += [("speech far", (loop(babble[0], 2 * SR, 3000) * level * 0.3 / rms(babble[0])).astype(np.float32))]
    np.savez(cache, speech=np.array(speech, dtype=object), alone=np.array(alone, dtype=object))
    return speech, alone


class Models:
    """Loaded models by id; decode(id, pcm, language) returns (text, detected language)."""

    def __init__(self):
        import transcribe_cpp
        transcribe_cpp.set_log_callback(None)
        self.tc, self.loaded = transcribe_cpp, {}

    def decode(self, mid, pcm, language=None):
        if mid not in self.loaded:
            m = self.tc.Model(voice_models.download(voice_models.CATALOG[mid]))
            s = m.session()
            for seconds in (1, 4):
                s.run(np.zeros(seconds * SR, np.float32), timestamps="none")
            self.loaded[mid] = (m, s)
        try:
            r = self.loaded[mid][1].run(pcm, language=language, timestamps="none")
        except self.tc.OutputTruncated as e:  # also OutputRepetition: the text before it is kept
            r = e.partial_result
        return r.text.strip(), r.language


LANGS = ("en", "hi")  # the user's languages


def doubtful(text):
    return bool(FOREIGN.search(text) or ACCENTED.search(text))


def qwen_checked(m, pcm, again):
    """Qwen3 picks the language; when it picks none of the user's, decode again with `again` fixed."""
    text, lang = m.decode("qwen3-asr", pcm)
    if lang and lang not in LANGS:
        return m.decode("qwen3-asr", pcm, again)[0], 2
    return text, 1


DEVANAGARI = re.compile(r"[\u0900-\u097f]")


def qwen_routed(m, pcm):
    """Qwen3 picks the language. When it picks none of the user's, Hindi is fixed; Qwen3 still writes English as
    English then, so a text without Devanagari is decoded again with English fixed."""
    text, lang = m.decode("qwen3-asr", pcm)
    if not lang or lang in LANGS:
        return text, 1
    text = m.decode("qwen3-asr", pcm, "hi")[0]
    if DEVANAGARI.search(text):
        return text, 2
    return m.decode("qwen3-asr", pcm, "en")[0], 3


CONFIGS = {  # name: pcm -> (text, decodes)
    "qwen-routed": qwen_routed,
    "cohere": lambda m, pcm: (m.decode("cohere-2-nano", pcm)[0], 1),
    "cohere-en": lambda m, pcm: (m.decode("cohere-2-nano", pcm, "en")[0], 1),
    "qwen": lambda m, pcm: (m.decode("qwen3-asr", pcm)[0], 1),
    "qwen-en": lambda m, pcm: (m.decode("qwen3-asr", pcm, "en")[0], 1),
    "qwen-hi": lambda m, pcm: (m.decode("qwen3-asr", pcm, "hi")[0], 1),
    "qwen-checked-hi": lambda m, pcm: qwen_checked(m, pcm, "hi"),
    "qwen-checked-en": lambda m, pcm: qwen_checked(m, pcm, "en"),
    # Cohere first; Qwen3 again when Cohere's text is in another script or has accents nobody here uses.
    "cohere-then-qwen": lambda m, pcm: (lambda t: (t, 1) if not doubtful(t) else (m.decode("qwen3-asr", pcm)[0], 2))(
        m.decode("cohere-2-nano", pcm)[0]),
}


def run(name, show):
    speech, alone = clips()
    if name.startswith("engine:"):  # the server's own decode, with MOONWALK_LANGUAGES
        server_engine = voice_models.Engine(voice_models.CATALOG[name[7:]])
        CONFIGS[name] = lambda m, pcm: (server_engine.decode(pcm), 1)
    m, fn = Models(), CONFIGS[name]
    fn(m, speech[("english US", "clean")][0][0])  # loads every model the config uses
    times, rows, seconds = [], {}, []
    for (label, cond), items in speech.items():
        errors = total = foreign = 0
        for pcm, ref in items:
            t = time.perf_counter()
            text, n = fn(m, pcm)
            times.append((time.perf_counter() - t) * 1000)
            seconds.append(n)
            e, w = wer(ref, text)
            errors, total, foreign = errors + e, total + w, foreign + doubtful(text)
            if show and (e or doubtful(text)):
                print(f"    {label}/{cond}: {e}/{w} {text!r}")
        rows[(label, cond)] = (errors / total, foreign, len(items))
    written = []
    for label, pcm in alone:
        text, _ = fn(m, pcm)
        written.append((label, text))
        if show:
            print(f"    alone {label}: {text!r}")
    p95 = statistics.quantiles(times, n=20, method="inclusive")[-1]
    print(f"\n## {name}: decode ms p50 {statistics.median(times):.0f} p95 {p95:.0f}, second decodes "
          f"{sum(n > 1 for n in seconds)} of {len(seconds)}")
    print("| set | " + " | ".join(CONDITIONS) + " |\n|---" * 1 + "|---" * len(CONDITIONS) + "|")
    for label, _, _ in SETS:
        cells = [f"{rows[(label, c)][0]:.0%} ({rows[(label, c)][1]} foreign)" for c in CONDITIONS]
        print(f"| {label} | " + " | ".join(cells) + " |")
    total = sum(r[2] for r in rows.values())
    print(f"foreign or accented text: {sum(r[1] for r in rows.values())} of {total} speech clips; "
          f"noise or other people alone: {sum(bool(t) for _, t in written)} of {len(written)} written, "
          f"{sum(doubtful(t) for _, t in written)} in another language")


if __name__ == "__main__":
    for config in [a for a in sys.argv[1:] if not a.startswith("--")]:
        run(config, "--say" in sys.argv)
