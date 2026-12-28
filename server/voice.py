"""What spoken text means to the server itself: stop phrases, yes or no to a held action, and sites worth resolving early."""
import asyncio
import os
import re
import time
import unicodedata


LANGUAGES = tuple(os.environ.get("MOONWALK_LANGUAGES", "en,hi").split(","))  # codes of the languages the user speaks
SCRIPTS = {"DEVANAGARI": "hi mr ne sa", "ARABIC": "ar fa ur ps", "HIRAGANA": "ja", "KATAKANA": "ja",
           "KATAKANA-HIRAGANA": "ja", "CJK": "ja zh yue", "HANGUL": "ko", "CYRILLIC": "ru uk bg sr mk be kk", "GREEK": "el",
           "HEBREW": "he yi", "THAI": "th", "BENGALI": "bn as", "GURMUKHI": "pa", "GUJARATI": "gu", "TAMIL": "ta",
           "TELUGU": "te", "KANNADA": "kn", "MALAYALAM": "ml"}


def foreign(text):
    """True when most of the text is in a script that no language of the user is written in."""
    letters = [unicodedata.name(c, "").split(" ")[0] for c in text if c.isalpha()]
    return sum(s in SCRIPTS and not set(SCRIPTS[s].split()) & set(LANGUAGES) for s in letters) * 2 > len(letters)


def fold(text):
    """Lower case words without accents or punctuation, separated by single spaces."""
    text = "".join(c for c in unicodedata.normalize("NFD", text.lower().replace("'", "").replace("’", ""))
                   if not "\u0300" <= c <= "\u036f")  # Latin accents only; Devanagari vowel signs are kept
    return " ".join(re.sub(r"[^\w\u0900-\u097f]|[।॥_]", " ", unicodedata.normalize("NFC", text)).split())


def phrases(text):
    return {fold(p) for p in text.split("|")}


STOP_LISTENING = phrases(
    "stop listening|quit listening|dont listen|turn off|turn yourself off|turn off voice|turn off voice mode|voice off|"
    "turn off the mic|turn off mic|turn off the microphone|mute yourself|mute the mic|go to sleep|"
    "सुनना बंद करो|सुनना बंद कर दो|सुना बंद करो|सुनना बंद कर सकते हो|सुनना बंद कर सकते हैं|sunna band karo|sunna band kar do|"
    "sunna band kar sakte ho|apágate|apagarte|deja de escuchar|dejar de escuchar")
# By language, because a word of one can be anything in the noise of another.
STOP_TASK = {
    "en": phrases("stop|stop it|stop that|stop now|cancel|cancel it|cancel that|abort|never mind|nevermind"),
    "hi": phrases("रुको|रुक जाओ|बंद करो|ruko|ruk jao|band karo"),
    "es": phrases("para|detente|cancela"),
}
# Words inside a sentence that may ask to stop. They only pause the next step until the judge has answered.
STOP_WORDS = {
    "en": phrases("wait|hold on|pause|halt|enough|don't|not that"), "hi": phrases("रुकिए|रुकें|बंद|ruk|rukiye|bas|बस"),
    "es": phrases("espera|espere|pare|parar|basta"), "fr": phrases("arrête|arrêter|arrêtez|attends|stop"),
    "de": phrases("stopp|stop|hör auf|halte|warte"), "it": phrases("ferma|fermati|basta|aspetta"),
    "pt": phrases("pare|pára|parar|espere|espera"), "nl": phrases("stop|stoppen|wacht"),
    "pl": phrases("stop|przestań|stój|czekaj"), "vi": phrases("dừng"), "el": phrases("σταμάτα"), "ar": phrases("توقف|قف"),
    "zh": phrases("停|停止|停下|等等"), "ja": phrases("やめて|止めて|止まって|待って|ストップ"), "ko": phrases("그만|멈춰|잠깐"),
}
POLITE = phrases("please|okay|ok|hey|moonwalk|now|thanks")
# What else may stand around a STOP_LISTENING phrase.
ASKING = phrases("you can|can you|you could|could you|would you|will you|you may|just|for now|तुम|आप|अब|कृपया|प्लीज़|ज़रा|"
                 "tum|aap|ab|zara|puedes|podrías|por favor|ahora|ya")
YES = phrases("yes|yeah|yep|yup|yes sir|confirm|confirmed|approve|approved|allow|allow it|go ahead|do it|"
              "हाँ|हां|जी|जी हाँ|haan|haan ji|kar do|कर दो|sí|dale")
NO = phrases("no|nope|nah|no way|dont|do not|dont do it|deny|reject|cancel|cancel it|cancel that|stop|stop it|never mind|"
             "नहीं|नही|मत करो|रुको|nahi|nahin|mat karo|ruko")
# What may follow "yes" and still be only a confirmation. Anything else, such as "yes but change the title", is an instruction.
AFTER_YES = phrases("yes|yeah|dale|go|ahead|do|it|that|this|please|confirm|send|delete|remove|submit|pay|buy|purchase|हाँ|करो|कर|दो|karo|kar")
AFTER_NO = phrases("no|dont|do|not|it|that|this|send|delete|remove|submit|pay|buy|purchase|cancel|stop|thanks|please|मत|करो|mat|karo")
# "Allow, and do not ask again for this kind of action."
ALWAYS = phrases("always allow|always allow it|always allow this|allow always|always|always approve|yes always|"
                 "always yes|dont ask again|dont ask me again|allow and dont ask again")
THINKING = phrases("ok|okay|hmm|hm|um|uh|wait|wait a second|one second|hold on")
# Spoken backchannels/filler while a task is already running: never interrupt, cut, or queue.
# Speech-to-text writes quiet English "mm" or "uh" as うん or ん, so those count too.
FILLER_WORDS = phrases("ok|okay|um|uh|uhm|hmm|hm|ah|oh|well|so|and|right|yeah|yep|yup|mm|mmm|mhm|huh|"
                       "うん|ん|あ|え|う|お")
FILLER_PHRASES = phrases(
    "ok|okay|um|uh|uhm|hmm|hm|ah|oh|alright|all right|right|good|great|nice|cool|fine|sure|"
    "yeah|yep|yup|thanks|thank you|wait|wait a second|wait a sec|one second|one moment|hold on|"
    "okay good|ok good|okay nice|okay great|okay cool|okay thanks|okay alright|okay wait|okay hold on|"
    "oh okay|ah okay|yeah okay|okay yeah|ok yeah|alright good|good okay|mm hmm|uh huh")
# Leading words that do not change a reply to a held action: "okay, yeah" is a yes.
SOFT_LEAD = phrases("ok|okay|um|uh|uhm|hmm|hm|ah|oh|well|so|and")
STATUS_CHECKS = phrases(
    "what are you doing|what are you doing right now|what are you doing now|what are you up to|"
    "what is happening|whats happening|what happened|whats going on|what is going on|"
    "are you working|are you still working|still working|are you doing it|are you doing anything|"
    "are you still there|are you stuck|are you frozen|are you alive|"
    "are you done|are you finished|did you finish|did you finish it|did you complete it|did you do it|"
    "is it done|is it finished|how is it going|hows it going|how far along|how far along are you|"
    "status|whats the status|what is the status|progress|i dont see|i dont see it|i cant see it")
PIVOT_RE = re.compile(
    r"^(?:(?:ok|okay|hey|moonwalk|um|uh|well|so|no|wait|actually|sorry)[,.\s]+)*"
    r"(?:forget (?:this|that|it)(?! (?:i|my|we|our|he|she|they|the)\b)|never ?mind|scratch that|cancel (?:that|this)|stop (?:that|this)|"
    r"ignore (?:that|this)|drop (?:that|this)|abort (?:that|this)|disregard (?:that|this))"
    r"(?:[,.\s;:—-]+(?:and|then|just|instead|please|now)?[,.\s]*)+(.+)$",
    re.I,
)
CORRECTION_RE = re.compile(
    r"^(?:(?:ok|okay|wait|oh|um|uh|sorry|but)\s+)*"
    r"(?:(?:no|not|nope)\b|actually\b|i meant\b|make it\b|change (?:it|that) to\b)"
    r"|\b(?:but )?(?:no )?not \S+ \S+|\binstead$",
    re.I,
)
ADDITIVE_RE = re.compile(
    r"^(?:(?:ok|okay|oh|hey|moonwalk|um|uh|please|and)\s+)*"
    r"(?:also|then|next|after that|after this|plus|once you(?:re| are) done|when you(?:re| are) done)\b"
    r"|^and\s+(?:open|go|switch|launch|draw|color|make|write|type|create|add|click|search|find|close|save|"
    r"scroll|zoom|copy|paste|delete|move|rename|send|reply|compose|use|give|put|set|tell|show|check|put)\b"
    r"|\b(?:as well|too)$",
    re.I,
)
ACTION_START_RE = re.compile(
    r"^(?:(?:ok|okay|oh|hey|moonwalk|um|uh|please|now|can you|could you|would you|will you|just)\s+)*"
    r"(?:open|go to|switch to|launch|start|draw|color|colour|paint|fill|make|write|type|create|add|"
    r"click|press|tap|search|find|close|save|scroll|zoom|copy|paste|delete|remove|move|rename|"
    r"send|reply|compose|use|give|put|set|tell|show|check|select|turn|change)\b",
    re.I,
)


def spoken(*tables):
    """The phrases of the user's languages."""
    return {p for table in tables for code in LANGUAGES for p in table.get(code, ())}


def bare_command(said):
    """The folded words without ASKING and POLITE around them."""
    before = None
    while said != before:
        before = said
        for p in sorted(ASKING | POLITE, key=len, reverse=True):  # "for now" before "now"
            said = said.removeprefix(p + " ").removesuffix(" " + p)
    return said


def command(text):
    """"stop_listening" or "stop_task" if the whole utterance says only that, else None."""
    words = fold(text).split()
    while len(words) > 1 and words[0] in POLITE:
        words = words[1:]
    while len(words) > 1 and words[-1] in POLITE:
        words = words[:-1]
    for n in range(1, len(words)):  # "stop, stop, stop"
        if len(words) % n == 0 and words[:n] * (len(words) // n) == words:
            words = words[:n]
            break
    said = " ".join(words)
    # "Can you turn off" is the start of a request about something else.
    if said in STOP_LISTENING or (bare := bare_command(fold(text))) in STOP_LISTENING and bare != "turn off":
        return "stop_listening"
    return "stop_task" if said in spoken(STOP_TASK) else None


def cancels(text):
    """Whether a "stop_task" can also take back something agreed: "cancel that", but not "stop"."""
    return command(text) == "stop_task" and bool(re.search(r"\b(cancel|cancela|never ?mind)\b", fold(text)))


def may_mean_stop(text):
    """True when a word or phrase that could mean "stop" occurs anywhere in the text."""
    said = f" {fold(text)} "
    # Chinese, Japanese and Korean do not put spaces around words.
    return any(f" {p} " in said or p in said and re.search("[\u3040-\u30ff\u4e00-\u9fff\uac00-\ud7a3]", p)
               for p in spoken(STOP_TASK, STOP_WORDS))


def begins_with_stop(text):
    """True when the text says "stop" first, whatever follows: "Okay, stop, make it large"."""
    words = fold(text).split()
    while len(words) > 1 and words[0] in POLITE | SOFT_LEAD:
        words = words[1:]
    return f"{' '.join(words)} ".startswith(tuple(f"{p} " for p in spoken(STOP_TASK)))


def is_plain(text):
    """True for words the server itself acts on: a possible stop, a yes or a no."""
    return bool(command(text)) or may_mean_stop(text) or answer(text) in (True, False)


def pivot(text):
    """If text explicitly cancels/pivots away from the current task to a new one, return the cleaned new instruction."""
    m = PIVOT_RE.match(text.strip())
    if not m:
        return None
    rest = m.group(1).strip()
    # Must carry an actual replacement instruction, not just trailing politeness or punctuation.
    if not fold(rest) or fold(rest) in POLITE | FILLER_PHRASES:
        return None
    return rest


def is_filler(text):
    """True for pure spoken filler/backchannel that carries no instruction."""
    said = fold(text)
    if not said:
        return True
    words = said.split()
    return said in FILLER_PHRASES or (len(words) <= 4 and all(w in FILLER_WORDS for w in words))


def is_status_check(text):
    """True for a mid-task check-in asking what moonwalk is doing without requesting a new action."""
    words = fold(text).split()
    while len(words) > 1 and words[0] in POLITE | FILLER_WORDS:
        words = words[1:]
    if " ".join(words) in STATUS_CHECKS:
        return True
    while len(words) > 1 and words[-1] in POLITE | FILLER_WORDS:
        words = words[:-1]
    return " ".join(words) in STATUS_CHECKS


def is_correction(text):
    """True for a short self-correction to a spoken instruction in flight (e.g. 'no, not 4, 5', 'actually make it 8')."""
    said = fold(text)
    if not said or len(said.split()) > 12:
        return False
    return bool(CORRECTION_RE.search(said))


def is_followup_task(text):
    """True when a spoken utterance during an active voice task asks for a separate follow-up task rather than
    continuing or correcting the current fragment."""
    said = fold(text)
    if not said or is_correction(text):
        return False
    if ADDITIVE_RE.search(said):
        return True
    if ACTION_START_RE.search(said):
        return True
    return False


def may_become_command(partial):
    """True while a partial could still turn into a stop phrase, so the planner should not start on it."""
    said = fold(partial)
    return (any(p.startswith(said) for p in STOP_LISTENING | spoken(STOP_TASK))
            or any(p.startswith(bare_command(said)) for p in STOP_LISTENING))


def answer(text):
    """The reply to a held action: True, False, "always" (allow and remember), "wait" for filler that answers nothing, or
    None for another instruction."""
    said = fold(text)
    words = said.split()
    while len(words) > 1 and words[0] in SOFT_LEAD:
        words = words[1:]
    said = " ".join(words) if said not in THINKING else said
    if said in THINKING:
        return "wait"
    if said in ALWAYS:
        return "always"
    if said in NO or words and words[0] in NO and set(words[1:]) <= AFTER_NO:
        return False
    if said in YES or words and words[0] in YES and set(words[1:]) <= AFTER_YES:
        return True
    return None


# Semantic endpointing (complete / incomplete / normal) for adaptive silence hangover in stt.py.
INCOMPLETE_END = phrases(
    "and|or|but|also|so|then|next|plus|because|since|while|when|if|unless|until|before|after|whether|which|"
    "the|a|an|my|your|our|their|his|her|some|any|every|each|"
    "to|in|on|at|for|with|from|of|into|onto|by|about|as|than|like|through|between|under|over|without|toward|towards|"
    "okay|ok|um|uh|uhm|hmm|hm|er|erm|ah|oh|well|hey|moonwalk|wait|"
    "how|what|where|why|who|whom|whose|that"
)
# "that" after one of these is the object of a finished command ("copy that"), not the start of a clause.
THAT_OBJECT_VERBS = phrases("copy|paste|undo|redo|cut|do|delete|remove|select|save|send|close|open|read|repeat|fix|"
                            "try|play|stop|like|move|drag|type|show|hide|zoom|click|press")
INCOMPLETE_SUFFIXES = phrases(
    "can you|could you|would you|will you|do you|did you|are you|"
    "make it|make that|make this|give it|give me|show me|tell me|let me|let us|"
    "i want|i need|i would like|id like|and also|and then|hold on|one second|one moment|wait a second|wait a sec"
)
INCOMPLETE_BARE_VERBS = phrases(
    "open|close|click|double|type|write|search|find|draw|switch|launch|start|delete|remove|rename|move|drag|"
    "multiply|divide|add|subtract|select|set|change|create|make|give|put|send|press|hit|tap|scroll|zoom|go|turn|hide|show"
)
INCOMPLETE_CLAUSE_JOINERS = phrases("and|or|but|then|also|so|to")
COMPLETE_PHRASAL_IN = {("zoom", "in"), ("sign", "in"), ("log", "in"), ("check", "in")}
LEADING_SOFT = phrases("please|okay|ok|hey|moonwalk|just|now|um|uh|uhm|hmm|hm|well|oh|ah")
LEADING_MODALS = {("can", "you"), ("could", "you"), ("would", "you"), ("will", "you")}
TRAILING_POLITE = phrases("please|now|thanks")
COMPLETE_EXACT = phrases(
    "undo|redo|copy|paste|cut|save|clear|reload|refresh|bold|italic|underline|escape|enter|return|"
    "minimize|maximize|back|forward|quit|mute|unmute|pause|play|resume|"
    "new tab|open new tab|open a new tab|close tab|close this tab|close the tab|"
    "reopen tab|reopen last tab|reopen closed tab|reopen the last tab|reopen the closed tab|"
    "next tab|previous tab|prev tab|go back|go forward|"
    "reload page|reload the page|refresh page|refresh the page|"
    "zoom in|zoom out|reset zoom|actual size|"
    "new window|close window|close this window|close the window|"
    "minimize window|minimize this window|minimize the window|"
    "full screen|fullscreen|toggle fullscreen|exit fullscreen|"
    "scroll up|scroll down|scroll left|scroll right|"
    "scroll to top|scroll to the top|scroll to bottom|scroll to the bottom|"
    "page up|page down|go to top|go to bottom|"
    "select all|new document|new doc|new note|new file|new folder|"
    "make it bold|make it italic|copy that|copy it|copy this|paste it|paste that|paste here|"
    "cut that|cut it|delete it|delete that|delete this|save it|save that|save file|save the file|"
    "clear all|clear it|clear that|press enter|hit enter|press return|press escape|press tab|"
    "sign in|log in|sign out|log out"
)
COMPLETE_SHORT_VERBS = (
    ("switch", "to"), ("go", "to"),
    ("open",), ("launch",), ("hide",), ("quit",), ("close",), ("click",), ("press",), ("tap",),
)
CLAUSE_SPLITTERS = phrases("and|or|but|then|because|when|while|if|into|onto|from|with|for")
_NUM_WORD = (
    r"(?:\d+(?:\.\d+)?|zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|"
    r"thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|"
    r"(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:\s+(?:one|two|three|four|five|six|seven|eight|nine))?|"
    r"hundred|thousand)"
)
COMPLETE_MATH_RE = re.compile(
    rf"^(?:multiply\s+{_NUM_WORD}\s+(?:by|and|with)\s+{_NUM_WORD}"
    rf"|divide\s+{_NUM_WORD}\s+by\s+{_NUM_WORD}"
    rf"|add\s+{_NUM_WORD}\s+(?:and|to)\s+{_NUM_WORD}"
    rf"|subtract\s+{_NUM_WORD}\s+from\s+{_NUM_WORD}"
    rf"|{_NUM_WORD}\s+(?:multiplied by|divided by|times|plus|minus|over|x|[*+/-])\s+{_NUM_WORD})$",
    re.I,
)
INCOMPLETE_MATH_RE = re.compile(rf"^(?:multiply|divide|add|subtract)\s+{_NUM_WORD}$", re.I)


def _strip_leading_soft(words):
    i = 0
    while i < len(words):
        if words[i] in LEADING_SOFT:
            i += 1
        elif i + 1 < len(words) and (words[i], words[i + 1]) in LEADING_MODALS:
            i += 2
        else:
            break
    return words[i:]


def utterance_state(text):
    """Classify a partial or candidate transcript for adaptive silence endpointing.

    Returns:
      - "incomplete": trailing filler, conjunction, article, preposition, or unfinished starter (~700 ms hold)
      - "complete": crisp standalone command that can endpoint rapidly (~180 ms hold)
      - "normal": standard phrase (~320 ms hold)
    """
    said = fold(text)
    if not said:
        return "normal"
    words = said.split()
    last = words[-1]

    # 1. Incomplete trailing phrases and words take precedence so mid-thought pauses don't split one request.
    if len(words) >= 3 and " ".join(words[-3:]) in INCOMPLETE_SUFFIXES:
        return "incomplete"
    if len(words) >= 2 and " ".join(words[-2:]) in INCOMPLETE_SUFFIXES:
        return "incomplete"
    if last in INCOMPLETE_END:
        phrasal_in = last == "in" and len(words) >= 2 and (words[-2], last) in COMPLETE_PHRASAL_IN
        that_object = last == "that" and len(words) >= 2 and words[-2] in THAT_OBJECT_VERBS
        if not (phrasal_in or that_object):
            return "incomplete"

    core_words = _strip_leading_soft(words)
    if not core_words:
        return "incomplete"
    if len(core_words) == 1 and core_words[0] in INCOMPLETE_BARE_VERBS:
        return "incomplete"
    if len(words) >= 2 and words[-1] in INCOMPLETE_BARE_VERBS and words[-2] in INCOMPLETE_CLAUSE_JOINERS:
        return "incomplete"
    if INCOMPLETE_MATH_RE.fullmatch(" ".join(core_words)):
        return "incomplete"

    # 2. Complete standalone commands (voice commands, confirmations, fast-path actions, arithmetic, short verb+target).
    if command(text) is not None:
        return "complete"
    if answer(text) in (True, False):
        return "complete"

    trimmed = list(core_words)
    while len(trimmed) > 1 and trimmed[-1] in TRAILING_POLITE:
        trimmed.pop()
    core = " ".join(trimmed)
    if core in COMPLETE_EXACT:
        return "complete"
    # Preserve arithmetic operators (*, +, /, -) from the raw text for expressions like "6 * 7".
    raw_math = " ".join(re.sub(r"[^a-z0-9.*+/-]", " ", text.lower().replace("'", "")).split()).strip(".")
    raw_math_words = _strip_leading_soft(raw_math.split())
    while len(raw_math_words) > 1 and raw_math_words[-1] in TRAILING_POLITE:
        raw_math_words.pop()
    if COMPLETE_MATH_RE.fullmatch(core) or COMPLETE_MATH_RE.fullmatch(" ".join(raw_math_words)):
        return "complete"

    for prefix in COMPLETE_SHORT_VERBS:
        n = len(prefix)
        if len(trimmed) > n and tuple(trimmed[:n]) == prefix:
            rest = trimmed[n:]
            if 1 <= len(rest) <= 3 and not (set(rest) & CLAUSE_SPLITTERS):
                if len(rest) <= 2 or rest[0] not in ("the", "a", "an"):
                    return "complete"

    return "normal"


# Spoken names of sites, and the host their page loads from.
SITES = {fold(name): host for names, host in (
    ("youtube|you tube", "www.youtube.com"), ("youtube music", "music.youtube.com"), ("youtube studio", "studio.youtube.com"),
    ("gmail|g mail", "mail.google.com"), ("google|google search", "www.google.com"), ("google maps", "www.google.com"),
    ("google drive", "drive.google.com"), ("google docs|google doc", "docs.google.com"), ("google sheets|google sheet", "docs.google.com"),
    ("google calendar", "calendar.google.com"), ("google meet", "meet.google.com"), ("github|git hub", "github.com"),
    ("whatsapp web|whatsapp", "web.whatsapp.com"), ("netflix", "www.netflix.com"), ("instagram", "www.instagram.com"),
    ("linkedin|linked in", "www.linkedin.com"), ("twitter", "x.com"), ("reddit", "www.reddit.com"), ("amazon", "www.amazon.com"),
    ("wikipedia", "www.wikipedia.org"), ("chatgpt|chat gpt", "chatgpt.com"), ("claude", "claude.ai"), ("notion", "www.notion.so"),
    ("hacker news", "news.ycombinator.com"), ("stack overflow", "stackoverflow.com"),
    ("यूट्यूब", "www.youtube.com"), ("जीमेल", "mail.google.com"), ("गूगल", "www.google.com"),
) for name in names.split("|")}
LONGEST = max(len(s.split()) for s in SITES)
DOMAIN = re.compile(r"\b(?:[a-z0-9-]+\.)+(?:com|org|net|io|dev|ai|app|co|in|gov|edu)\b")


def hosts(text):
    """Hosts of the sites and domains named in text, longest name first at each word."""
    found, words, i = DOMAIN.findall(text.lower()), fold(DOMAIN.sub(" ", text.lower())).split(), 0
    while i < len(words):
        for n in range(min(LONGEST, len(words) - i), 0, -1):
            if host := SITES.get(" ".join(words[i:i + n])):
                found.append(host)
                i += n - 1
                break
        i += 1
    return list(dict.fromkeys(found))


class Resolver:
    """Looks hosts up through the system resolver, whose cache the browser shares. It opens no connection and no page."""
    TTL_S = 60
    MAX_PER_TEXT = 3

    def __init__(self):
        self.done = {}  # host -> time.monotonic() of the last lookup
        self.tasks = set()

    def prepare(self, text):
        for host in hosts(text)[:self.MAX_PER_TEXT]:
            if time.monotonic() - self.done.get(host, -self.TTL_S) >= self.TTL_S:
                self.done[host] = time.monotonic()
                t = asyncio.ensure_future(self._resolve(host))
                self.tasks.add(t)
                t.add_done_callback(self.tasks.discard)

    async def _resolve(self, host):
        t = time.monotonic()
        try:
            await asyncio.get_running_loop().getaddrinfo(host, 443)
            print(f"voice prepared dns {host} in {(time.monotonic() - t) * 1000:.0f} ms", flush=True)
        except OSError:
            pass
