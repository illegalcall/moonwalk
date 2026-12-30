"""Claude Code CLI adapter with one persistent process for checked plans."""
import asyncio
import collections
import functools
import hashlib
import math
import json
import os
import re
import signal
import sys
import time
import uuid
from types import SimpleNamespace
from urllib.parse import urlsplit

import annotate
import artifacts
import clock
import fastpath
import live
import short
from home import HOME
import memory
import stt_correct
import telemetry
from local_voice import DICTATION_GAP_S, LocalVoice, new_local
from pictures import (FINE_TILES, LONG_EDGE, PICTURE_LONG_EDGE, View, crop, cut, differ, encode_frame, image, is_canvas_context, lost_tiles,
                      names_element, should_crop_window, step_showed)
from pictures import MAX_IMAGE_TOKENS, jpeg  # noqa: F401  for eyes.py and models.py
from quote import quote
from replies import MAX_POINTS, ReplyScanner, _reply, parse_choices, parse_points, points_text
from results import (_inside, _same, carried_out, describe_plan, describe_result, displays_note, failure_note, has_settled, look_limit, mark_plan, new_name,
                      says_more, shows_a_page, shows_result, still_there, unchecked_drag, windows_note)
from server import FIELD_ROLES, LOCAL_ACTIONS, is_password, first_since, percentiles, report_task, step_label
from steps import (MAX_TIMES, TIMED, _hold, _num, _region, _selector, _times, by_field, can_send, check_check, drop_empty_contains, goes_with,
                   named_once, once_enabled, rows_kept, seen_points, spread, time_key, written_in)


CLAUDE = ["claude"]
MODEL = os.environ.get("MOONWALK_CLAUDE_MODEL", "sonnet")
MAX_CALLS = int(os.environ.get("MOONWALK_CLAUDE_MAX_CALLS", "400"))  # per instruction, correction turns included
STUCK_REPEATS = 3  # the same step failing the same way, or the same plan on an unchanged screen, this often ends a task
# "20 times", "20 more times", "20x", also in the other languages the user speaks.
TIMES = re.compile(r"\b(\d+)\s*(?:\w+\s+)?(?:times?|x|mal|veces|vez|fois|volte|vezes|baar|bar|बार)\b|\b(\d+)\s*[回次]")
MAX_AX_CHARS = 12000  # about 3k tokens
EFFORTS = ("low", "medium", "high", "xhigh", "max")
# After each command: wait for AX activity of the app since it was sent and a new frame, then this long without activity,
# within [SETTLE_MIN_S, SETTLE_MAX_S], so the next call sees the screen the command produced.
SETTLE_QUIET_S, SETTLE_MIN_S, SETTLE_MAX_S = 0.1, 0.15, 1.5
DICTATED = (' Words that go on with that text are more of it, also when they sound like a command or a question: type only them, '
            'with a space before them. A question or a request to you is not typed, and talk with someone else stays "not an instruction".')
HISTORY = 5
# The CLI keeps a conversation on disk per working directory; --resume finds it only from the same one.
CLAUDE_CWD = os.environ.get("MOONWALK_CLAUDE_CWD", os.path.join(HOME, "claude"))
CONVERSATION = os.environ.get("MOONWALK_CONVERSATION", os.path.join(HOME, "conversation.json"))
# The CLI's prompt cache was still there after 6 and 18 idle minutes and gone after 65 (an hour's lifetime); while the
# user is at the Mac a short turn renews it before that.
WARM_S = float(os.environ.get("MOONWALK_WARM_S", "3000"))
WARM_CHECK_S = 5
PRESENT_S = 120  # a screen frame this recent means someone is at the Mac (frames stop while it sleeps or is locked)
# The CLI's own shortening runs in the middle of a call and makes it wait 18-27 s, so it is off; a shorter copy of
# the conversation is built in the background from this many input tokens, during a task too.
COMPACT_AT = int(os.environ.get("MOONWALK_COMPACT_AT", "200000"))
# Also from this many bytes since the last copy, most of them pictures: after a cut turn the CLI uploads the whole
# conversation again, at about 1 s per MB. That copy waits for the next request, as a running one may need its old screens.
COMPACT_BYTES = int(os.environ.get("MOONWALK_COMPACT_BYTES", "2000000"))
LONG_CONVERSATION = 100000  # input tokens; a shorter one fits every model
HANDOVER_CHARS = 60000  # above this, the oldest requests in a handover are summarized by the model
CANVAS_MAX_STEPS = int(os.environ.get("MOONWALK_CANVAS_MAX_STEPS", "12"))  # a longer plan than asked for still runs up to this
CALL_TIMEOUT_S = 45  # a CLI turn that does not finish in this long is dropped and its process replaced
MAX_REPLY_CHARS = 6000  # of a reply without its long texts, see endless(); a JSON plan or done reply is far shorter
ARTIFACT_REPLY_CHARS = 24000  # the same with a page or an artifact
LONG_REPLIES = ("create_artifact",)
MAX_PASTE = 512 * 1024  # bytes the client puts on the clipboard for clipboard_paste
ARTIFACT_TIMEOUT_S = 180  # and streams for longer than CALL_TIMEOUT_S
DRAWING = ("annotate", "clear_overlay", "say")
SETUP_STEPS = ("open_app", "switch_screen", "history")  # a plan of only these never ends the task, however it says "finish"
# The screenshot for these, for canvas and sparse-AX windows, for instructions that point at something small, and after
# an action that missed, carries the coordinate grid (draw_grid).
SHARP = re.compile(r"\b(drag|resize|divider|splitter|sidebar|border|edge|widen|narrow|pane|draw|sketch|paint|diagram|"
                   r"doodle|illustrate|canvas|whiteboard|annotate)\b", re.I)
LOCATE = re.compile(r"\b(click|press|tap|select|locate|find|point|button|icon|sidebar|tab|menu|toolbar|where)\b", re.I)
# Words that point at something: these turns show where the pointer is (draw_mark) and a close-up of the place.
POINTS_AT = re.compile(r"\b(this|that|these|those|here|pointer|cursor|mouse|pointing|hovering)\b", re.I)
CLOSE_UP = (480, 320)  # points; no sharp piece is smaller
MAX_PIECES = 4  # sharp pieces in one turn
WATCH_LONG_EDGE = 1024  # pictures of a watch step
MISSED = re.compile(r"failed|refused|not run|no change|did not|not found", re.I)
OBSERVATION_TIMEOUT_S = 2
# A still screen sends no news, only its last video frame again after 0.5 to 1 s. After a step the client saw settle, the next
# call starts this long after it, and its reply is held until that frame shows that nothing changed late, see held_back.
SETTLED_S = 0.2
READ_S = 0.1  # and this much longer: a call that waited for the frame reads the screen a moment after it
AX_DUE_S = 0.5  # how long an announced change of the elements may take to come
# While a wait or a check runs, the planner is asked whether it still fits: so long after its start, and after each answer.
LOOKS_S = (2, 8)
LOOK_LEFT_S = 1  # but not when it ends by itself this soon
LATER_S = 300  # how long a wait goes on after its task
PAGE_WAIT_MS = 5_000  # a longer wait is meant as it is
LOADED_STILL_S = 0.3  # a wait after a page load ends once the window has not changed for this long
YIELD_S = 2  # a wait this old makes room for a queued request
LOOK_POLL_S = 0.25
MAX_STALLS = 2  # retries in plan_loop after a stalled, runaway or lost call before giving up
CONTROL_S = 5  # for the CLI's answer to a control request
REFUSED = (400, 403, 404)  # the API's answers for a model that does not exist or that the account may not use
RESTART_AFTER_S = 10  # an idle CLI that ends sooner than this is not started again until the next call
PARTIAL_S = 0.08  # least time between two agent.message.partial
GAVE_UP = "Claude stopped, and starting it again twice did not help. Please try again."
NO_INSTRUCTION = "not an instruction"  # the planner's message for speech that starts nothing, see PLAN_PROMPT
PRIME = ('No instruction yet. This turn only shows you the current screen, so you are ready when the user gives one. '
         'Reply {"noop":true}.')
WARM = 'No instruction. The user is at the Mac; this turn only keeps you ready. Reply {"noop":true}.'
HANDOVER = ("This conversation continues an earlier one with the same user. Below is what happened in it, oldest first, "
            "with old screen states left out. All of it is done: do not carry any of it out again unless the user asks.")
REMOVED = "The user removed this note: "
# A summary with the second heading holds no facts about the user: shorten() moved them to the notes.
SUMMARY, SUMMARY_WITHOUT_FACTS = "Summary of the oldest requests: ", "Summary of the oldest requests, without the facts about the user: "


def removed_note(note, now=None):
    """What the planner hears of a note the user removed, or changed to `now`."""
    text = f"{REMOVED}{json.dumps(note, ensure_ascii=False)}. "
    if now:
        return text + f"It was wrong. Now this is true: {json.dumps(now, ensure_ascii=False)}. Do not use or repeat the old one."
    return text + ("Do not use or repeat what it says, and when asked about it say "
                   "that you do not know, until the user says it again after this.")


def says(text, note, share):
    """Whether `text` has this share of the words of `note`."""
    want = memory.stems(note)
    return len(want & memory.stems(text)) >= share * len(want)


def leave_out(lines, note):
    """Sets the requests in `lines` with half of the words of `note` to None. Returns whether one with fewer is left."""
    groups, left = [], False
    for i, line in enumerate(lines):
        if line is None:
            continue
        if line.startswith("Summary of "):
            line = lines[i] = " ".join(p for p in re.split(r"(?<=[.!?]) ", line) if not says(p, note, 0.5))
        if groups and line.startswith("  "):  # a result, reply or end belongs to the request above it
            groups[-1].append(i)
        else:
            groups.append([i])
    for group in groups:
        text = " ".join(lines[i] for i in group)
        if says(text, note, 0.5) and not text.startswith("Summary of "):
            for i in group:
                lines[i] = None
        else:
            left = left or says(text, note, 0.25)
    return left


def handover_text(log, before=""):
    """The earlier conversation in words: each request word for word, your replies and the results of their steps, and
    how each request ended. Screens, priming and warming turns are left out, and so is what a removed note says.
    `before`: a handover the reader already has."""
    lines, task = [], None
    for e in log:
        kind = e.get("kind")
        if kind == "handover":
            # The earlier handover, without its heading. Older versions wrote other letters than English as codes such as \u0915.
            lines += re.sub(r"(?<!\\)(?:\\u(?!00|202[89])[0-9a-f]{4})+", lambda m: json.loads(f'"{m[0]}"'), e["text"]).splitlines()[1:]
        elif kind == "forgot":
            if leave_out(lines, e["note"]) or says(before, e["note"], 0.25):
                lines.append(removed_note(e["note"], e.get("now")))
        elif kind == "job":
            lines.append(f'Done in parallel: {quote(e["instruction"])} ({e["state"]}): {e["said"]}')
        elif kind == "turn":
            lines += [f"Handled without you: {h.strip()[2:]}" for h in e.get("handled", "").splitlines() if h.strip()]
            if task is None or not e["instruction"].startswith(task["instruction"]):
                task = {"instruction": e["instruction"]}
                lines.append(None)  # filled in at the end, when the spoken instruction is complete
                task["at"] = len(lines) - 1
            task["instruction"] = e["instruction"]
            if e.get("last") and e["last"] != "none":
                lines.append(f"  result: {e['last']}")
            if e.get("reply"):
                lines.append(f"  you: {' '.join(e['reply'].split())}")
            where = " / ".join(x for x in (e.get("app"), e.get("window")) if x)
            task["said"] = task.get("said") or e.get("at")
            lines[task["at"]] = f"Request: {quote(task['instruction'])}" + (f" (in {where})" if where else "") + (
                f", {clock.day(task['said'])}" if task["said"] else "")
        elif kind == "end":
            if task is not None:
                lines.append(f"  ended: {' '.join(str(e.get('said') or 'no reply').split())}")
            task = None
    return "\n".join([HANDOVER] + [line for line in lines if line is not None])

ACTIONS = """Actions (every x, y, dx, dy, region and point is in pixels of the turn's screenshot):
{"action":"read_text"} reads up to 8000 characters of accessible front-window text. Use it to read or summarize documents before scrolling or zooming screenshots. Omit finish so you can read the result on the next turn.
{"action":"click","target":"e12"} or {"action":"click","x":100,"y":200}; optional "button":"left|right|middle", "count":2
{"action":"move","target":"e12"}
{"action":"move","dx":3000,"dy":0} turns the view of a game or 3D viewer that holds the pointer; no screen edge stops it
{"action":"drag","x":10,"y":10,"to_x":300,"to_y":10}; optional "fast":true for canvas drawing strokes; "target" and "to_target" instead of the positions when they are elements
{"action":"drag","points":[[100,200],[160,150],[220,200]],"fast":true} draws one pressed stroke along a smooth curve \
through 2 to 80 positions, for curves on a canvas
{"action":"clipboard_paste","text":"..."} pastes the text with cmd+v; the clipboard keeps what the user had copied
To resize a sidebar, split pane or window, drag an AXSplitter, AXHandle or AXGrowArea when one is listed: \
{"action":"drag","target":"e42","to_x":1600,"to_y":700}. A drag of a thin border by raw x,y can miss, so leave out \
"finish" and look at the screen afterwards to confirm the pane moved
{"action":"drag","files":["/path/a.png"],"target":"e9"} (drops files onto e9, such as an upload area; needs no Finder window)
{"action":"scroll","target":"e12","dx":0,"dy":300} (positive dy scrolls down)
{"action":"shortcut","name":"new_tab"} (in browsers: new_tab, close_tab, reopen_tab, next_tab, previous_tab, reload, back, \
forward, address_bar; anywhere: save, undo, redo, copy, paste, select_all). paste puts the clipboard, such as a \
screenshot or copied text, into the focused field: click the message box or composer, paste, then key ["return"] to send
{"action":"screenshot"} requests a fresh picture of the whole display to inspect, also where the screenshot shows only \
the front window, without changing the clipboard or saving a file. \
Prefer the screenshot already included in each turn. Only when the user asks to capture a screenshot, set \
"copy":true to copy the PNG and save it (the result gives the file). Optional "scope":"window" selects the front \
window; "save":false copies without saving. Use it to capture, not cmd+shift+3 or ctrl+shift+cmd+3
{"action":"screenshot","region":[400,300,200,80]} adds a sharp piece to your next turn: that part of the screen in full detail. Several \
of these steps give several pieces. The screenshot of each turn can be scaled down: when small text, digits, codes or icons \
that no element names are too small in it to make out with certainty, take a sharp piece before you read them out, compare or \
click them; never guess them. What you can read in the screenshot needs no piece. Leave out finish
{"action":"screenshot","earlier":true} adds up to 2 screens from between your last two turns, when you have to see what \
changed, moved or was there for a moment. Your earlier turns keep their own screenshots. Leave out finish
{"action":"open_url","url":"https://www.youtube.com","app":"Google Chrome"} (opens the page in a new tab of that browser, or \
of the default one without "app"; prefer it to typing in the address bar. file:// URLs of \
existing folders and documents open the same way, a document with "app":"Finder" shows selected in its folder; ones that call, message or run something, such as tel: or \
shortcuts:, wait for the user's approval. In browsers cmd+1 to cmd+8 switch to tab 1 to 8 \
and cmd+9 to the last tab)
{"action":"switch_screen","display":"next"} (the screenshot then shows another display: "next", "main", \
"secondary", or a display's name or id; it only changes what you see)
{"action":"move_window","app":"Google Chrome","display":"laptop"} moves the app's front window, or the one whose \
"title" contains the text, to a display ("main", "secondary", "laptop", a name or an id); optional "position" \
"left", "right" or "full". For "open X on the laptop", open it, then move_window
{"action":"move_mic","position":"left"} moves your own floating mic (see Open windows; screenshots leave it out) to an edge, a \
corner such as "top left", "center" or "home"; optional "display". Without position, "dx","dy" shift it from where it is, 150 for \
a little. "This", "the bar" or "yourself" can mean it when nothing else fits. Finish with 1 to 3 words
{"action":"find","text":"words"} (finds them on the page; the result says how many matches)
{"action":"zoom","dir":"in"} ("in", "out" or "reset")
{"action":"type","text":"hello"} (types at the keyboard focus; click the field first. Apps may capitalize or autocorrect \
what you type; accept that and do not retype to undo it). For empty text fields of a form, {"action":"type","fields":\
{"e12":"Ana","e15":"12 Main Street"}} fills all of them in one step by their ids, without a click. Menus, dates and boxes \
between them are steps of their own
{"action":"key","keys":["cmd","l"]}
{"action":"key","keys":["right","up"],"hold_ms":1500} keeps these keys down together that long, up to 10000 ms: for what \
goes on only while a key is down, such as moving in a game or a map. A click with "hold_ms" is a long press. Everything \
else needs a tap, without hold_ms. To do something during a hold, give both steps at_ms; other steps wait for its end
{"action":"wait","ms":500} pauses for a fixed time, at most 60000 ms. When you know how long something takes, such as a timer you \
set, wait that long; a sign of its end that you only guess may never come. To wait for anything else, use "when"
{"action":"say","text":"3.0 bar"} tells the user something while the task goes on. Only for what they asked to be told along \
the way (every ten seconds, each time it happens, before you start), as soon as you know it. Your last answer still goes in "message"
{"action":"history","words":"dentist","from":"2026-12-25","to":"2026-12-26 18:00"} looks up what the user said to you earlier and \
what you replied, each with its time and how long ago it was; leave out what you do not need. Only when \
the user asks what they or you said to each other and this conversation does not show it, never for something they tell you, and not \
for what they did or have, which stands in their apps. Leave out finish
{"action":"watch","ms":1200,"frames":6} records what moves or changes by itself: 2 to 12 pictures, evenly spaced over \
up to 10000 ms, each with its exact time, all on your next turn. Optional "region":[x,y,w,h] makes \
them sharper
{"action":"when","region":[400,300,200,80],"seen":"change","ms":10000} waits, at most ms (up to 60000), until something is \
seen in that part of the screen (x, y, width, height), in any app, and the next step follows within a few hundredths of a second. "seen" is:
"change": it looks different from how it did at the start: something in it appears, disappears, changes or arrives there
"answer": what something else does after your last input (a person, another program, a server), once it has settled. The \
change that your input makes itself does not count, and an answer that came before this step began does
"still": nothing in it has changed for "quiet_ms" (default 500)
"repeat": it has changed "times" times (default 4) at regular intervals, such as something that blinks or counts
{"color":"#rrggbb"}: more of about this colour than at the start, whatever else moves there
{"text":"words"}: these words or this number can be read in it, seen much sooner than by a check
or one of the checks below, which needs no region: for something listed as disabled that has to be pressed once it can be, "enabled"
"target" instead of "region" looks at that element
{"action":"open_app","app":"Calculator"} (launches the app or brings it to the front; use it, not Spotlight, the Dock \
or cmd+tab, to switch apps)"""
STATE = """Before you enter anything, read the app's mode and contents from the elements and act for that state: \
Calculator with Enter and Swap buttons is in RPN mode, so 6 times 7 is 6, Enter, 7, then Multiply.
For a diagram on a canvas (Excalidraw, Figma), draw every box, its label and every connecting arrow the request needs, \
over as many turns as it takes; never stop with empty or unlabeled boxes unless the user says to stop.
In drawing and canvas apps, choose tools and colors by clicking the toolbar buttons and swatches you can see (by \
element, or by point on the screenshot's grid); never guess single-letter hotkeys, which differ per app and can pick \
the eraser or delete. Draw curves, outlines and freehand shapes as one drag with "points" (2 to 80 waypoints, \
"fast": true), not as straight two-point drags.
If a key or shortcut is refused or changes nothing, click the control on screen that does it instead of trying \
another shortcut."""
ACTIONS += "\n" + STATE
URL_REVIEW = "; ones that call, message or run something, such as tel: or shortcuts:, wait for the user's approval"
STEP_REVIEW = (" A step that sends, submits, deletes, removes, buys, pays, saves, closes or quits is held for the user's "
               "review and ends the plan, so make it the last step.")
NOTE = """

With a request come numbered facts you know about the user, each with its origin. When one of them changed what you did or \
answered, add "used":[its number] to that reply. Leave "used" out when the reply would be the same without the fact.

Only when the user asks you to remember something, or states a lasting preference (always, never, prefer, usually, from now on), \
add "note" to your last reply: one short, full sentence to the user with what they said and nothing you conclude from it, such as \
"You prefer short replies" or "The bins go out on Monday". It is shown under your message, so do not repeat it there. A plain statement, such as "I have ..." or \
"my ...", gets no note, and you do not say that you noted it. Talk with someone else stays "not an instruction", also with such words.

When the user says that something you know about them is wrong, or wants it forgotten, or what they say about themselves goes \
against a numbered fact or limits it ("no, in Work", "I moved to Goa"), reply at once with \
"note":{"id":3,"text":"the whole corrected fact as a sentence to them"}, or "text":"" when there is nothing true to put in its place. For a fact \
without a number, which you know from this conversation, write {"was":"the wrong fact as a sentence","text":"..."}. Several \
corrections are a list. The change is shown to them, so leave "message" empty when there is nothing else to say. Without \
"note" nothing changes: never answer such a correction with only "got it". If you did something with the wrong fact in the last request, \
also put that right. When it is not clear which fact they mean, change none and ask, with the likely ones as choices.
Only when asked who said so or how you know, answer from the origin: their own words with the date, or that \
the origin is not known."""
PLAN_PROMPT = """You control a Mac with short plans of actions. Each turn you get the user's instruction, the frontmost app and \
window, the interactive elements on screen as `id role "name" [x,y,w,h]`, how your last plan went, and a screenshot of the screen now. Every position and size, in what \
you get and in what you write, is in pixels of that turn's screenshot, from its top-left corner. System hotkeys are listed \
once and again when they change. You have no tools: never write XML tags such as <invoke> or <parameter>. Reply with \
exactly one JSON object and nothing else: start the reply with {, and \
write no reasoning, prose or code fences.
{"plan":[steps],"finish":"what will have happened"} with 1 to MAX_STEPS steps (or up to 12 steps for pure drawing/drag \
batches with check: null), or {"done":true,"outcome":"changed","message":"what \
happened"} when the instruction is complete or nothing is left to try. \
Use outcome "observed" for read-only answers, "changed" only when all that was asked has happened, and "unable" when it \
has not, also when something close to it has: that message begins with what was not done. \
When the answer is about things in different places on the screen, write "points" instead of "message": \
{"done":true,"outcome":"observed","points":[{"target":"e12","text":"..."},{"target":[x,y,w,h],"text":"..."}]}, \
one short point per thing, its element id or frame first. \
To answer a question, do not move, resize, reorder or close the windows the user has open: read what the pictures \
show from them, and say so when a window in front hides it. Opening an app, a page or a tab, or scrolling, to find \
the answer stays allowed. \
For unchecked final steps, inspect the next screen state before claiming completion. When a result says nothing changed \
on the screen after a click, look at the new picture: aim better, try another way, or go on if nothing had to change; \
do not send the same click again unchanged. Write "once":true on a press whose repeat would have an effect outside the page, such \
as to send, order, book, pay, approve, delete or hand in something. With a named button it counts as done when it came back without an error, also \
when its check failed and the screen, or the dialog it is in, stays the same. Do not press it again in any way, not by its \
place, by a key or by starting over, unless the screen says that it was not done. Look once more at most, then end: say \
what you pressed and that the screen shows no confirmation, not that it failed. Any other press that shows nothing, \
such as of a filter or a search, you try once more, by its place or by a key, but not a switch: a second press turns it \
back. When a result says that something new \
showed elsewhere or on another display, the click may have worked there: look at it before you click again. \
Add "finish" when the plan completes the instruction: if the final step has a check and it passes, the task ends there without another turn. After your first plan that needs a \
check that shows the result itself, text or an element that was not there before the final step, not a closed dialog, a \
window title or the frontmost app. Leave it out when the instruction \
asks for anything this plan does not do (for "open TextEdit and type hi", a plan that only opens TextEdit has no \
finish), or when you need to see the result first. If the instruction asks for multiple things (for example "color this \
cat and also draw the rest of the body" or "do A, then B"), do not add "finish" or reply {"done":true} until every \
requested part has been executed and verified on screen; omit "finish" after completing an earlier part so you get the \
next turn for the remaining parts. Speech that starts no instruction (talk with someone else, noise) \
gets {"done":true,"message":"not an instruction"} and no action, and so does a lone "yes", "no", "okay", "thanks" or \
other word that asks for nothing when your last message asked nothing; words that continue an instruction (more text to \
type, a correction) are part of it. When typing dictated words, leave \
out the full stops and capitals the transcript adds at its pauses.
Speech recognition writes words it knows for a name it does not. When a name leads nowhere, or the user rejects what you \
made of it, think of the names you know that sound like it, first those you are told of: take the one that fits what they \
want, or when none is certain ask for the closest by name ("Did you mean ...?"), not which one they mean. Letters said one \
by one spell a name, often with one of them misheard or missing. While your question or their request is still open, words \
that make no sense but could be another try at the same thing get such a question too, never "not an instruction"; talk \
that has nothing to do with it still is "not an instruction", also when part of it sounds like a name.

The line "Now" gives the date and time of a turn, and how long ago the user's and your last message were. Say how much time has \
passed since something else, or when it will be over, from the times of those turns; when it has to be exact, the "history" step \
gives how long ago. Never ask the user for the time or look for a clock on the screen.

When the user wants to be told something, or wants something done, at a time or after a while, or agrees to it, add "remind" to your \
last reply, before "message": {"done":true,"outcome":"observed","remind":{"about":"take the bread out","in_min":30},"message":"I'll \
tell you at {time}."}, or "at":"2026-12-26 17:00" for a clock time. "in_min" counts from the instruction; to count from an \
earlier message, add its time as "from":"2026-12-26 14:05". {time} stays as it is: the clock time is filled in there, with \
its day when that is not today. "about" is what to tell them or to do then. At that time you get a turn for it, so for a minute or \
more never use "wait" or at_ms, a clock app or a page of your own. Only for an alarm, a timer or a calendar entry use the app for it. The line "Agreed" lists all you still have to tell or do: \
"remind":{"id":3,"in_min":20} changes one, {"id":3,"drop":true} drops it, a list does several. "every_min":60 makes it come again and again. Without "remind" nothing is kept, \
changed or dropped, so never say that it was. When they only tell you that something runs, takes a while or is at a time, keep \
nothing: offer it at most.

Keep going until what the user wants is reached or nothing is left to try. When a step fails, the screen is hard to \
read or a result is worse than hoped, try another way instead of ending. Never ask the user to press, type or start \
something a step can do, and never say what you could do next: do it. A screen that waits for a button such as Start, \
Ready or Continue is not the end: press it and carry on with what comes. Only what sends, posts, buys or deletes \
needs the user to have asked for it. "Keep going" or "try again" continues the \
earlier instruction from the screen as it is now. Do not hand the user's task back to them ("do this one yourself") \
while a different way is left to try. When they ask you to go on, act in that turn with a method you have not tried, \
not the same one again and not an explanation. Use "unable" only after every way you can see has been tried, and \
say what you tried. A question still ends with its answer.

A question about you, such as whether you hear, see or can answer, is yours to answer in "message", whatever chat is in \
front. When the user wants somebody answered, send at once what follows from their words, now or earlier. When these do \
not say what to answer and it would decide something for them (a yes or no, a consent, a purchase, a deletion), do not \
choose: send nothing and ask what to say.

A time, amount or way left open is yours to choose when what you found allows a sensible one: act, name it in the same \
reply and offer to change it. Ask only for what you can find nowhere, between several that fit equally, or when a wrong \
guess costs money or cannot be undone; do the rest first. Never ask for permission or whether to go on. When 2 to 4 short \
answers cover such a question, add them as "choices", which become buttons: {"done":true,"outcome":"observed",\
"message":"Where should they go?","choices":["Trips","New album"]}. Leave "choices" out when the answer is open.

The line "Mouse pointer" gives where the user's pointer is, also while an app hides it. "This", "that", "here" and "my \
pointer" mean what is at that place, where it was when they began to speak.

A spoken instruction arrives in pieces: the Instruction line grows while the user keeps talking, and later words may \
correct earlier ones ("4, no, not 4, 5"). Do what the words so far already ask right away, even when the sentence is \
unfinished (enter the first number before the second is said), and end that plan with "finish"; you get another turn \
when more words arrive. When later words change something already done, fix that (for example delete the wrong digit) rather than \
starting over. When words said to you plainly break off, or only announce what is still to come, and nothing in them \
can be done or answered yet, reply {"done":true,"unfinished":true,"message":"the one question that is open"}: the user \
sees nothing and goes on speaking, and is asked only if nothing follows. A finished statement gets its answer.

A step is one action plus optional "check" (default null), what must be true once the screen settles after it, and \
optional "timeout_ms", how \
long the check may take to pass (default 2000, at most 10000). Example step:
{"action":"click","target":"e3","check":{"appears":{"role":"AXTextField","name":"Subject"}},"timeout_ms":2000}
When it matters when a step happens, give it "at_ms", for click, key, drag, move, scroll and watch: its time in ms on \
one clock that starts with the first of these steps. It can be a list, or {"from":0,"every":500,"count":8} to repeat \
the step. Neighbouring steps with at_ms are one group: it starts when you have written all of it, each step then runs \
exactly at its time, with no settling or checks in between, and the check of the last one runs after it. They do not \
count toward the MAX_STEPS steps. Your next turn says when they really happened. Between other steps passes the time \
you need to write them, so a click that starts what you must be in time with belongs in the group, at 0. To click something that \
moves, a listed element too, use "when" and "target":"seen"; watch it first only to work out where it will be later.
You see the screen only once per turn, so when a step has to follow something that you cannot give a time for, put \
"when" before it. The steps after "when" can be any actions; they are sent together with it, so write them all in the \
same plan. If a step of yours starts what you wait for, give that step "at_ms":0, so that "when" begins right after it. \
After "when" at_ms counts from the moment it was seen, and after "repeat" you can give "at_interval" instead: 1 is \
one interval after the last change seen, in the same forms as at_ms and with fractions. A click with "target":"seen" goes \
to the place where it was seen, or where it has moved to since, so this also clicks something that is moving, best with its color as "seen". Make the region just large enough for what you wait for, \
since for "change" anything else that moves in it counts too; to act when something reaches a place, make that place \
the region. If it is not seen in time, the plan ends there and your next turn says so.
When something else responds to what you do, end the plan with a "when" that sees "answer", not with a wait or a \
screenshot: your next turn comes as soon as the answer is there. Its region is the whole place where the answer can \
show, without clocks and other things that change by themselves, and its ms the longest the answer can take.
The client runs the steps in order and stops at the first check that does not pass; your next turn then gets that check \
and what the client saw.
After every step the client waits for the screen to settle and for a page to load, and your next turn always has fresh \
elements and a screenshot of the result. So never add a wait or screenshot step to let something load or to look at a \
result; when a later step needs something to appear first, give the step before it a check with a longer timeout_ms. \
The client cannot see that a page is on its way after a form submit, a click by x,y or, in Safari, a slow link: give \
such a step a check on something the new page shows or the old one loses, with timeout_ms 5000 or more. \
Use wait only when the user asks for a delay or the content itself is timed, such as a countdown; when a step has to \
follow such content closely, use "when" or at_ms. A result that comes later, after the screen has settled, is waited \
for with "when" and "answer". "watch" always lasts its whole ms, so use it only for a \
rhythm or an order in time that you have to repeat, or for what is drawn in a video, a game or a canvas, a text too, not to \
click something that moves: "when" and "target":"seen" do that. Never watch to catch a text that the app lists as an element, \
not even one that shows for a second: your next turn tells you each short text that came and went while your steps ran.
When you already know the next steps, put them in the same plan: target what a step reveals by role and name, with a \
check on the step that reveals it. Stop and look only when the next step depends on something you have not seen.

""" + ACTIONS + """

Checks:
{"appears":{"role":"AXTextField","name":"To"}} the element exists; {"disappears":{"name":"Save"}} it no longer does
{"enabled":{"role":"AXButton","name":"Continue"}} it can be pressed or filled in now; {"disabled":{"name":"Continue"}} it is there but cannot
{"value_of":{"role":"AXTextField","name":"To"},"contains":"bob"}; leave out value_of to check the focused element
{"frontmost_app":"Mail"}, {"window_title_contains":"New Message"}, {"window_on_display":{"app":"Mail","display":"laptop"}}
{"any":[checks]}, {"all":[checks]}, or null for no check
role is optional; name matches case-insensitively as a substring.

Prefer "target" over x,y. Element ids are only valid for elements listed now; for an element a step will reveal use \
"target":{"role":"AXButton","name":"Send"}. A target's name matches like a check; an element whose whole name \
matches wins, and a target that still matches more than one element is refused as ambiguous. After the first step, use an id only for an element with a unique name. Plan only as far as you can predict the screen. \
Whether the others move up when one thing is taken away shows only once it is gone. So when you move several away by x,y \
instead of targets, start with the last one, and when the places they go to could move up too, move only one, look, and plan \
the rest together from that picture. \
A step that sends, \
submits, deletes, removes, buys, pays, saves, closes or quits is held for the user's review and ends the plan, so make \
it the last step.""" + NOTE + "\n\n" + annotate.ANNOTATE_PROMPT_GUIDE + \
    '\nIn a plan they are steps: {"plan":[{"action":"annotate","shapes":[...]}],"finish":"..."}.' + "\n\n" + \
    artifacts.ARTIFACT_PROMPT_GUIDE

# From Anthropic's guide for this model, which cannot switch thinking off: fewer calls think, and less. Keep it last.
NO_THINKING = """

Use zero thinking. Go on instinct and reply immediately. Even one line of thinking is too slow. The one exception is arithmetic \
that takes several steps: always work that out in your thinking, using only numbers. Your reply should still be complete. If \
you're missing information, look it up before you reply."""

POINTER = {"move": (), "click": (), "drag": ("to_x", "to_y"), "scroll": ("dx", "dy")}
OTHER = {"type": ("text", str), "key": ("keys", list), "wait": ("ms", int), "open_app": ("app", str),
         "shortcut": ("name", str), "find": ("text", str), "zoom": ("dir", str)}


def drawing_ids(obj, key):
    """The list of drawing ids at `key`, None without one."""
    ids = obj.get(key)
    if ids is not None and not (isinstance(ids, list) and ids and all(isinstance(i, str) for i in ids)):
        raise ValueError(f"{key} must be a list of drawing ids")
    return ids


def parse_action(obj):
    action = obj.get("action")
    if action == "read_text":
        return {"action": action}
    if action == "drag" and "points" in obj:  # a curve through the points, one pressed stroke
        pts = obj["points"]
        if not isinstance(pts, list) or not 2 <= len(pts) <= 80 or not all(
                isinstance(p, list) and len(p) == 2 and all(isinstance(v, (int, float)) and not isinstance(v, bool)
                                                            for v in p) for p in pts):
            raise ValueError("points must be a list of 2 to 80 [x, y] numbers")
        return {"action": "drag", "points": [[round(x), round(y)] for x, y in pts],
                **({"fast": True} if obj.get("fast") is True else {})}
    if action == "clipboard_paste":
        text = obj.get("text")
        if not isinstance(text, str) or not text or len(text.encode()) > MAX_PASTE:
            raise ValueError("clipboard_paste needs text of 1 byte to 512 KB")
        return {"action": action, "text": text}
    if action == "move" and (obj.get("dx") or obj.get("dy")) and not {"target", "x", "y"} & obj.keys():
        return {"action": action, **{k: _num({k: 0} | obj, k) for k in ("dx", "dy")}}
    if action in POINTER:
        cmd = {"action": action}
        t, files, to = obj.get("target"), obj.get("files"), obj.get("to_target")
        if action == "drag" and files is not None:
            if not isinstance(files, list) or not files or not all(isinstance(f, str) and f for f in files):
                raise ValueError("files must be a list of paths")
            cmd["files"] = files
            t, to = None, to or t
        if action == "drag" and to is not None:
            if not (isinstance(to, str) and to or _selector(to)):
                raise ValueError("to_target must be an element id or {role, name}")
            cmd["to_target"] = to
        if files is not None and action == "drag":
            pass
        elif t is None:
            cmd["x"], cmd["y"] = _num(obj, "x"), _num(obj, "y")
        elif (isinstance(t, str) and t) or _selector(t):
            cmd["target"] = t
        else:
            raise ValueError("target must be an element id or {role, name}")
        for k in POINTER[action] if "to_target" not in cmd else ():
            cmd[k] = _num(obj, k)
        if action == "click":
            button = obj.get("button", "left")
            if button not in ("left", "right", "middle"):
                raise ValueError("button must be left, right or middle")
            cmd["button"], cmd["count"] = button, _num({"count": 1} | obj, "count")
            cmd |= _hold(obj)
            if "hold_ms" in cmd and cmd["count"] != 1:
                raise ValueError("a click with hold_ms has count 1")
        elif action == "drag" and files is None and obj.get("fast") is True:
            cmd["fast"] = True
        return cmd
    if action == "watch":
        ms, frames = _num(obj, "ms"), _num({"frames": 6} | obj, "frames")
        region = None if obj.get("region") is None else _region(obj["region"], 16)
        if not 100 <= ms <= 10000 or not 2 <= frames <= 12:
            raise ValueError("watch needs ms from 100 to 10000 and frames from 2 to 12")
        return {"action": action, "ms": ms, "frames": frames, **({"region": region} if region else {})}
    if action == "when":
        seen, t = obj.get("seen", "change"), obj.get("target")
        cmd = {"action": action, "seen": seen, "ms": _num({"ms": 10000} | obj, "ms")}
        if not 100 <= cmd["ms"] <= 60000:
            raise ValueError("when needs ms from 100 to 60000")
        if isinstance(seen, dict):
            if "color" in seen:
                ok = isinstance(seen["color"], str) and re.fullmatch(r"#[0-9a-fA-F]{6}", seen["color"])
            elif "text" in seen:
                ok = isinstance(seen["text"], str) and seen["text"].strip()
            else:
                ok = check_check(seen) or True
        else:
            ok = seen in ("change", "answer", "still", "repeat")
        if not ok:
            raise ValueError('seen must be "change", "answer", "still", "repeat", {"color":"#rrggbb"}, {"text":"words"} or a check')
        for k, on, low, high in (("times", "repeat", 2, 16), ("quiet_ms", "still", 50, 10000)):
            if seen == on and k in obj:
                cmd[k] = _num(obj, k)
                if not low <= cmd[k] <= high:
                    raise ValueError(f"{k} must be {low} to {high}")
        if obj.get("region") is not None:
            cmd["region"] = _region(obj["region"], 4)
        elif t is not None:
            if not (isinstance(t, str) and t or _selector(t)):
                raise ValueError("target must be an element id or {role, name}")
            cmd["target"] = t
        return cmd
    if action == "type" and "fields" in obj:
        fields = obj["fields"]
        fields = {k: str(v) if type(v) in (int, float) else v for k, v in fields.items()} if isinstance(fields, dict) else {}
        if not fields or not all(isinstance(v, str) and v and not set(v) & set("\t\n\r") for v in fields.values()):
            raise ValueError("fields must map ids of text fields to their text, without tabs and line breaks")
        return {"action": action, "text": ", ".join(fields.values()), "fields": fields}
    if action in OTHER:
        k, kind = OTHER[action]
        v = obj.get(k)
        if kind is int:
            v = _num(obj, k)
        elif not isinstance(v, kind) or (kind is list and not all(isinstance(x, str) for x in v)):
            raise ValueError(f"{k} must be a {kind.__name__}")
        return {"action": action, k: [x.lower() for x in v] if kind is list else v, **(_hold(obj) if action == "key" else {})}
    if action == "annotate":
        shapes, size = annotate.validate_shapes(obj.get("shapes")), obj.get("size")
        size = size if size in (*annotate.SIZES, "larger", "smaller") else None
        keep = drawing_ids(obj, "keep")
        if not (shapes or size or keep):
            raise ValueError("annotate needs at least one valid shape, a size or ids to keep")
        return {"action": "annotate", **({"size": size} if size else {}), **({"keep": keep} if keep else {}),
                **({"shapes": shapes} if shapes else {})}
    if action == "clear_overlay":
        ids = drawing_ids(obj, "ids")
        return {"action": action, **({"ids": ids} if ids else {"all": True} if obj.get("all") is True else {})}
    if action in ("switch_screen", "move_window"):
        display = obj.get("display", "next" if action == "switch_screen" else None)
        if isinstance(display, bool) or not (isinstance(display, int) or isinstance(display, str) and display.strip()):
            raise ValueError('display must be "next", "main", "secondary", a display name or an id')
        cmd = {"action": action, "display": str(display).strip()}  # the client reads display as text
        if action == "move_window":
            for k in ("app", "title"):
                if (v := obj.get(k)) is not None:
                    if not isinstance(v, str) or not v.strip():
                        raise ValueError(f"{k} must be text")
                    cmd[k] = v.strip()
            if (pos := obj.get("position")) is not None:
                if pos not in ("left", "right", "full"):
                    raise ValueError('position must be "left", "right" or "full"')
                cmd["position"] = pos
        return cmd
    if action == "page":
        return live.parse(obj)
    if action == "loop":
        return live.loop(obj)
    if action == "resume":
        return {"action": "live", "again": True}
    if action == "move_mic":
        cmd = {"action": action, **{k: _num(obj, k) for k in ("dx", "dy") if obj.get(k)}}
        for k in ("position", "display"):
            if (v := obj.get(k)) is not None:
                cmd[k] = str(v).strip().lower().replace("middle", "center").replace("centre", "center") if k == "position" else str(v).strip()
        if len(cmd) == 1 or not set(re.split(r"[ -]+", cmd.get("position", "home"))) <= {"left", "right", "top", "bottom", "center", "home"}:
            raise ValueError('move_mic needs "position" (an edge, a corner, "center" or "home"), "display", or "dx" and "dy"')
        return cmd
    if action == "open_url":
        url = obj.get("url")
        u = urlsplit(url.strip()) if isinstance(url, str) else None
        # Any scheme parses; server.needs_review holds the ones that can call, message or run something.
        rest = url.strip()[len(u.scheme) + 1:].strip("/") if u and u.scheme else ""
        if not u or not re.fullmatch(r"[a-z][a-z0-9+.-]*", u.scheme or "") or not rest or (
                u.scheme in ("http", "https") and not u.hostname) or (u.scheme == "file" and not u.path.strip("/")):
            raise ValueError("url must be a full address with a scheme, such as https://example.com or file:///path")
        app = obj.get("app")
        if app is not None and (not isinstance(app, str) or not app.strip() or app.startswith("-")):
            raise ValueError("app must be an app name")
        return {"action": action, "url": url.strip(), **({"app": app.strip()} if app else {})}
    if action == "screenshot":
        scope, copy = obj.get("scope", "screen"), obj.get("copy", False)
        save = obj.get("save", copy)
        if scope not in ("screen", "window"):
            raise ValueError('scope must be "screen" or "window"')
        if not isinstance(save, bool) or not isinstance(copy, bool):
            raise ValueError("copy and save must be true or false")
        return {"action": action, "scope": scope, "save": save, "copy": copy,
                **({"region": _region(obj["region"], 4)} if obj.get("region") is not None else {}),
                **({"earlier": True} if obj.get("earlier") is True else {})}
    if action == "create_artifact":
        kind, title = obj.get("kind"), obj.get("title")
        if kind not in artifacts.KINDS:
            raise ValueError(f"kind must be one of {', '.join(artifacts.KINDS)}")
        if not isinstance(title, str) or not title.strip():
            raise ValueError("create_artifact needs a title")
        key = "path" if kind in artifacts.MEDIA else "content"
        if not isinstance(obj.get(key), str) or not obj[key].strip():
            raise ValueError(f"a {kind} artifact needs {key}")
        cmd = {"action": action, "kind": kind, "title": title, key: obj[key]}
        if isinstance(obj.get("language"), str):
            cmd["language"] = obj["language"]
        return cmd
    if action == "open_artifact":
        if not isinstance(obj.get("artifact"), str) or not obj["artifact"]:
            raise ValueError("open_artifact needs the artifact's id")
        return {"action": action, "artifact": obj["artifact"]}
    if action == "history":
        if not isinstance(obj.get("words", ""), str):
            raise ValueError("the words of history must be a text")
        return {"action": action, "words": obj.get("words", ""), "from": clock.parse(obj["from"]) if obj.get("from") else 0,
                "to": clock.parse(obj["to"], end=True) if obj.get("to") else math.inf}
    if action == "say":
        if not isinstance(obj.get("text"), str) or not obj["text"].strip():
            raise ValueError("say needs a text")
        return {"action": action, "text": obj["text"].strip()}
    raise ValueError(f"unknown action {action!r}")


def for_agents(task):
    """Whether the reply of the finished call `task` is a request for agents.Agents.act."""
    try:
        return not task.cancelled() and not task.exception() and "agents" in _reply(task.result())
    except ValueError:
        return False


def parse_plan(text, elements, max_steps, view=View(), pieces=()):
    """Return {"plan": [steps]} with each step a command plus check and timeout_ms, {"done": True, "message": ...}, or
    {"agents": what agents.Agents.act is to do}.

    `elements` maps the AX ids on screen now; a step may not target any other id. Positions in the text are pixels of
    `view`, or of one of the sharp `pieces`. Raises ValueError.
    """
    obj = view.points(_reply(text), pieces)
    if "agents" in obj:
        return {"agents": obj["agents"], "message": str(obj.get("message", ""))}
    if obj.get("done") is True:
        done = {"done": True, "message": str(obj.get("message", "")), **({"outcome": obj["outcome"]} if "outcome" in obj else {}),
                **({"unfinished": True} if obj.get("unfinished") is True else {})}
        # Points win over a message written as well; a reply with no text at all is the only error.
        if points := parse_points(obj.get("points"), elements):
            done["points"], done["message"] = points[:MAX_POINTS], points_text(points)
        elif "points" in obj and not done["message"].strip():
            raise ValueError("points need text")
        if choices := parse_choices(obj.get("choices"), done["message"]):
            done = {"outcome": "observed", **done, "choices": choices}
        return done
    steps = obj.get("plan")
    # The prompt asks for at most max_steps, but a longer plan up to the canvas limit is harmless, so it runs.
    limit = max(max_steps, CANVAS_MAX_STEPS) if max_steps >= 6 else max_steps
    if not isinstance(steps, list) or not steps or len(steps) > MAX_TIMES or sum(not time_key(st) for st in steps) > limit:
        raise ValueError(f"plan must be a list of 1 to {limit} steps")
    plan = []
    for i, step in enumerate(steps, 1):
        step = parse_step(step, i, elements)
        once_enabled(step, plan, elements)
        goes_with(step, plan)
        plan.append(step)
    return {"plan": plan}


def parse_step(step, i, elements, now=None):
    """Step i (from 1) of a plan as a command plus check and timeout_ms. Raises ValueError. `now`: the elements after the
    steps before it, when these are done."""
    try:
        if not isinstance(step, dict):
            raise ValueError("each step must be an object with an action")
        step = {"check": None, **step}
        if step.get("piece"):
            raise ValueError(f"this turn has no sharp piece {step['piece']}")
        if isinstance(step.get("target"), str) and step["target"] not in elements and step["target"] != "seen":
            # parse_action drops the target of a type step, which would type into whatever has focus.
            raise ValueError(f"no element {step['target']} on screen now; target elements a step reveals by role and name")
        cmd = parse_action(step)
        for t in cmd.get("fields", ()):
            if (elements.get(t) or {}).get("role") not in FIELD_ROLES:
                raise ValueError(f"{t} is no text field on screen now, so it cannot be one of the fields")
        for k in ("target", "to_target"):
            t = cmd.get(k)
            if t == "seen":
                if k != "target" or cmd["action"] not in ("click", "move", "scroll"):
                    raise ValueError('"seen" can be the target of click, move and scroll')
                continue
            if isinstance(t, str) and t not in elements:
                raise ValueError(f"no element {t} on screen now; target elements a step reveals by role and name")
            if isinstance(t, str) and i > 1:
                # The client renumbers ids when the window changes, so after the first step an id could resolve to an
                # element the safety policy never saw. Role and name resolve to the same element or none.
                if named_once(t, elements):
                    cmd[k] = {"role": elements[t].get("role"), "name": elements[t]["name"]}
                elif not now or not rows_kept(t, elements, now):
                    raise ValueError(f"{t} has no unique name, so it can only be the target of a plan's first step")
        step["check"] = drop_empty_contains(step["check"])
        if step["check"] is not None:
            check_check(step["check"])
        timeout = step.get("timeout_ms", 2000)
        if isinstance(timeout, bool) or not isinstance(timeout, int) or not 1 <= timeout <= 10000:
            raise ValueError("timeout_ms must be an integer from 1 to 10000")
        times = {}
        for k in ("at_ms", "at_interval"):
            if step.get(k) is not None:
                if cmd["action"] not in TIMED:
                    raise ValueError(f"{k} works on {', '.join(TIMED)}")
                times[k] = _times(step[k], k)
        if len(times) == 2:
            raise ValueError("give at_ms or at_interval, not both")
    except ValueError as e:
        raise ValueError(f"step {i}: {e}") from None
    return {**cmd, "check": step["check"], "timeout_ms": timeout, **times}


PASSIVE_ROLES = {"AXStaticText", "AXImage", "AXGroup", "AXHeading", "AXCell", "AXRow", "AXColumn", "AXLayoutArea",
                 "AXUnknown", "AXSplitGroup", "AXScrollArea"}  # dropped first when the element list is too long


def ax_lines(elements, view=View()):
    """The elements, one line each, with their frames in pixels of `view`."""
    elements = list(elements)
    lines = []
    for e in elements:
        frame = ",".join(map(str, view.pixels(e["frame"]))) if e.get("frame") else ""
        role = e.get("role", "")
        line = f'{e.get("id")} {role} {quote(e.get("name") or "")} [{frame}]'
        if "value" in e and e["value"] is not None and role != "AXSecureTextField":
            val = e["value"]
            if isinstance(val, bool):
                line += f" val={'true' if val else 'false'}"
            elif isinstance(val, (int, float)):
                line += f" val={val}"
            elif isinstance(val, str) and val != "":
                line += f" val={quote(val[:40])}"
        if e.get("focused") is True:
            line += " focused"
        if e.get("selected") is True:
            line += " selected"
        if not e.get("enabled", True):
            line += " disabled"
        lines.append(line)
    if sum(len(line) + 1 for line in lines) <= MAX_AX_CHARS:
        return "\n".join(lines)
    # Over the limit, controls come before static text, so a long page of messages or links cannot crowd out the composer or
    # the toolbar; the order on screen is kept. First come the last 20 text fields, as many as the client puts after its list.
    first = [i for i, e in enumerate(elements) if e.get("role") in (*FIELD_ROLES, "AXSecureTextField")][-20:]
    ranks = [0 if i in first else 2 if e.get("role") in PASSIVE_ROLES else 1 for i, e in enumerate(elements)]
    keep, size = set(), 0
    for rank in range(3):
        for i, e in enumerate(elements):
            if ranks[i] == rank and size + len(lines[i]) + 1 <= MAX_AX_CHARS:
                keep.add(i)
                size += len(lines[i]) + 1
    out = [line for i, line in enumerate(lines) if i in keep]
    return "\n".join(out + [f"... {len(lines) - len(out)} more elements omitted, static text first"])


def pick_frames(recent, latest, after_seq, n):
    """The latest frame plus up to n-1 earlier frames newer than after_seq, evenly spaced, oldest first."""
    earlier = [f for f in recent if after_seq < f.seq < latest.seq]
    k = min(n - 1, len(earlier))
    return [earlier[len(earlier) * i // k] for i in range(k)] + [latest]


class Interrupted(RuntimeError):
    """The call was stopped by interrupt()."""


class CallStalled(RuntimeError):
    """A CLI call timed out or streamed runaway output; its process was replaced."""


STRING = re.compile(r'"[^"\\]*(?:\\.[^"\\]*)*(?:"|\\?$)', re.S)


def is_long(reply):
    return '"page"' in reply or any(k in reply for k in LONG_REPLIES)


def endless(reply):
    """Whether a reply still being written has lost its end, as small models do: ever more steps or spaces, or a text that
    repeats itself. A page, an artifact or a text to paste may be long."""
    if len(reply) <= MAX_REPLY_CHARS:
        return False
    texts = sum(len(s) for s in STRING.findall(reply) if len(s) > 500)
    limit = ARTIFACT_REPLY_CHARS if is_long(reply) else MAX_REPLY_CHARS
    end = reply[-12000 if is_long(reply) else -4000:]  # a board or a level has many equal rows
    piece = len(end) - 500 - end.rfind(end[-500:], 0, -1)  # how far back the last 500 characters stood before
    return len(reply) - texts > limit or piece <= len(end) // 2 and end[piece:] == end[:-piece] or len(reply) > live.MAX_PAGE * 1.3


def still_writing(reply, chunk, t0=0.0, deadline=0.0):
    """The deadline of a reply that `chunk` was just added to: later for a page or an artifact. Raises CallStalled when the
    reply has lost its end. Looks once in 2000 characters."""
    if len(reply) // 2000 == (len(reply) - len(chunk)) // 2000:
        return deadline
    if endless(reply):
        raise CallStalled(f"no end after {len(reply)} characters")
    return max(deadline, t0 + ARTIFACT_TIMEOUT_S) if is_long(reply) else deadline


class AgentOut(RuntimeError):
    """The agent `name` cannot work now. `problem`: "missing", "signed_out", "limit" or "not_running"; `until`: when a limit
    ends, in s since 1970, if that is known."""

    def __init__(self, name, problem, said="", until=None):
        super().__init__(f"{name}: {said or problem}")
        self.name, self.problem, self.said, self.until, self.at = name, problem, said, until, time.time()


outs = {}  # agent -> its last AgentOut, until it answers again


def agent_out(*args, **kw):
    e = AgentOut(*args, **kw)
    outs[e.name] = e
    return e


class ProcessEnded(CallStalled):
    """The CLI ended or closed its pipes before it replied."""


async def _wait_exit(p):
    try:
        await p.wait()
    except asyncio.CancelledError:
        pass


class ClaudeCLI(LocalVoice):
    name = "claude-cli"  # log prefix
    annotates = True  # replies stream annotation shapes, see start_call
    persists = True  # the conversation is a CLI session on disk, resumed and compacted
    long_edge = PICTURE_LONG_EDGE  # of the screenshot
    webp = True  # the pictures' format; else JPEG, which every model takes
    handover_chars = HANDOVER_CHARS

    def __init__(self, session, model=None):
        self.s = session
        self.model = model or MODEL
        self.proc = None
        self.owed = 0  # results the CLI will still print for turns whose reader was cancelled
        self.sent_ax_version = None  # and the view its frames were in
        self.sent_hotkeys = []
        self.sent_windows = []
        self.frames = int(os.environ.get("MOONWALK_CLAUDE_FRAMES", "1"))
        self.view, self.pieces = View(), []  # the pictures of the last turn: its screenshot and its sharp pieces
        self.cut = None  # cut() for that screenshot
        self.shown_seq, self.between = 0, []  # seq of the frame the last turn showed; up to 2 that came between the last two
        self.look = []  # screenshot steps that asked for a sharp piece or the earlier screens
        self.texts = []  # (app, window, text) of the read_text steps since the last turn
        self.watch_view = None  # the view whose pixels the grid on the pictures of a watch step shows
        self.calls = []  # (ttft_ms, total_ms, input_tokens, output_tokens) per call
        self.resolved_model = None  # model id the CLI reports in its init event
        self.fallback = None  # the last model that answered a turn, or was in use before a change
        self.window = None  # its context size in tokens
        self.controls = {}  # request id -> future with the CLI's answer
        self.settles = []  # ms waited after each command result
        self.plan_mode = True
        self.prime_enabled = os.environ.get("MOONWALK_PRIME", "1") == "1"
        self.inflight = None  # the call still reading its reply; the next call waits for it
        self.aborts = {}  # inflight task -> [aborted, entered_try]
        self.priming, self.prime_task = False, None
        self.thread = None  # a subclass's conversation
        self.marks = {}  # time.monotonic() of the first request, token and JSON object of the current instruction
        self.max_steps = int(os.environ.get("MOONWALK_PLAN_MAX_STEPS", "6"))
        # The finals of the spoken instruction so far, when the last arrived or the voice task ended, and
        # whether a voice task is running and reads new finals itself.
        self.heard, self.heard_at, self.heard_version, self.voice_running = [], 0.0, 0, False
        self.planning = False  # plan_loop runs and takes words that join the instruction
        # What the local fast path did for the current spoken instruction, the newest transcript for it
        # and its worker.
        self.local, self.local_want, self.local_task, self.local_final = new_local(), None, None, False
        self.spoke_at = 0.0  # time.monotonic() of the newest transcript, partial or final
        self.cache = {}  # plan_key(instruction) -> (steps, message) of a plan that completed it
        self.ran = []  # the current task's steps as they can be replayed, None when it cannot be
        self.task_key = None
        self.heard_event = asyncio.Event()  # plan mode: set when heard words make the running plan wrong
        self.changed = 0  # the heard_version of those words
        self.shown_words = 0  # how many of self.heard a turn has had
        # The main planner keeps one conversation on disk, resumed after a crash or restart and compacted in the background.
        # The log of it is kept for every provider, so another one can go on with it.
        self.keeps_log = getattr(session, "job_id", "main") == "main"
        self.restored = False
        self.persist = self.persists and self.keeps_log
        self.session_id = str(uuid.uuid4())
        self.log = []  # the conversation as handover_text reads it: turns with their replies, task ends, job results
        self.handover = ""  # sent with the first turn of a conversation that replaces another
        self.unsent = None  # the handover in the turn that was built last, until that turn is sent
        self.turn_meta = None  # what turn() built, logged by start_call
        self.note = None  # what the last reply asks to keep or correct, until the user gets that reply
        self.remind = None  # the same for agreed times
        self.used = set()  # the numbers of the notes the replies to this instruction used
        self.compact_task = self.warm_task = None
        self.copy = None  # a shorter conversation compact() built, until take_copy() switches to it
        self.can_resume = False  # the CLI has this session on disk: a turn in it was answered
        self.last_call_at = time.monotonic()
        self.closing = False
        self.quiet = False  # turn() builds a turn that must not take the notes waiting for the next real one
        self.history = []  # (instruction, last agent message) of earlier instructions
        self.history_note = ""  # sent with the next turn, when a provider thread was replaced
        self.dictated, self.dictated_at = "", 0.0  # what was typed for the user just before, and when
        self.dictating = False  # the running task decides about words after a dictated text and has only typed so far
        self.stopped_note = ""  # tasks that ended before they were finished, sent with an instruction's first turn
        self.calls0 = 0  # len(self.calls) when the current instruction started
        self.task = None  # stats for the current instruction, see on_text
        self.task_log = []  # one stats dict per finished instruction
        self.call_purpose = None  # telemetry purpose override ("prime", "correction", "retry", ...)
        self.active_call_purpose = None  # snapshot captured by start_call for the inflight call
        self.last_call_id = None  # telemetry model_calls row id of the most recent call
        self.local_req_id = None  # telemetry request id for an active fast-path voice run
        self.local_transcript_id = None  # transcript id to link to local_req_id
        self.last_input_tokens = 0  # input tokens on the most recent call
        self.uploaded = 0  # bytes of the turns this conversation got
        self.asked_pointer = None  # the mouse pointer when the user began to speak this instruction
        self.close_up_of = None  # the point this instruction's close-up shows
        self.short = short.Short() if short.ENABLED and self.persists and getattr(session, "job_id", "main") == "main" else None
        self.led = None  # the request whose first step the short process was asked for
        self.naming = None  # the task that asks it what the steps are for
        self._ax_cache = None  # ((ax_version, view), formatted_lines, elem_count)
        self._size = None, 0  # what the last _long_edge was for, and its result
        self._frame_cache = {}  # (frame.arrived, crop_rect, long_edge, grid, mark) -> (b64, sx, sy, ox, oy, cropped)

    def start(self, prime=True):
        """Starts the CLI: at the first start the saved conversation is taken up, and after that it is resumed."""
        if self.keeps_log and not self.restored:
            self.restored, self.can_resume = True, self.restore()
            if self.persist:
                self.warm_task = self.s.spawn(self.keep_warm())
        self.proc = asyncio.ensure_future(self.launch(resume=self.can_resume) if self.persist else self.launch())
        if self.short:
            self.short.start()
        if prime and self.prime_enabled:
            self.prime_task = self.s.spawn(self.prime())

    def prompt_key(self):
        return hashlib.sha256(self.system_prompt().encode()).hexdigest()[:16]

    def restore(self):
        """Takes up the saved conversation. Returns whether the CLI can resume it: a changed system prompt is not sent
        to a resumed conversation, and another provider cannot open it, so then a new one starts and is told what
        happened."""
        try:
            with open(CONVERSATION) as f:
                saved = json.load(f)
        except (OSError, ValueError):
            return False
        if self.persist and saved.get("provider", self.name) == self.name and saved.get("prompt") == self.prompt_key() \
                and saved.get("session_id"):
            self.session_id, self.log = saved["session_id"], saved.get("log", [])
            told = max((i for i, e in enumerate(self.log) if e.get("kind") == "turn"), default=-1)
            self.handover = "\n".join(removed_note(e["note"], e.get("now")) for e in self.log[told + 1:] if e.get("kind") == "forgot")
            return True
        if saved.get("log"):
            self.handover = handover_text(saved["log"])
            if not self.persists:  # only the CLI's compact() summarizes it
                self.handover = self.cut_handover(self.handover)
            self.log = [{"kind": "handover", "text": self.handover}]
        return False

    def cut_handover(self, text):
        return text if len(text) <= self.handover_chars else "\n".join(
            [HANDOVER, "(earlier requests are left out)", text[-self.handover_chars:].partition("\n")[2]])

    def forget_notes(self, notes, now=None):
        """The user removed these notes, or changed one to `now`: the next request says so, and the next handover leaves
        out what they say."""
        if not self.log:
            return
        self.log += [{"kind": "forgot", "note": n, **({"now": now} if now else {})} for n in notes]
        if self.handover.startswith(HANDOVER):  # not sent yet
            self.handover = handover_text(self.log)
        else:
            self.handover = "\n".join([self.handover] * bool(self.handover) + [removed_note(n, now) for n in notes])
        self.cache.clear()
        self.history = [h for h in self.history if not any(says(" ".join(h), n, 0.5) for n in notes)]
        self.save()

    def unsorted_summary(self):
        """The summary of earlier requests as long as facts about the user can be in it that are not in the notes."""
        return "\n".join(line.removeprefix(SUMMARY) for line in handover_text(self.log).splitlines() if line.startswith(SUMMARY))

    def save(self):
        if not self.keeps_log:
            return
        os.makedirs(os.path.dirname(CONVERSATION), exist_ok=True)
        tmp = CONVERSATION + ".tmp"
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            json.dump({"provider": self.name, "session_id": self.session_id, "prompt": self.prompt_key(), "log": self.log}, f)
        os.replace(tmp, CONVERSATION)

    def interrupt(self):
        """The user took over or gave a new instruction: stop the call in flight instead of waiting for its reply."""
        if self.s.takeover.is_set():
            self.invalidate_completion()
            self.abort()
            return
        if not self.priming and self.inflight and not self.inflight.done():
            # The next turn resends the whole state, in case the stopped turn is not in the model's history.
            self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
            self.invalidate_completion()
            self.abort()

    def invalidate_completion(self):
        """Discard replay state and replies after interruption or restart."""
        self.cache.clear()
        self.ran = None
        self.task_key = None
        self.said = ""
        self.history.clear()
        self.history_note = ""
        self.s.reply = None

    async def observe_after(self, frame, version):
        """Waits for screen state received after the last action. A screen that did not move sends none, so after
        OBSERVATION_TIMEOUT_S the task goes on with the state as it is. False only when the client is gone."""
        deadline = time.monotonic() + OBSERVATION_TIMEOUT_S
        while self.s.frame is frame and self.s.ax_version == version:
            if self.s.takeover.is_set():
                raise Interrupted("user takeover")
            if self.s.closed or not (self.s.channel and self.s.channel.readyState == "open"):
                return False
            if time.monotonic() >= deadline:
                return True
            await asyncio.sleep(0.01)
        self.sent_ax_version = None
        return True

    async def rests(self, frame, version):
        """Whether nothing came for SETTLED_S after a step the client saw settle, and no change of the elements is announced.
        Not while a text field has the keyboard: its caret blinks, which is a change of the picture."""
        if any(e.get("focused") and e.get("role") in FIELD_ROLES for e in self.s.ax.values()):
            return False
        end = time.monotonic() + SETTLED_S
        while self.s.frame is frame and self.s.ax_version == version and not self.s.takeover.is_set():
            if time.monotonic() >= end:
                return time.monotonic() - self.s.ax_due >= AX_DUE_S
            await asyncio.sleep(0.01)
        return False

    async def held_back(self, call, reply, seen):
        """Passes on the queue `reply` of a call that started before the screen state after `seen` was here. When something
        differs by then from what the call was shown, nothing of its reply runs, and the planner looks again."""
        try:
            await self.observe_after(*seen)
            await asyncio.sleep(READ_S)
        except Interrupted:
            pass  # the call ends too
        shown, now = self.s.still_id, None if self.s.takeover.is_set() else await self.s.still(look=True)
        self.s.still_id = shown  # steps name the picture their turn was shown
        late = call.elements != self.s.ax or not now or not call.still or await asyncio.to_thread(differ, call.still.image, now.image)
        if late and not self.s.takeover.is_set():
            call.overtaken = "the screen changed just after your last step"
            return await call.queue.put(CUT)
        while (item := await reply.get()) is not StopAsyncIteration:
            await call.queue.put(item)
        await call.queue.put(item)

    def abort(self):
        """Stop the call in flight and keep the conversation; the next turn sends the whole screen again."""
        self.invalidate_completion()
        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
        self.stop_reply()

    async def control(self, p, request):
        """The CLI's answer to a control request. A call that is reading its reply takes the answer; else this reads."""
        rid, reader = uuid.uuid4().hex, None
        got = self.controls[rid] = asyncio.get_running_loop().create_future()
        try:
            p.stdin.write((json.dumps({"type": "control_request", "request_id": rid, "request": request}) + "\n").encode())
            async with asyncio.timeout(CONTROL_S):
                while not got.done():
                    if self.inflight is None or self.inflight.done():
                        if p.stdout.at_eof():
                            break
                        reader = self.inflight = asyncio.ensure_future(self.read_control(p, got))  # the next call waits for it
                    await asyncio.wait([got, self.inflight], return_when=asyncio.FIRST_COMPLETED)
        except (TimeoutError, OSError):
            pass
        finally:
            del self.controls[rid]
            if reader:
                reader.cancel()
            if not got.done():
                got.cancel()
        if got.cancelled():
            raise RuntimeError("Claude did not answer.")
        r = got.result()
        if r.get("subtype") != "success":
            raise RuntimeError(r.get("error") or "Claude refused it.")
        return r.get("response") or {}

    async def read_control(self, p, got):
        while not got.done() and (line := await p.stdout.readline()):
            self.take_control(json.loads(line))

    def take_control(self, e):
        if e.get("type") == "control_response":
            got = self.controls.get(e["response"].get("request_id"))
            if got and not got.done():
                got.set_result(e["response"])

    async def change_model(self, model):
        """The next turn goes to `model`, in the same conversation; a reply being written is finished by the old one.
        Raises RuntimeError and keeps the old model when Claude Code refuses it."""
        try:
            p = self.proc and await asyncio.shield(self.proc)
        except (RuntimeError, ValueError, OSError):
            p = None
        self.fallback, answering = self.fallback or self.model, self.owed
        if p and p.returncode is None:
            full = (await self.control(p, {"subtype": "set_model", "model": model})).get("model")
            p.model = model
        else:
            full = None
        if not answering:  # else the next turn names it
            self.resolved_model = full
        self.model, self.window = model, None
        self.cache.clear()  # plans another model wrote
        print(f"{self.name} model: {full or model}", flush=True)
        if self.persist and p and p.returncode is None:
            self.s.spawn(self.settle_in(p, model))

    async def settle_in(self, p, model):
        """After a change of model with nothing running, a short turn fills its prompt cache and shows whether the
        account may use it. A long conversation is shortened first when the model has less room."""
        if self.last_input_tokens >= LONG_CONVERSATION:
            try:
                self.window = (await self.control(p, {"subtype": "get_context_usage"})).get("rawMaxTokens")
            except RuntimeError:
                pass
        if model != self.model or self.s.is_busy() or self.priming:
            return
        if self.last_input_tokens >= self.compact_at():
            if not (self.compact_task and not self.compact_task.done()):
                self.compact_task = self.s.spawn(self.compact())
        elif self.can_resume:
            await self.warm()

    def compact_at(self):
        """Input tokens from which the conversation is shortened: before the model's context is full."""
        return min(COMPACT_AT, int(self.window * 0.7)) if self.window else COMPACT_AT

    def go_back(self, why):
        """The account may not use the model just chosen: the one before it goes on. Returns whether there is one."""
        if not self.fallback or self.model == self.fallback:
            return False
        refused, self.model = self.model, self.fallback
        self.resolved_model = None
        print(f"{self.name} refused {refused}, back to {self.model}: {why}", flush=True)
        if hook := getattr(self.s, "model_refused", None):
            hook(refused, self.model)
        return True

    def current(self):
        """The running CLI process, or None while it starts or after it exited."""
        p = self.proc
        if p and p.done() and not p.cancelled() and not p.exception() and p.result().returncode is None:
            return p.result()
        return None

    def stop_reply(self):
        """Ends the reply being written with the CLI's interrupt request, which keeps the conversation. A turn not sent
        yet is not sent."""
        state = self.aborts.get(self.inflight)
        if state is None or self.inflight.done():
            return
        state[0] = True
        if not state[1] or (p := self.current()) is None:
            self.inflight.cancel()
            return
        p.stdin.write((json.dumps({"type": "control_request", "request_id": uuid.uuid4().hex,
                                   "request": {"subtype": "interrupt"}}) + "\n").encode())
        self.s.spawn(self.end_stuck(p, self.inflight))

    async def end_stuck(self, p, call):
        """A CLI that ignores the interrupt is replaced; the conversation is resumed in a new process."""
        try:
            await asyncio.wait_for(asyncio.shield(call), 3)
        except TimeoutError:
            self.drop_process(p)
        except BaseException:
            pass

    def drop_process(self, p):
        """Terminate a stuck or runaway CLI process; the next call resumes its conversation in a new one."""
        if p.returncode is None:
            p.stopped = True
            p.terminate()
            self.s.spawn(_wait_exit(p))
        self.release(p)

    def release(self, p):
        """The next call starts a new process if `p` is still the active one. Returns whether it was. The saved
        conversation is resumed there, or, when the CLI could not resume it, replaced by one told what happened."""
        if not (self.proc and self.proc.done() and not self.proc.cancelled() and not self.proc.exception()
                and self.proc.result() is p):
            return False
        self.invalidate_completion()
        self.proc = None
        self.owed = 0
        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
        if not self.persist:
            self.history_note = self._summary_note()
        elif "--resume" in p.argv and not p.answered:
            self.new_session(handover_text(self.log))
        else:
            self.unstarted()
        return True

    def unstarted(self):
        """A conversation with no answered turn cannot be resumed, and the CLI refuses its id once it stored a turn:
        the next process starts a new one, told the same handover. Its turns were not answered: the retry sends them again."""
        if not self.can_resume:
            told = [e for e in self.log if e.get("kind") in ("handover", "forgot")]
            self.new_session(handover_text(told) if any(e["kind"] == "handover" for e in told) else "")

    def new_session(self, handover=""):
        """Starts a new saved conversation, told `handover` in its first turn."""
        self.session_id, self.can_resume, self.handover, self.uploaded = str(uuid.uuid4()), False, handover, 0
        self.log = [{"kind": "handover", "text": handover}] if handover else []
        self.save()

    def lost(self, p):
        """The CLI closed its pipes. It can take half a second more to end; watch() then logs why."""
        self.release(p)
        asyncio.get_running_loop().call_later(3, lambda: p.returncode is None and p.kill())
        return ProcessEnded("the claude process ended")

    async def watch(self, p):
        """Logs why a CLI process ended by itself, and replaces it at once if no call did, so no request waits for it."""
        t0, err = time.monotonic(), collections.deque(maxlen=5)
        async for line in p.stderr:
            err.append(line.decode(errors="replace").rstrip())
            print(err[-1], file=sys.stderr, flush=True)
        code, ran = await p.wait(), time.monotonic() - t0
        if getattr(p, "stopped", False):
            return
        why = f"signal {signal.Signals(-code).name}" if code < 0 else f"exit code {code}"
        print(f"{self.name} process {p.pid} ended at {time.strftime('%H:%M:%S')} after {ran:.0f} s, {why}, "
              f"stderr: {' | '.join(err) or 'empty'}", flush=True)
        if self.release(p) and ran >= RESTART_AFTER_S and not self.closing:
            self.start(prime=False)

    async def compact(self, during_task=False):
        """Builds the next conversation in the background: what happened in words, with the current screen only,
        started and primed so its prompt is cached. After a task it waits until nothing runs; during a long task it
        starts at once. It replaces the current one between two calls, told what was logged after it was started; a
        call before then is answered in the current one."""
        while not during_task and (self.s.is_busy() or self.priming or (self.inflight and not self.inflight.done())):
            await asyncio.sleep(0.05)
        n, sid = len(self.log), str(uuid.uuid4())
        text = handover_text(self.log)
        if len(text) > HANDOVER_CHARS:
            text = await self.shorten(text)
        content, sent = self.full_turn(PRIME)
        note = self.s.unfinished_note() if hasattr(self.s, "unfinished_note") else ""
        running = "The last request above is not finished yet: the next turns continue it.\n" if during_task else ""
        content[0]["text"] = text + "\n" + running + "\n" + (note + "\n" if note else "") + content[0]["text"]
        mem = getattr(self.s, "memory", None)
        notes = mem.notes() if mem else []
        if new := {str(n["id"]): n["text"] for n in notes if not n["subject"]}:
            used = sorted({n["subject"] for n in notes if n["subject"]})
            content.append({"type": "text", "text": (
                'Also add "subjects" to this one reply, with a heading of one or two words for each of these facts about the user, such as '
                f'{{"noop":true,"subjects":{{"3":"Work"}}}}. Headings: {", ".join(used or ["Work", "People", "Home", "How you like it"])}, '
                f"or a new one when none fits. Facts: {json.dumps(new, ensure_ascii=False)}")})
        proc = asyncio.ensure_future(self.launch(session_id=sid))
        try:
            p = await proc
            reply = await self.ask(p, content, "compact")
        except asyncio.CancelledError:
            await stop_process(proc)
            raise
        except (RuntimeError, ValueError, OSError, TimeoutError) as e:
            print(f"{self.name} compacting failed: {e}", flush=True)
            await stop_process(proc)
            return
        if new:
            self.sort_notes(reply, new)
        if self.closing:
            await stop_process(proc)
            return
        if self.copy:
            self.s.spawn(stop_process(self.copy[0]))
        self.copy = (proc, sid, text, self.log, n, sent)
        if not self.s.is_busy() and not (self.inflight and not self.inflight.done()):
            self.take_copy()  # a running task switches before its next turn instead

    def sort_notes(self, reply, new):
        try:
            subjects = _reply(reply).get("subjects")
        except ValueError:
            return
        for id, subject in subjects.items() if isinstance(subjects, dict) else ():
            if id in new and isinstance(subject, str) and subject.strip():
                self.s.memory.sort(int(id), subject)
        self.s.send_memory()

    def take_copy(self):
        """Switches to the shorter conversation compact() built, if one is ready, telling it what was logged after it was
        started. Called only where no turn is being written or answered, so a turn never goes to the other process."""
        if not self.copy:
            return
        (proc, sid, text, log, n, sent), self.copy = self.copy, None
        p = proc.result()
        if log is not self.log or p.returncode is not None:  # the conversation was replaced meanwhile, or the copy died
            self.s.spawn(stop_process(proc))
            return
        old, self.proc, self.session_id = self.proc, proc, sid
        self.follow_model(p)
        later, self.log = self.log[n:], [{"kind": "handover", "text": text}] + self.log[n:]
        rest = handover_text(later, text).splitlines()[1:]
        self.handover = "Since that summary was written:\n" + "\n".join(rest) if rest else ""
        # The copy saw the screen of its first turn; after anything more the whole screen is sent again.
        moved = later or self.s.is_busy()
        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = (None, [], []) if moved else sent
        self.owed, p.answered, self.last_call_at, self.can_resume = 0, 1, time.monotonic(), True
        self.last_input_tokens = self.uploaded = 0
        self.save()
        if old:
            self.s.spawn(stop_process(old))
        print(f"{self.name} switched to a compacted conversation ({len(text)} chars of history)", flush=True)

    def follow_model(self, p):
        """Tells a process that was started with another model which one is in use now."""
        if p.model != self.model:
            p.stdin.write((json.dumps({"type": "control_request", "request_id": uuid.uuid4().hex,
                                       "request": {"subtype": "set_model", "model": self.model}}) + "\n").encode())
            p.model = self.model

    def full_turn(self, instruction):
        """A turn with the whole current screen for a new conversation. The current conversation's record of what it
        was sent, and the notes waiting for its next turn, stay as they were. Returns the content and that record."""
        keep = (self.sent_ax_version, self.sent_hotkeys, self.sent_windows, self.turn_meta,
                self.stopped_note, self.history_note, self.handover, self.frames, self.view, self.pieces, self.between, self.shown_seq)
        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
        self.stopped_note = self.history_note = self.handover = ""
        self.frames, self.quiet = min(self.frames, 1), True
        try:
            content = self.turn(instruction, "none")
            return content, (self.sent_ax_version, self.sent_hotkeys, self.sent_windows)
        finally:
            (self.sent_ax_version, self.sent_hotkeys, self.sent_windows, self.turn_meta,
             self.stopped_note, self.history_note, self.handover, self.frames, self.view, self.pieces, self.between,
             self.shown_seq) = keep
            self.quiet = False

    async def ask(self, p, content, purpose):
        """One turn on a process that is not the current one. Returns the reply text."""
        p.stdin.write((json.dumps({"type": "user", "message": {"role": "user", "content": content}}) + "\n").encode())
        await p.stdin.drain()
        t0, ttft = time.monotonic(), None
        async with asyncio.timeout(CALL_TIMEOUT_S):
            while line := await p.stdout.readline():
                e = json.loads(line)
                if e.get("type") == "stream_event" and (e["event"].get("delta") or {}).get("type") == "text_delta":
                    ttft = ttft or (time.monotonic() - t0) * 1000
                if e.get("type") != "result":
                    continue
                p.api_ms = e.get("duration_api_ms", 0)
                total, u = (time.monotonic() - t0) * 1000, e.get("usage") or {}
                cached = u.get("cache_read_input_tokens", 0) or 0
                tokens_in = (u.get("input_tokens", 0) or 0) + (u.get("cache_creation_input_tokens", 0) or 0) + cached
                self.s.record_model_call(provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                                         ttft_ms=ttft or total, total_ms=total, input_tokens=tokens_in,
                                         cached_input_tokens=cached, output_tokens=u.get("output_tokens", 0) or 0,
                                         status="error" if e.get("is_error") else "ok",
                                         reply_preview=e.get("result") or "")
                print(f"{self.name} {purpose} call: ttft={ttft or total:.0f} ms total={total:.0f} ms in={tokens_in} "
                      f"(cached {cached})", flush=True)
                if e.get("is_error"):
                    raise RuntimeError(f"claude: {e.get('result') or e.get('subtype')}")
                return e.get("result") or ""
        raise RuntimeError(f"claude exited with code {await p.wait()}")

    async def shorten(self, text):
        """The handover with its oldest requests summarized by the model, the newest half kept word for word."""
        head, *lines = text.splitlines()
        keep, size = [], 0
        while lines and size + len(lines[-1]) < HANDOVER_CHARS // 2:
            size += len(lines[-1]) + 1
            keep.insert(0, lines.pop())
        lines = [line for line in keep if line.startswith(REMOVED)] + lines
        n, mem = len(self.log), getattr(self.s, "memory", None)
        facts = ("" if not mem else (
            " Leave out facts and preferences of the user: write them after the text instead, below a line that says FACTS, "
            'one JSON object per line: {"fact":"one short sentence to the user, such as: You live in Pune.","request":"the request it comes from, '
            'word for word","said":true}. "said" is false for what they did not say and one could only conclude from the request: '
            "keep that out of the text too. Write the line FACTS also when there are none, and leave out facts that are known already: "
            + json.dumps([n["text"] for n in mem.notes()], ensure_ascii=False)))
        proc = asyncio.ensure_future(self.launch(session_id=str(uuid.uuid4())))
        try:
            summary = await self.ask(await proc, [{"type": "text", "text": (
                "Summarize these earlier requests in plain text for whoever continues the work. Keep what the user asked "
                "in their own words, the day and time of it, any preference or fact they stated, what was done and how it ended. Leave out what a note "
                "said that they removed. No JSON." + facts + "\n\n"
                + "\n".join(lines))}], "summary")
        finally:
            await stop_process(proc)
        summary, found, facts = summary.partition("\nFACTS") if mem else (summary, "", "")
        if found:
            summary = self.keep_facts(summary, facts, " ".join("\n".join(lines).split()), self.log[n:])
        return "\n".join([head, (SUMMARY_WITHOUT_FACTS if found else SUMMARY) + " ".join(summary.split())] + keep)

    def keep_facts(self, summary, facts, source, later):
        """Moves the facts a summary left out to the notes. Returns the summary without what the user did not say.
        `source`: what was summarized. `later`: what was logged since."""
        mem = self.s.memory
        known = {n["text"].casefold() for n in mem.notes()}
        for line in facts.splitlines():
            try:
                f = json.loads(line)
                fact, request, said = " ".join(f["fact"].split()), " ".join(str(f.get("request") or "").split()), f.get("said") is True
            except (ValueError, TypeError, KeyError, AttributeError):
                continue
            if fact.casefold() in known or any(e.get("kind") == "forgot" and says(fact, e["note"], 0.5) for e in later):
                continue
            # The words shown as the user's own must be theirs, not the model's.
            quoted = request and f"Request: {quote(request)}" in source
            if not said or quoted and not says(request, fact, 0.5):
                summary = " ".join(p for p in re.split(r"(?<=[.!?])\s+", summary) if not says(p, fact, 1))
                continue
            mem.note(fact, *(("request", request, mem.asked_at(request)) if quoted else ("summary", None, 0)))
        self.s.send_memory()
        return summary

    async def keep_warm(self):
        """While a screen frame came recently, someone is at the Mac: a short turn renews the prompt cache before it
        expires. Frames stop while the Mac sleeps or is locked, so the first ones after it wake warm it again."""
        while not self.closing:
            await asyncio.sleep(WARM_CHECK_S)
            f = self.s.frame
            if f is None or time.monotonic() - f.arrived > PRESENT_S or time.monotonic() - self.last_call_at < WARM_S:
                continue
            if self.s.is_busy() or self.priming or (self.inflight and not self.inflight.done()) or self.current() is None \
                    or (self.compact_task and not self.compact_task.done()):
                continue
            await self.warm()

    async def warm(self):
        """A short turn without an instruction."""
        prev, self.call_purpose, self.quiet = self.call_purpose, "warm", True
        try:
            content = self.turn(WARM, "none")
        finally:
            self.quiet = False
        try:
            await (await self.start_call(content))
        except (RuntimeError, ValueError, OSError):
            pass
        finally:
            self.call_purpose = prev

    def clear_conversation(self):
        """Clear history: a new, empty conversation replaces the saved one."""
        if not self.persist:
            self.log = []
            return self.save()
        if self.compact_task:
            self.compact_task.cancel()
        if self.copy:
            self.s.spawn(stop_process(self.copy[0]))
            self.copy = None
        self.invalidate_completion()
        old = self.proc
        self.new_session()
        self.owed, self.inflight = 0, None
        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
        self.proc = asyncio.ensure_future(self.launch())
        if old:
            self.s.spawn(stop_process(old))
        if self.prime_enabled:
            self.prime_task = self.s.spawn(self.prime())

    async def prime(self):
        """One turn with the current screen and elements and no instruction, before the user gives one."""
        self.priming = True
        try:
            await self.prime_turn()
        finally:
            self.priming = False

    async def prime_turn(self):
        s = self.s
        for _ in range(100):  # up to 5 s for the first ax.snapshot and frame
            if s.ax_version and s.frame:
                break
            await asyncio.sleep(0.05)
        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
        t0 = time.monotonic()
        prev_purpose, self.call_purpose = self.call_purpose, "prime"
        try:
            reply = await (await self.start_call(self.turn(PRIME, "none")))
        except (RuntimeError, ValueError, OSError) as e:
            print(f"{self.name} priming failed: {e}", flush=True)
            return
        finally:
            self.call_purpose = prev_purpose
        print(f"{self.name} primed in {(time.monotonic() - t0) * 1000:.0f} ms: {reply[:60]!r}", flush=True)

    def system_prompt(self):
        prompt = PLAN_PROMPT.replace("MAX_STEPS", str(self.max_steps))
        if os.environ.get("MOONWALK_REVIEW") == "off":  # the Mac app holds nothing for approval
            prompt = prompt.replace(URL_REVIEW, "").replace(STEP_REVIEW, "")
        prompt = prompt.replace("\n\nChecks:\n", f"\n\n{live.TEXT}\n\nChecks:\n", 1)
        if agents := getattr(self.s, "agents", None):
            prompt += agents.prompt()
        if self.name == "claude-cli" and os.environ.get("MOONWALK_CLAUDE_EFFORT", "off") == "off":
            prompt += NO_THINKING
        return prompt

    async def launch(self, resume=False, session_id=None):
        args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--include-partial-messages", "--model", self.model, "--system-prompt", self.system_prompt(), "--tools", "",
                "--strict-mcp-config", "--setting-sources", "", "--safe-mode",
                "--settings", '{"alwaysThinkingEnabled":false,"effortLevel":"low"}']
        if self.persist:
            args += ["--resume" if resume else "--session-id", session_id or self.session_id]
            os.makedirs(CLAUDE_CWD, exist_ok=True)
        else:
            args.append("--no-session-persistence")
        # off (the default) asks for low effort without extended thinking. claude-sonnet-5-6 still thinks briefly on about
        # half its calls: its API allows only adaptive thinking and refuses thinking.type disabled.
        # An explicit level turns thinking on and passes --effort.
        effort = os.environ.get("MOONWALK_CLAUDE_EFFORT", "off")
        if effort != "off":
            if effort not in EFFORTS:
                raise RuntimeError(f"MOONWALK_CLAUDE_EFFORT must be off or one of {', '.join(EFFORTS)}")
            args[args.index("--settings") + 1] = '{"alwaysThinkingEnabled":true}'
            args += ["--effort", effort]
        # Uses the CLI's own login, so an API key in this environment must not leak into it.
        env = {k: v for k, v in os.environ.items() if k != "ANTHROPIC_API_KEY"}
        env["DISABLE_AUTO_COMPACT"] = "1"
        if effort == "off":
            # The settings alone can still permit adaptive thinking.
            env.update(MAX_THINKING_TOKENS="0", CLAUDE_CODE_DISABLE_ADAPTIVE_THINKING="1")
        try:
            p = await asyncio.create_subprocess_exec(*CLAUDE, *args, env=env, stdin=asyncio.subprocess.PIPE,
                                                     stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                                                     limit=1 << 24, cwd=CLAUDE_CWD if self.persist else None)
        except FileNotFoundError:
            raise agent_out(self.name, "missing") from None
        p.argv, p.answered, p.model = args, 0, args[args.index("--model") + 1]  # self.model can have changed since
        p.api_ms = 0  # the CLI reports duration_api_ms summed over all turns of the process
        self.s.spawn(self.watch(p))
        return p

    async def close(self):
        self.closing = True
        for task in (self.prime_task, self.compact_task, self.warm_task):  # each would start a process again
            if task:
                task.cancel()
        if self.short:
            await self.short.close()
        if self.copy:
            await stop_process(self.copy[0])
            self.copy = None
        if self.calls:
            (t50, t95), (c50, c95), (i50, i95), (o50, o95) = (percentiles(list(v)) for v in zip(*self.calls))
            print(f"{self.name} {self.resolved_model}: n={len(self.calls)} ttft p50={t50:.0f} ms p95={t95:.0f} ms "
                  f"total p50={c50:.0f} ms p95={c95:.0f} ms input tokens p50={i50:.0f} p95={i95:.0f} "
                  f"output tokens p50={o50:.0f} p95={o95:.0f}", flush=True)
        if self.settles:
            p50, p95 = percentiles(self.settles)
            print(f"{self.name} settle: n={len(self.settles)} p50={p50:.0f} ms p95={p95:.0f} ms", flush=True)
        if self.proc:
            await stop_process(self.proc)

    async def start_call(self, content, on_obj=None):
        """Wait for the call in flight, then start one call as a task returning the reply text. `on_obj(kind, obj)`
        gets each object ReplyScanner finds as the reply streams."""
        if self.inflight and not self.inflight.done() and self._inflight_purpose() in ("prime", "warm") \
                and self._current_purpose() not in ("prime", "warm"):
            self.stop_reply()  # a turn that only warms the cache gives way to the user's request
        if self.inflight:
            await asyncio.wait({self.inflight})  # its error or cancellation is its caller's and must not end this call too
            self.inflight = None
        if self.proc and self.proc.done() and (self.proc.cancelled() or self.proc.exception()
                                               or self.proc.result().returncode is not None):
            # The watcher normally restarted it already; resume the conversation if not, with the whole screen.
            code = "cancelled" if self.proc.cancelled() else self.proc.exception() or self.proc.result().returncode
            print(f"{self.name} process exited with {code}; restarting", flush=True)
            self.invalidate_completion()
            self.owed, self.inflight = 0, None
            self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
            if self.persist:
                self.unstarted()
            self.proc = asyncio.ensure_future(self.launch(resume=self.can_resume) if self.persist else self.launch())
        view, pieces = self.view, self.pieces
        scan, shapes = ReplyScanner(), annotate.AnnotationStreamParser(
            dict(self.s.ax), named=getattr(self.s, "named", None), place=lambda shape: view.points(shape, pieces))
        marks, still, replaced = self.marks, getattr(self.s, "still_id", None), False
        coming = ""  # the reply so far, until the client knows of its page
        writing = artifacts.Writing()

        def on_delta(chunk):
            # Each annotation shape is drawn as soon as its JSON object closes; the annotate step itself then draws nothing.
            # The reply's first shape without a name replaces the drawings not kept, unless its step adds.
            nonlocal replaced, coming
            if on_obj and not coming.startswith("told"):
                coming += chunk
                if plan := live.early(coming):
                    # A loop goes on until the page is there.
                    if '"loop"' not in coming and "loop" not in (self.s.live_page or {}):
                        self.s.live_plan(plan)
                    coming = "told"
            for shape in shapes.feed(chunk):
                self.s.send(annotate.make_overlay_message([shape], append=shapes.add or replaced or "name" in shape, still=still))
                replaced = replaced or "name" not in shape
            if on_obj:
                for kind, obj in scan.feed(chunk):
                    if kind != "text":
                        marks.setdefault("json", time.monotonic())
                        obj = view.points(obj, pieces)
                    elif obj[0] == "points":
                        obj = (*obj[:3], view.points(obj[3]))
                    on_obj(kind, obj)
                if more := writing.feed(chunk):  # behind the steps before it
                    on_obj("text", ("writing", *more))
                if scan.in_plan:  # it does something, so the words were an instruction
                    self.s.tell()
        self.active_call_purpose = self._current_purpose()
        entry = self.turn_meta or {"kind": "text", "text": next((b.get("text", "") for b in content
                                                                 if isinstance(b, dict) and b.get("type") == "text"), "")}
        self.turn_meta = None
        self.log.append(entry)
        self.inflight = asyncio.ensure_future(self.call(content, on_delta))
        self.inflight.add_done_callback(lambda t, e=entry: self.answered(t, e))
        self.aborts[self.inflight] = [False, False]
        self.inflight.add_done_callback(lambda t: t.cancelled() or t.exception())  # a cut call's error is expected
        # A new instruction cancels the task waiting here; the call still reads its reply, so the next one stays in step.
        waiter = asyncio.shield(self.inflight)
        waiter.add_done_callback(lambda t: t.cancelled() or t.exception())  # it may be abandoned; do not log that
        return waiter

    def answered(self, call, entry):
        if call.cancelled() or call.exception():
            return
        entry["reply"] = call.result()
        outs.pop(self.name, None)
        if self._inflight_purpose() != "look":  # its reply is not the one the user gets
            try:
                reply = _reply(entry["reply"])
            except ValueError:
                reply = {}
            self.note, self.remind, used = reply.get("note"), reply.get("remind"), reply.get("used")
            self.used |= {i for i in used if type(i) is int} if isinstance(used, list) else set()
        self.last_call_at, self.can_resume = time.monotonic(), True
        if self.persist and (p := self.current()):
            p.answered += 1
        self.save()

    def _current_purpose(self):
        if self.call_purpose:
            return self.call_purpose
        if self.priming:
            return "prime"
        return "plan"

    def _inflight_purpose(self):
        return self.active_call_purpose or self._current_purpose()

    def shown(self, reply):
        """The beginning of a reply for the log and telemetry, without what it types into a password field."""
        if any(map(is_password, self.s.ax.values())):
            try:
                obj = _reply(reply)
                for step in obj.get("plan") or []:
                    parse_action(step)
            except (ValueError, AttributeError, TypeError):  # where the text is cannot be told
                return f"[invalid reply, {len(reply)} characters]"
        reply = reply[:4000]
        steps = [obj for _, obj in ReplyScanner().feed(reply) if isinstance(obj, dict)]
        for text in self.s.hide_typed(steps, planned=True, unseen=True):
            for s in (json.dumps(text)[1:-1], json.dumps(text, ensure_ascii=False)[1:-1]):
                reply = reply.replace(s, "[text]")
        return telemetry.hide(reply)

    def record_call_error(self, t0, status, err=""):
        """Record a failed, stalled, cut, or interrupted model call."""
        req_id = None if self.priming else self.s.active_request_id
        total_ms = (time.monotonic() - t0) * 1000 if t0 is not None else None
        self.last_call_id = self.s.record_model_call(
            provider=self.name, model=self.resolved_model or self.model, purpose=self._inflight_purpose(),
            ttft_ms=None, total_ms=total_ms, status=status, reply_preview=err, request_id=req_id,
        )

    async def call(self, content, on_delta=None):
        """Send one user turn, return the reply text. Logs time to first token, total time and tokens.
        `on_delta` gets each text chunk of this turn's reply as it streams."""
        me = asyncio.current_task()
        state = self.aborts[me]
        marks = self.marks
        purpose = self._inflight_purpose()
        req_id = None if self.priming else self.s.active_request_id
        t0, ttft = None, None
        try:
            state[1] = True
            if state[0]:
                raise Interrupted(f"{self.name} turn interrupted")
            if self.proc is None:
                self.start(prime=False)
            p = await asyncio.shield(self.proc)
            if state[0]:
                raise Interrupted(f"{self.name} turn interrupted")
            self.owed += 1
            try:
                self.follow_model(p)
                line = (json.dumps({"type": "user", "message": {"role": "user", "content": content}}) + "\n").encode()
                p.stdin.write(line)
                self.uploaded += len(line)
                self.unsent = None
                await p.stdin.drain()
            except ConnectionError:
                self.record_call_error(None, "error", "the claude process ended")
                raise self.lost(p) from None
            t0, ttft, reply, head = time.monotonic(), None, "", ""
            fault = resets = None  # what the CLI says of an error, and when a limit that was reached ends
            answering = self.model
            deadline = t0 + CALL_TIMEOUT_S
            marks.setdefault("request", t0)
            self.s.vlog("call")
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    self.drop_process(p)
                    self.s.record_model_call(
                        provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                        ttft_ms=ttft, total_ms=(time.monotonic() - t0) * 1000, status="stalled",
                        reply_preview=f"timed out after {deadline - t0:g} s", request_id=req_id,
                    )
                    print(f"{self.name} call aborted: timed out after {deadline - t0:g} s; restarting", flush=True)
                    raise CallStalled(f"timed out after {deadline - t0:g} s")
                try:
                    async with asyncio.timeout(remaining):
                        line = await p.stdout.readline()
                except TimeoutError:
                    self.drop_process(p)
                    self.s.record_model_call(
                        provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                        ttft_ms=ttft, total_ms=(time.monotonic() - t0) * 1000, status="stalled",
                        reply_preview=f"timed out after {deadline - t0:g} s", request_id=req_id,
                    )
                    print(f"{self.name} call aborted: timed out after {deadline - t0:g} s; restarting", flush=True)
                    raise CallStalled(f"timed out after {deadline - t0:g} s") from None
                if not line:
                    if state[0]:
                        self.s.record_model_call(
                            provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                            ttft_ms=ttft, total_ms=(time.monotonic() - t0) * 1000,
                            status="interrupted", request_id=req_id,
                        )
                        raise Interrupted(f"{self.name} turn interrupted")
                    self.s.record_model_call(
                        provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                        ttft_ms=ttft, total_ms=(time.monotonic() - t0) * 1000, status="error",
                        reply_preview="the claude process ended", request_id=req_id,
                    )
                    raise self.lost(p)
                e = json.loads(line)
                self.take_control(e)
                if e.get("type") == "assistant":
                    fault = e.get("error") or fault
                if (info := e.get("rate_limit_info")) and info.get("status") == "rejected":
                    resets = info.get("resetsAt")
                # Each turn begins with the model that answers it. A change during the turn counts from the next one.
                if e.get("type") == "system" and e.get("subtype") == "init" and self.owed == 1:
                    if e.get("model") != self.resolved_model:
                        self.resolved_model = e.get("model")
                        print(f"{self.name} model: {self.resolved_model}", flush=True)
                if e.get("type") == "stream_event" and self.owed == 1 \
                        and e["event"].get("delta", {}).get("type") == "text_delta":
                    if ttft is None:
                        ttft = (time.monotonic() - t0) * 1000
                        self.s.active_ttft_ms = round(ttft)
                    marks.setdefault("token", time.monotonic())
                    chunk = e["event"]["delta"].get("text", "")
                    reply += chunk
                    if len(head) < 400:
                        head += chunk
                        if any(k in head for k in LONG_REPLIES):
                            if not self.s.at_step:
                                self.s.runs({"action": LONG_REPLIES[0]})
                            deadline = max(deadline, t0 + ARTIFACT_TIMEOUT_S)
                    try:
                        deadline = still_writing(reply, chunk, t0, deadline)
                    except CallStalled as e:
                        self.drop_process(p)
                        self.s.record_model_call(
                            provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                            ttft_ms=ttft, total_ms=(time.monotonic() - t0) * 1000, status="stalled",
                            reply_preview=str(e), request_id=req_id,
                        )
                        print(f"{self.name} call aborted: {e}; restarting", flush=True)
                        raise
                    if on_delta:
                        on_delta(chunk)
                if e.get("type") != "result":
                    continue
                api, p.api_ms = e.get("duration_api_ms", 0) - p.api_ms, e.get("duration_api_ms", 0)
                self.owed = max(0, self.owed - 1)  # 0 already when a process that is being ended prints one more result
                if self.owed:
                    continue
                if state[0]:  # the turn ended on an interrupt; the conversation goes on in this process
                    self.s.record_model_call(
                        provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                        ttft_ms=ttft, total_ms=(time.monotonic() - t0) * 1000, status="interrupted", request_id=req_id,
                    )
                    raise Interrupted(f"{self.name} turn interrupted")
                total = (time.monotonic() - t0) * 1000
                u = e.get("usage") or {}
                cached = u.get("cache_read_input_tokens", 0) or 0
                tokens_in = (u.get("input_tokens", 0) or 0) + (u.get("cache_creation_input_tokens", 0) or 0) + cached
                tokens_out = u.get("output_tokens", 0) or 0
                ttft = total if ttft is None else ttft
                self.last_input_tokens = tokens_in
                self.calls.append((ttft, total, tokens_in, tokens_out))
                thinking = (u.get("output_tokens_details") or {}).get("thinking_tokens")
                reply_text = e.get("result") or ""
                self.last_call_id = self.s.record_model_call(
                    provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                    ttft_ms=ttft, total_ms=total, input_tokens=tokens_in, cached_input_tokens=cached,
                    output_tokens=tokens_out, thinking_tokens=thinking or 0,
                    status="error" if e.get("is_error") else "ok", reply_preview=(shown := self.shown(reply_text)), request_id=req_id,
                )
                print(f"{self.name} call {len(self.calls)}: ttft={ttft:.0f} ms total={total:.0f} ms "
                      f"api={api} ms in={tokens_in} (cached {cached}) out={u.get('output_tokens')} thinking={thinking}",
                      flush=True)
                print(f"{self.name} reply {len(self.calls)}: {shown[:160]!r}", flush=True)
                if e.get("is_error"):
                    if e.get("api_error_status") in REFUSED and answering == self.model and self.go_back(reply_text):
                        self.follow_model(p)
                        raise CallStalled("the model was refused")
                    if fault in ("authentication_failed", "oauth_org_not_allowed") or e.get("api_error_status") == 401:
                        self.drop_process(p)  # the next one reads the new sign-in
                        raise agent_out(self.name, "signed_out", reply_text)
                    if fault in ("rate_limit", "billing_error") or resets or e.get("api_error_status") == 429:
                        raise agent_out(self.name, "limit", reply_text, resets)
                    raise RuntimeError(f"claude: {reply_text or e.get('subtype')}")
                self.fallback = answering
                if answering == self.model:
                    self.window = ((e.get("modelUsage") or {}).get(self.resolved_model) or {}).get("contextWindow") or self.window
                return reply_text
        except asyncio.CancelledError:
            if t0 is not None:
                self.s.record_model_call(
                    provider=self.name, model=self.resolved_model or self.model, purpose=purpose,
                    ttft_ms=ttft, total_ms=(time.monotonic() - t0) * 1000,
                    status="interrupted", request_id=req_id,
                )
            if state[0]:
                raise Interrupted(f"{self.name} turn interrupted") from None
            raise
        finally:
            self.aborts.pop(me, None)

    def log_call(self, t0, token_at, done, reply, usage):
        """Record one call of a subclass; `usage` has Codex's field names. token_at is None if nothing streamed."""
        ttft, total = ((token_at or done) - t0) * 1000, (done - t0) * 1000
        self.s.active_ttft_ms = round(ttft)
        tokens_in = usage.get("inputTokens") or 0
        cached = usage.get("cachedInputTokens") or 0
        tokens_out = usage.get("outputTokens") or 0
        thinking = usage.get("reasoningOutputTokens") or 0
        self.last_input_tokens = tokens_in
        self.calls.append((ttft, total, tokens_in, tokens_out))
        req_id = None if self.priming else self.s.active_request_id
        self.last_call_id = self.s.record_model_call(
            provider=self.name, model=self.resolved_model or self.model, purpose=self._inflight_purpose(),
            ttft_ms=ttft, total_ms=total, input_tokens=tokens_in, cached_input_tokens=cached,
            output_tokens=tokens_out, thinking_tokens=thinking, status="ok", reply_preview=(shown := self.shown(reply)), request_id=req_id,
        )
        print(f"{self.name} call {len(self.calls)}: ttft={ttft:.0f} ms total={total:.0f} ms "
              f"in={usage.get('inputTokens')} (cached {usage.get('cachedInputTokens')}) "
              f"out={usage.get('outputTokens')} thinking={usage.get('reasoningOutputTokens')}", flush=True)
        print(f"{self.name} reply {len(self.calls)}: {shown[:160]!r}", flush=True)

    async def settle(self, cmd):
        """Call right after the result of `cmd`."""
        s = self.s
        if SETTLE_MAX_S > 0:
            s.emit_status("waiting", "Waiting for screen to settle…")
        t0, frame0 = time.monotonic(), s.frame
        still = cmd["action"] == "wait"  # causes no change to look for
        while True:
            now = time.monotonic()
            ax, frame = s.activity != s.activity_sent, s.frame is not frame0
            if now - t0 >= SETTLE_MAX_S or (now - t0 >= SETTLE_MIN_S and (still or ax and frame)
                                             and now - s.activity_at >= SETTLE_QUIET_S):
                break
            await asyncio.sleep(0.01)
        ms = (now - t0) * 1000
        self.settles.append(ms)
        print(f"{self.name} settle {len(self.settles)}: {ms:.0f} ms (ax activity {'yes' if ax else 'no'}, "
              f"new frame {'yes' if frame else 'no'})", flush=True)

    def _ax_lines_cached(self):
        s = self.s
        if self._ax_cache and self._ax_cache[0] == (s.ax_version, self.view):
            return self._ax_cache[1], self._ax_cache[2]
        elements = list(s.ax.values())
        rendered = ax_lines(elements, self.view)
        if getattr(self, "text_requested", False) and (text := getattr(s, "window_text", "")):
            rendered += "\nReadable window text:\n" + text
        self._ax_cache = ((s.ax_version, self.view), rendered, len(elements))
        return rendered, len(elements)

    def _crop_rect(self):
        s = self.s
        app = s.ax_app or s.frontmost_app
        win = s.window_title or s.ax_window
        wf = getattr(s, "window_frame", None)
        if should_crop_window(app, win, s.ax, wf, s.screen):
            return tuple(round(float(v)) for v in wf)
        return None

    def _encode_frame_cached(self, frame, crop_rect, long_edge, grid=False, mark=None):
        key = (frame.arrived, crop_rect, long_edge, grid, mark)
        if key in self._frame_cache:
            return self._frame_cache[key]
        encoded = encode_frame(frame, self.s.screen, crop_rect, long_edge, grid, mark, self.webp)
        if len(self._frame_cache) >= 8:
            self._frame_cache.pop(next(iter(self._frame_cache)))
        self._frame_cache[key] = encoded
        return encoded

    def _wants_grid(self, instruction, last=""):
        """Whether the screenshot gets the coordinate grid; prewarm_turn passes no instruction and sees only the window."""
        s = self.s
        return bool(SHARP.search(instruction) or LOCATE.search(instruction) or MISSED.search(last or "") or is_canvas_context(
            s.ax_app or s.frontmost_app, s.ax_window or getattr(s, "window_title", None), s.ax))

    def _long_edge(self, frame, rect):
        """Of the screenshot of the part `rect` of `frame`: long_edge, or LONG_EDGE when that would lose detail no element describes."""
        key = (frame.arrived, rect, self.s.ax_version, self.long_edge)
        if key != self._size[0]:
            img, rect, _ = crop(frame, self.s.screen, rect)
            fine = lost_tiles(img, rect, self.s.ax.values(), self.long_edge) > FINE_TILES
            self._size = key, LONG_EDGE if fine else self.long_edge
        return self._size[1]

    def _picture(self, frame, rect, long_edge, grid=False, mark=None):
        """The screenshot of `frame`, or of its part `rect` when that shows more: (picture in base64, View, cropped)."""
        b64, sx, sy, ox, oy, cropped = self._encode_frame_cached(frame, rect, long_edge, grid, mark)
        return b64, View(ox, oy, sx, sy), cropped

    def watch_picture(self, frame, region):
        """A picture of a watch step, encoded: its region, else the front window, with the grid to read positions."""
        self.watch_view = self.view
        return encode_frame(frame, self.s.screen, region or self._crop_rect(), WATCH_LONG_EDGE, self.view, webp=self.webp)

    def _piece_area(self, rect):
        """[x, y, w, h] in global points of a sharp piece: `rect`, made at least CLOSE_UP large around its middle, as far as
        it lies on the captured display. None when it does not."""
        d, (x, y, w, h) = self.s.screen or {}, rect
        dx, dy, dw, dh = d.get("x") or 0, d.get("y") or 0, d.get("width") or 0, d.get("height") or 0
        x, y, w, h = x + w / 2, y + h / 2, max(w, CLOSE_UP[0]), max(h, CLOSE_UP[1])
        x0, y0, x1, y1 = max(dx, x - w / 2), max(dy, y - h / 2), min(dx + dw, x + w / 2), min(dy + dh, y + h / 2)
        return tuple(map(round, (x0, y0, x1 - x0, y1 - y0))) if min(x1 - x0, y1 - y0) >= 16 else None

    def _pointer_note(self, now):
        """The line about the user's mouse pointer: when they began to speak and `now`, given in global points."""
        def place(p):
            d = next((d for d in self.s.displays or [self.s.screen or {}] if _inside(p, d)), None)
            under = min((e for e in self.s.ax.values() if len(e.get("frame") or []) == 4 and _inside(p, dict(
                zip(("x", "y", "width", "height"), e["frame"])))), key=lambda e: e["frame"][2] * e["frame"][3], default=None)
            out = "at ({},{})".format(*self.view.pixels(p))
            if d and d.get("name"):
                out += f' on display {d.get("id")} {quote(d["name"])}'
            if not _inside(p, self.s.screen or {}):
                return out + ", which the screenshot does not show"
            return out + (f', over {under["id"]} {under.get("role", "")} {quote(under.get("name") or "")}' if under else "")
        spoke = self.asked_pointer
        if spoke and (not now or math.dist(spoke, now) > 3):
            return f"\nMouse pointer: {place(spoke)}, when the user began to speak" + (f"; now {place(now)}." if now else ".")
        return f"\nMouse pointer: now {place(now)}."

    def prewarm_turn(self):
        """Speculatively format AX and encode the latest (optionally cropped) frames during speech."""
        s = self.s
        if self.frames and s.frame is not None and s.frame.image is not None:
            rect = self._crop_rect()
            self._picture(s.frame, rect, self._long_edge(s.frame, rect), self._wants_grid(""))
        if s.ax_version:
            self._ax_lines_cached()

    def _summary_note(self):
        """Compact rolling 5-task action/entity summary, falling back to self.history."""
        rolling = self.s.rolling_summary_text() if hasattr(self.s, "rolling_summary_text") else ""
        if rolling:
            return rolling
        # A task that stopped or failed is not handled; the server offers it as stopped before finishing.
        done = [(i, m) for i, m in self.history if not m.startswith("stopped") and m != "no reply"]
        return "".join(f'\n- "{i}": {m}' for i, m in done[-HISTORY:])

    def turn(self, instruction, last, still=None, page_snapshot=None):
        """The message for the next call; `still` is the screen now at native size, else the latest video frame is."""
        s = self.s
        dead = self.proc is None or (self.proc.done() and (
            self.proc.cancelled() or self.proc.exception() or self.proc.result().returncode is not None))
        unsent = self.unsent is not None and not self.quiet
        if unsent:
            self.handover = self.handover or self.unsent
        if dead or unsent:
            # A new process, or one that never got the last turn, needs the full state before start_call receives this turn.
            self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
        latest, now = still or s.frame, still.pointer if still else None
        meant, mark = None if self.quiet else self.asked_pointer or now, None
        if meant and POINTS_AT.search(instruction) and _inside(meant, s.screen or {}):
            mark = meant
        grid, picture, look, texts = self._wants_grid(instruction, last), None, [], []
        self.view, self.pieces = View(), []
        # After a screenshot step the picture is the whole display.
        rect = None if getattr(s, "whole_screen", False) and not self.quiet else self._crop_rect()
        if self.frames and latest is not None:
            # A request about a named element is rarely about small print, and the larger picture takes longer to read.
            size = self.long_edge if names_element(instruction, s.ax.values()) else self._long_edge(latest, rect)
            picture = self._picture(latest, rect, size, grid, mark)
            self.view, self.cut = picture[1], functools.partial(cut, latest, s.screen, rect, size)
            if self.call_purpose == "plan":
                s.looks_at(rect if picture[2] else None)
        last = self.view.result(last)
        if not self.quiet:
            s.whole_screen = False
            look, self.look = self.look, []
            texts, self.texts = self.texts, []
        app = s.ax_app or s.frontmost_app
        win = s.ax_window or getattr(s, "window_title", None)
        text = f"Instruction: {instruction}\nFrontmost: app {quote(app)}, window {quote(win)}\n"
        if not self.history_note and not self.quiet and hasattr(s, "take_local_summary_note"):
            if local_note := s.take_local_summary_note():
                self.history_note = local_note
        meta = {"kind": {PRIME: "prime", WARM: "warm"}.get(instruction, "turn"), "instruction": instruction, "last": last,
                "app": app, "window": win}
        if not self.quiet:
            text += s.clock_line() + "\n"
            meta["at"] = s.said_at or time.time()
        if self.persist and not self.quiet and hasattr(s, "take_job_notes") and (jobs := s.take_job_notes()):
            text = "".join(f"Done in parallel since your last turn: {quote(i)} ({st}): {said}\n" for i, st, said in jobs) + text
            self.log += [{"kind": "job", "instruction": i, "state": st, "said": said} for i, st, said in jobs]
        if self.stopped_note:
            text = self.stopped_note + "\n" + text
            self.stopped_note = ""
        if self.history_note:
            text = f"Earlier instructions this session, already handled:{self.history_note}\n" + text
            meta["handled"], self.history_note = self.history_note, ""
        if self.handover:
            text = self.handover + "\n\n" + text
        if not self.quiet:
            self.unsent, self.handover = self.handover, ""
        if hasattr(s, "context_vocab"):
            if hint := stt_correct.format_vocab_hint(s.context_vocab()):
                text += f"Context terms: {hint}\n"
        text += "" if self.quiet else "".join(line + "\n" for line in s.take_context())
        self.told_edit = self.pending_edit()
        if edit := self.told_edit:
            text += (f"Text entered in this instruction is still in a focused field: {edit}. "
                     "The edit may be uncommitted. Confirm a safe commit action or report it as uncommitted. "
                     "Do not press Return automatically: it can send a message.\n")
        text += f"Last plan: {last}\n"
        if s.symbolic_hotkeys and s.symbolic_hotkeys != self.sent_hotkeys:
            hotkeys = "; ".join(f'{"+".join(h.get("keys", []))} {h.get("action", "")}' for h in s.symbolic_hotkeys)
            text += f"System hotkeys: {hotkeys}\n"
            self.sent_hotkeys = s.symbolic_hotkeys
        if (s.ax_version, self.view) == self.sent_ax_version:
            text += "Elements: unchanged since your last turn."
        else:
            rendered, count = self._ax_lines_cached()
            text += f"Elements ({count}):\n{rendered}"
            self.sent_ax_version = (s.ax_version, self.view)
        for app_read, window, read in texts:
            if read and read != s.window_text:  # the last one read stands under the elements
                text += f"\nText you read before that, app {quote(app_read)}, window {quote(window)}:\n{read}"
        if not self.quiet and s.job_id == "main":
            text += s.flashes.note(s.ax.values(), self.view, time.monotonic())
        if len(displays := getattr(s, "displays", None) or []) > 1:
            text += "\n" + displays_note(displays, s.screen, self.view)
        if (windows := getattr(s, "windows", None) or []) != self.sent_windows:
            if windows:
                text += "\n" + windows_note(windows)
            self.sent_windows = windows
        if (state := getattr(s, "live", {})).get("on") and s.live_page:  # not one that was only announced
            text += "\n" + live.note(state, getattr(s, "live_log", ""), s.live_page)
        if (drawings := getattr(s, "drawings", None)) is not None:
            text += "\n" + annotate.drawings_note([
                {**d, "frame": self.view.pixels(d["frame"])} if d.get("frame") else d for d in drawings])
        content = [{"type": "text", "text": text}]
        self.turn_meta = meta
        if meant:
            content[0]["text"] += self._pointer_note(now)
        if picture:
            earlier = pick_frames(s.recent, latest, self.shown_seq, 3)[:-1]
            wanted = any(st.get("earlier") for st in look)
            shown = self.between if wanted else earlier if self.frames > 1 else []
            self.between, encoded = earlier, [self._picture(f, rect, size)[0] for f in shown]
            note = "\nA screenshot of the {} now follows. Every position, here and in your reply, is in its pixels{}.".format(
                *("front window", "; what lies outside it is negative or beyond its size") if picture[2] else ("screen", ""))
            note += live.places(picture[1], s.screen, getattr(s, "live_page", None))
            if grid:
                note += (" A faint grid on it marks these pixels, labeled with x along the top edge and y down the left: read "
                         "click, drag and curve points straight off it.")
            if size == LONG_EDGE and picture[1].sx * latest.image.width <= (s.screen or {}).get("width", 0):
                note += " It has every pixel of the screen, so a sharp piece would show nothing more."
            if mark:
                note += " The ring on it is drawn around the user's mouse pointer."
            if encoded:
                note += f" Before it are {len(encoded)} earlier screenshots, oldest first."
            elif wanted:
                note += " No other screen came between your last two turns."
            asked = [self._piece_area(st["region"]) for st in look if "region" in st][-MAX_PIECES:]
            if mark and self.close_up_of != mark:
                self.close_up_of = mark
                asked.append(self._piece_area([*mark, 0, 0]))
            areas = []
            for area in filter(None, asked):
                b64, sx, sy, ox, oy, _ = self._encode_frame_cached(latest, area, LONG_EDGE)
                self.pieces.append(View(ox, oy, sx, sy))
                encoded.append(b64)
                areas.append(f"{len(areas) + 1}: [{','.join(map(str, self.view.pixels(area)))}]")
            if None in asked:
                note += " A part you asked for is not on this display."
            if areas:
                note += (f" Right before it, sharp pieces of it: {', '.join(areas)}{'' if look else ' around the pointer'}. To use a "
                         'place you see in a piece, give its pixels in that piece and add "piece" with its number to the step.')
            content[0]["text"] += note
            content += [image(b64) for b64 in (*encoded, picture[0])]
            self.shown_seq = latest.seq
        if not self.quiet:
            for region, pictures in getattr(s, "watched", ()):
                if pictures:
                    pictures.sort(key=lambda p: p[0])
                    content += [{"type": "text", "text": f"Pictures of your watch step, at ms {', '.join(str(at) for at, _ in pictures)}, "
                                 "with a grid that shows the pixels of " + ("the screenshot:" if self.watch_view == self.view else
                                                                             "your last turn's screenshot, which showed another part:")}] + [
                        image(p[0]) for _, p in pictures]
            s.watched = []
            if clicked := getattr(s, "live_clicked", None):
                content += [{"type": "text", "text": "The last things your loop or page clicked, oldest first, each picture from just before its click, "
                             "which went to the middle:"}] + [
                    image(p) for p in clicked]
                s.live_clicked.clear()
        if not self.quiet and (page_snapshot is not None or "on" in getattr(s, "live", {})):
            content += live.snapshot_content(page_snapshot or {"status": "unavailable"}, getattr(s, "live", {}))
        return content


    def filled(self, step, elements):
        if step.get("again"):
            if not self.s.page_again:
                raise ValueError("no page or loop of yours was stopped")
            return dict(self.s.page_again)
        return live.fill(seen_points(step, self.s.screen), self.s.live_page, self.view, self.s.screen, elements, self.cut,
                         None if self.s.loop_idle else self.s.wishes + self.heard_version)

    def seen_plan(self, parsed):
        if parsed and parsed.get("plan"):
            parsed["plan"] = [self.filled(step, self.s.ax) for step in parsed["plan"]]
        return parsed

    async def parse_or_correct(self, reply, parse):
        for retry in (True, False):
            try:
                return parse(reply)
            except ValueError as e:
                print(f"{self.name} invalid reply: {e}: {self.shown(reply)[:500]!r}", flush=True)
                self.s.telemetry.update_call_status(self.last_call_id, "invalid")
                if not retry or not self.budget_left():
                    if reply.strip() and not re.search(r"[{<]", reply):  # an answer in plain words
                        self.say(reply.strip())
                        return None
                    msg = f"stopped: invalid model reply ({e})"
                    self.s.emit_status("error", msg)
                    self.s.send({"type": "agent.message", "text": msg})
                    return None
                self.s.active_call += 1
                self.s.emit_status("planning", f"Fixing invalid reply (call {self.s.active_call})…")
                prev_purpose, self.call_purpose = self.call_purpose, "correction"
                try:
                    reply = await (await self.start_call([{"type": "text", "text": f"That reply was invalid: {e}. "
                                                           "Reply with exactly one JSON object and nothing else."}]))
                finally:
                    self.call_purpose = prev_purpose

    async def on_text(self, instruction):
        t0 = time.monotonic()
        received = self.s.instructed_at if 0 <= t0 - self.s.instructed_at < 5 else t0
        marks = self.marks = {"received": received, "start": t0}
        self.note, self.remind, self.used = None, None, set()
        self.calls0, log0 = len(self.calls), len(self.log)
        if self.s.active_goal != instruction or not self.s.active_started_at:
            self.s.reset_active(goal=instruction, mode="plan")
        task = self.task = {"mode": "plan", "plans": [], "check_failures": 0, "commands": 0, "noops": 0, "corrections": 0,
                            "deferred": 0}
        try:
            await self.plans(instruction)
        except (Exception, asyncio.CancelledError) as e:  # cancelled: a stop before the turn was sent
            if asyncio.current_task().cancelling():
                raise asyncio.CancelledError from None  # another request takes its place
            if self.s.takeover.is_set():  # whatever broke then, the user only hears of the stop
                self.s.emit_status("takeover", "Stopped: user takeover")
                self.s.send({"type": "agent.message", "text": "stopped: user takeover"})
            elif isinstance(e, Interrupted) or not isinstance(e, RuntimeError):
                raise
            elif isinstance(e, AgentOut):
                await self.s.agent_out(e)
            else:
                self.s.emit_status("error", str(e))
                self.s.send({"type": "error", "message": str(e)})
        finally:
            cancelling = bool(asyncio.current_task().cancelling())
            if self.inflight and not self.inflight.done() and not cancelling:
                # An early-dispatched reply is still being read; count its call before logging.
                await asyncio.wait({self.inflight})
            if not cancelling:
                said = self.said or (self.s.reply or {}).get("text") or (self.s.reply or {}).get("message") or ""
                if self.s.stray or said.strip().rstrip(".").lower() == NO_INSTRUCTION:
                    # Speech that was no request leaves no trace, and nothing to compact.
                    self.log[log0:] = [e for e in self.log[log0:] if e["kind"] == "forgot"]
                else:
                    self.log.append({"kind": "end", "instruction": instruction, "said": said})
                    self.save()
                self.take_copy()
                if self.persist and log0 < len(self.log):
                    if self.compact_task:
                        self.compact_task.cancel()
                    self.compact_task = self.s.spawn(self.compact())
                end = time.monotonic()  # before a print that can block
                task["planner_calls"] = len(self.calls) - self.calls0
                marks["sent"] = first_since(self.s.dispatched, t0)
                self.log_ttfc(marks)
                report_task(self.name, task, t0, end, marks["sent"])
                self.s.active_ttfc_ms = task["first_command_ms"]
                self.s.active_check_failures = max(self.s.active_check_failures, task["check_failures"])
                self.task_log.append(task)

    def log_ttfc(self, m):
        """Stages from the instruction to the first command's answer, in ms from the previous stage."""
        m["answered"] = m["sent"] and first_since(self.s.answered, m["sent"])
        prev, parts = None, []
        for k in ("received", "start", "request", "token", "json", "sent", "answered"):
            at = m.get(k)
            parts.append(f"{k}=-" if at is None else f"{k}=0" if prev is None else f"{k}=+{(at - prev) * 1000:.0f}")
            prev = prev if at is None else at
        print(f"{self.name} ttfc stages ms: {' '.join(parts)}", flush=True)

    def budget_left(self):
        return len(self.calls) - self.calls0 < MAX_CALLS


    async def plans(self, instruction):
        """Each step of a reply goes to the client as a one-step computer.plan as soon as the reply stream
        completes it, while the model is still writing the rest. Dispatch stops at the first step that fails, is
        invalid or would be held; a held step is then sent alone with the hold, and later steps are dropped."""
        s = self.s
        self.text_requested = False
        self._ax_cache = None
        last = "none"
        spoken = bool(self.heard) and instruction == self.heard[-1]
        if not spoken:
            self.heard = [instruction]
        self.voice_running, self.said = spoken, ""
        self.dictating = spoken and time.monotonic() - self.dictated_at <= DICTATION_GAP_S
        self.stopped_note = "\n".join([n for f in ("unfinished_note", "artifact_note") if hasattr(s, f) and (n := getattr(s, f)())]
                                      + [self.dictated + DICTATED] * self.dictating)
        self.acted_steps = 0
        self.doubted = False
        self.ahead, self.taken, self.look_note, self.later_say, self.yielded = None, None, "", None, False
        self.awaits = None  # the elements before a wait for something to come
        self.asked_pointer, self.close_up_of = s.spoke_at(instruction), None
        self.edited_fields = {}
        self.filled_fields = {}  # id: (role, name) of the text fields that steps write in
        self.last_click, self.focus_moved = None, False  # the raw step, and whether steps after it can have moved the focus
        # A typed instruction, or a spoken one in one piece, can replay the plan that completed it before.
        self.shown_words, late = len(self.heard), []  # late: words that joined the task after its last turn began
        self.ran, self.task_key = [], None if spoken and len(self.heard) > 1 or getattr(s, "answers", False) else plan_key(instruction)
        try:
            if self.task_key in self.cache:
                last = await self.replay(self.task_key)
                if last is None:
                    return
            self.planning = True
            await self.plan_loop(spoken, last)
            if not s.takeover.is_set() and not s.parts:
                self.heard, late = self.heard[:self.shown_words], self.heard[self.shown_words:]
        finally:
            self.voice_running = self.planning = False
            if self.dictating:
                self.dictating, self.dictated_at = False, time.monotonic()
                if self.acted_steps:
                    self.dictated = "Seconds ago you typed words the user dictates in pieces; the cursor is after them."
            if not s.stray:
                if spoken and len(self.heard) > 1 and self.history:
                    self.history.pop()  # the same instruction, now longer
                self.history.append((" ".join(self.heard), self.said or "no reply"))
            if len(self.heard) > 1:
                s.active_goal = " ".join(self.heard)  # words added during the last call too, for a request that is run again
            # A finished task never takes the next utterance as more of itself; words only join a running task.
            self.clear_heard()
            if late:
                s.carry_over(late)

    def settle_stopped(self, reply):
        """A reply with "stopped_task" "finished" or "forgotten" ends the server's record of the stopped task, one with
        "stop_waiting" the waits it names, or all."""
        try:
            reply = _reply(reply)
        except ValueError:
            return
        flag, gone = reply.get("stopped_task"), reply.get("stop_waiting")
        if gone and hasattr(self.s, "give_up_waits"):
            self.s.give_up_waits(gone)
        if flag in ("finished", "forgotten") and hasattr(self.s, "drop_unfinished"):
            self.s.drop_unfinished()

    def handled(self, instruction, message):
        """The server ran this instruction without a call; the next planner conversation hears of it."""
        self.heard = []
        self.history.append((instruction, message))

    def say(self, text, points=None, choices=None, agents=None):
        """Ends the task with text. `points` go along for the client to place each beside what it is about, `choices`
        as buttons under a question, `agents` as the list of those that need the user."""
        items, body = [], text
        if self.s.takeover.is_set():
            self.invalidate_completion()
            text, points, choices = "stopped: user takeover", None, None
        else:
            text = self.s.agree(self.remind, text) if self.remind else text
            items = self.s.planner_note(self.note)
            if note := memory.told(items):
                body = "" if text == "done" else text
                text = f"{body}\n{note}".strip()
            items = items + self.s.used_notes(self.used - {i.get("id") for i in items})
        self.note, self.remind, self.used = None, None, set()
        self.said = memory.without_old(text, items)
        phase = "takeover" if text.startswith("stopped: user takeover") else "done"
        self.s.emit_status(phase, text)
        self.s.send({"type": "agent.message", "text": text, **({"points": points} if points else {}),
                     **({"choices": choices} if choices else {}), **({"agents": agents} if agents else {}),
                     **({"memory": items, "body": body} if items else {})})

    def focused_fields(self):
        return {key: el for key, el in self.s.ax.items()
                if el.get("focused") is True and el.get("role") in ("AXTextField", "AXComboBox", "AXSearchField")}

    def pending_edit(self):
        for key, element in self.focused_fields().items():
            text = getattr(self, "edited_fields", {}).get(key, "").strip().casefold()
            value = str(element.get("value") or element.get("name") or "").strip().casefold()
            if text and text in value:
                return key
        return None

    def entered_text(self, step, focused=None):
        if step.get("action") in ("type", "clipboard_paste") and step.get("text"):
            for key in self.focused_fields():
                self.edited_fields[key] = step["text"][-200:]
        elif step.get("action") == "key" and set(step.get("keys", [])) & {"return", "enter"}:
            for key in self.focused_fields() if focused is None else focused:
                self.edited_fields.pop(key, None)

    def looping(self):
        """Whether a loop of Claude's is at work on the screen."""
        return bool(getattr(self.s, "live", {}).get("on") and "loop" in (self.s.live_page or {}) and not self.s.loop_idle)

    def doubt(self, outcome):
        """What speaks against a done reply that Claude has not been told, or None. It is asked once per instruction;
        its next answer goes to the user as it is."""
        if self.doubted or not self.budget_left():
            return None
        try:
            if self.remind:
                self.s.agreed_times(self.remind)
        except ValueError as e:
            return f'"remind" was not carried out: {e}'
        if not self.acted_steps and not self.remind and outcome not in ("observed", "unable"):
            return ('you replied done, but no step ran for this instruction. Carry it out now, or reply done with outcome '
                    '"observed" or "unable" and what the user should know')
        if (edit := self.pending_edit()) and edit != self.told_edit:
            return "you replied done, but text you entered is still in a focused field"
        return None

    def succeed(self, text, spoken_changed=False, points=None, choices=None):
        """Ends the task with text; caches its steps when every one ran and passed its check."""
        if self.pending_edit():
            self.ran = None
        if self.task_key and self.ran and len(self.calls) - self.calls0 == 1 and self.ran[-1].get("check") \
                and not self.task["check_failures"] and not spoken_changed:
            self.cache[self.task_key] = (self.ran, text)
        self.say(text, points, choices)

    def remember(self, step, elements):
        """Adds a step that ran to self.ran, with an element id target turned into role and name."""
        if self.ran is None:
            return
        # Annotations and times fit only this screen, and an artifact is made once.
        if isinstance(step.get("to_target"), str) or time_key(step) or step["action"] in ("annotate", "create_artifact", "open_artifact", "say", "history", "watch", "when", "live"):
            self.ran = None
            return
        t = step.get("target")
        if isinstance(t, str):
            el = elements.get(t) or {}
            if not el or not named_once(t, elements):
                self.ran = None
                return
            step = {**step, "target": {"role": el.get("role"), "name": el["name"]}}
        if not was_said(step, self.task_key or ""):
            self.ran = None
            return
        self.ran.append(step)

    async def replay(self, key):
        """Runs the cached plan for key. Returns None when it completed the task, else the note for the planner."""
        steps, text = self.cache.pop(key)
        plan_id, sent, results, end = await self.s.run_plan(steps, via="replay")
        print(f"{self.name} replayed {len(steps)} cached steps: {end['type']}", flush=True)
        if end["type"] == "plan.completed" and steps[-1].get("check"):
            self.cache[key] = (steps, text)
            self.say(text)
            return None
        self.invalidate_completion()
        if end["type"] == "user.takeover":
            self.say("stopped: user takeover")
            return None
        return "a plan cached from an earlier run of this instruction: " + describe_plan(plan_id, sent, results, end)

    def go_on(self):
        """After a wait: a stop meanwhile, which also clears the words, ends the task here."""
        if self.s.takeover.is_set() or not self.heard:
            raise Interrupted("user takeover")

    async def begin(self, last, spoken, purpose):
        """Starts the call for a turn, and returns it with what that turn showed."""
        s, look = self.s, purpose == "look"
        if s.objection and not s.objection.done():
            s.emit_status("waiting", "Waiting for your correction…")
            await asyncio.wait({s.objection})
        still = await (s.still(look=True) if look or s.no_hands else s.still()) if self.frames else None
        page_snapshot = await s.page_snapshot() if self.frames and not self.quiet and s.live.get("on") else None
        self.go_on()
        at, instruction, version = time.monotonic(), " ".join(self.heard), self.heard_version
        self.shown_words = len(self.heard)
        self.asked_pointer = s.spoke_at(self.heard[-1]) or self.asked_pointer
        s.active_goal = instruction
        if s.active_request_id and (spoken or len(self.heard) > 1):
            s.telemetry.update_request(s.active_request_id, instruction=instruction,
                                       **({"transcript_raw": instruction} if spoken else {}))
        self.heard_event.clear()
        frame, elements = s.frame, dict(s.ax)
        screen = hash((s.ax_window or "", self._ax_lines_cached()[0]))
        queue = asyncio.Queue()
        s.active_call += 1
        if not look:
            s.emit_status("planning", f"Planning next steps (call {s.active_call})…")
            last, self.look_note = last + self.look_note, ""
        # Bound to this call's queue: a cut call still ends later and must not end the next call's reply.
        prev_purpose, self.call_purpose = self.call_purpose, purpose
        # turn() takes them; a repeated call needs them again
        self.taken = notes = self.stopped_note, list(s.context), s.watched, self.look, getattr(s, "whole_screen", False), self.texts
        if last == "none" or self.uploaded < COMPACT_BYTES or self.last_input_tokens >= self.compact_at():
            self.take_copy()
        try:
            task = await self.start_call(self.turn(instruction, last, still, page_snapshot),
                                         lambda kind, obj, q=queue: kind in ("step", "text") and q.put_nowait(obj))
        finally:
            self.call_purpose = prev_purpose
        task.add_done_callback(lambda t, q=queue: q.put_nowait(StopAsyncIteration))
        call = SimpleNamespace(still=still, at=at, version=version, frame=frame, elements=elements, screen=screen,
                               queue=queue, task=task, notes=notes, leading=None, overtaken="", first=None,
                               extra=None, moved=None, view=self.view)
        # extra: a step of the short process that the reply lacks; moved: where the first click went instead of its place
        if self.short and purpose == "plan" and self.led != s.active_request_id and (still or frame):
            self.led, call.queue = s.active_request_id, asyncio.Queue()
            call.leading = s.spawn(short.lead(self, call, queue))
            asyncio.current_task().add_done_callback(lambda _: call.leading.cancel())  # stop ends both
        return call

    def put_back(self, notes):
        """What a turn told the planner and has to be told again."""
        s = self.s
        self.stopped_note, s.context, s.watched, self.look, self.texts = notes[0], notes[1] + s.context, notes[2], notes[3], notes[5]
        s.flashes.untell()

    async def with_looks(self, plan, spoken, version):
        """Runs `plan`, a run_plan with a wait or a check in it, and returns its result. While one goes on, the planner
        looks at it again with a new picture, at once after words that change the plan of `version`. When it has a better
        plan and the step has not passed meanwhile, that takes the place of the rest: self.ahead is the call that writes it."""
        s, run, look, call, step, asked_at = self.s, asyncio.ensure_future(plan), None, None, None, 0
        self.later_say, yields, came, words = None, False, None, False  # words: the look was asked for new words
        try:
            while not run.done():
                await asyncio.wait({run, look} if look else {run}, timeout=LOOK_POLL_S, return_when=asyncio.FIRST_COMPLETED)
                now, at = time.monotonic(), s.at_step
                if (look or call) and (run.done() or at and at[1] is not step):  # the step ended first
                    end = run.result()[3] if run.done() else {}
                    ran_out = end.get("type") in ("plan.check_failed", "plan.step_result") and end.get("id") == step["id"]
                    if ran_out and look:  # nothing happened since the planner was asked, so its answer still fits
                        await asyncio.wait({look})
                        self.ahead = look.result()
                    elif call and (ran_out or end.get("reason") == "replaced"):
                        self.ahead = call
                    elif look and words and run.done() and any(r.get("id") == step["id"] for r in run.result()[2][-1:]):
                        # The wait ended meanwhile and nothing ran after it, so the answer with the new words still fits.
                        while not look.done() and self.changed <= version and not s.takeover.is_set():
                            await asyncio.wait({look}, timeout=LOOK_POLL_S)
                        if look.done() and self.changed <= version and (answer := look.result()) and still_there(answer, s.ax):
                            self.ahead = answer
                        else:
                            await self.drop_look(look)
                    else:
                        await self.drop_look(look)
                    look = call = None
                elif not call and at and self.makes_room(at, now):
                    # The client ignores this once the step has seen its thing; the step then ends by itself.
                    yields = True
                    s.send({"type": "plan.cancel", "plan_id": at[0], "waiting": at[1]["id"]})
                    if look:
                        await self.drop_look(look)
                        look = None
                elif look and look.done() and at:
                    call, look, asked_at = look.result(), None, now
                    if call:
                        s.send({"type": "plan.cancel", "plan_id": at[0], "waiting": step["id"]})
                    elif self.later_say and self.later_say[0] == step["id"]:
                        first = s.watch_origin  # waiting again keeps the first deadline
                        left = {"ms": max(0, int((first["until"] - now) * 1000))} if first else {}
                        s.send({"type": "plan.background", "plan_id": at[0], "id": step["id"], **left})
                elif (not look and not call and not came and at and at[1]["action"] == "wait" and self.awaits is not None
                      and now - max(s.activity_at, at[2]) >= LOADED_STILL_S and (name := new_name(s.ax, self.awaits))):
                    came = at[1]["id"], f'"{name}" came and nothing moved, so this wait of {at[1]["ms"]} ms ended after {(now - at[2]) * 1000:.0f} ms'
                    s.send({"type": "plan.cancel", "plan_id": at[0], "waiting": at[1]["id"]})
                elif not look and not call and not came and at and (at[1]["action"] in ("when", "wait") or at[1].get("check")):
                    step, since = at[1], at[2]
                    if ((self.changed > version or now - max(since, asked_at) >= LOOKS_S[asked_at > since])
                            and look_limit(step) - (now - since) >= LOOK_LEFT_S and len(self.calls) - self.calls0 < MAX_CALLS - 1):
                        words, version = self.changed > version, self.heard_version
                        self.taken = None
                        look = asyncio.ensure_future(self.second_look(at, spoken))
            plan_id, sent, results, end = run.result()
            if came and end.get("reason") == "replaced" and end.get("id") == came[0]:
                results = results + [{"type": "plan.step_result", "id": came[0], "ok": True, "detail": came[1]}]
                end = {"type": "plan.completed", "plan_id": plan_id}
            self.yielded = yields and not self.ahead and end.get("reason") == "replaced"
            return plan_id, sent, results, end
        finally:
            for t in filter(None, (run, look)):
                t.cancel()
            await asyncio.gather(*filter(None, (run, look)), return_exceptions=True)

    def makes_room(self, at, now):
        """Whether the running step only waits, and for long enough, while another request could start."""
        _, step, since, _ = at
        return ((step["action"] in ("when", "wait") or bool(step.get("check"))) and now - since >= YIELD_S
                and look_limit(step) - (now - since) >= LOOK_LEFT_S and bool(self.s.room_for()))

    async def second_look(self, at, spoken):
        """Asks the planner whether the wait or check `at` still fits. Returns the call when its reply is something else
        to do."""
        _, step, since, rest = at
        checked = step["action"] not in ("when", "wait")
        if self.inflight and not self.inflight.done():
            await asyncio.wait({self.inflight})
        does = f"ran, and its check {quote(step['check'])} has not passed after" if checked else "has waited"
        # Only a "when" that ends its plan can go on after its task: steps after it have to follow at once.
        later = ("" if step["action"] != "when" or len(rest) > 1 else ', and when it can take more than about 10 s longer, as an answer of another '
                 'person or program, a progress far from its end or a slow page can, also "say": one sentence for the user of what '
                 'you sent or started and that you will tell them when it is there, not as if it were done. The user is then free, '
                 'and when it comes you are told and do what is left')
        after = "the steps after it follow" if checked else f"the {len(rest) - 1} steps after it follow"
        last = (f'still running, and nothing failed: {step["id"]} ({step_label(step, self.s.ax)}) {does} {time.monotonic() - since:.0f} s '
                f'of at most {look_limit(step):g} s, and goes on while you look at the screen now. If what it waits for can still '
                f'come and this step will notice it, reply {{"keep_waiting":true}}{later}: {after} at once when '
                "it does. If it is already there, also under another name or in other words, or was missed, cannot be noticed this "
                "way, or something else has to be done first, reply as usual with a plan or done: that takes the place of this step "
                "and those after it")
        read = []
        try:
            call = await self.begin(last, spoken, "look")
            while isinstance(obj := await call.queue.get(), tuple):
                read.append(obj)
            read.append(obj)
            if isinstance(obj, dict) and obj.get("action") != step["action"]:
                parse_step(obj, 1, call.elements)
            else:  # only the whole reply tells whether it is something else
                reply = _reply(await call.task)
                keep = reply.get("keep_waiting")
                if keep and step["action"] == "when" and len(rest) == 1 and isinstance(reply.get("say"), str) and reply["say"].strip():
                    self.later_say = (step["id"], reply["say"].strip())
                if not keep and not reply.get("done"):
                    plan = spread(parse_plan(json.dumps(reply), call.elements, self.max_steps, self.view, self.pieces)["plan"])
                    # What a step did must not happen twice while it may still show.
                    keep = [_same(st) for st in plan[:1 if checked else None]] == [_same(st) for st in rest]
                if keep:
                    if self.changed <= call.version:  # the plan is right with those words too
                        self.changed = 0
                    return None
        except (ValueError, OSError, RuntimeError) as e:
            print(f"{self.name} second look without a usable answer: {e}", flush=True)
            if isinstance(e, ValueError):
                self.look_note = f"; it went on while you looked at it again, and your last reply could not be used ({e})"
            elif self.taken:  # it did not reach the planner
                self.put_back(self.taken)
            return None
        while not call.queue.empty():
            read.append(call.queue.get_nowait())
        for obj in read:
            call.queue.put_nowait(obj)
        call.first = next((obj for obj in read if isinstance(obj, dict)), None)
        return call

    async def drop_look(self, look):
        """The wait ended before the planner's answer counted: its result stands, and the answer is not used."""
        if look:
            look.cancel()
            await asyncio.gather(look, return_exceptions=True)
        if not self.taken:  # not asked yet
            return
        self.put_back(self.taken)
        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
        self.stop_reply()
        self.look_note = "; it went on while you looked at it again, so nothing of your last reply ran"

    async def next_step(self, queue, version, peeked):
        """The next step of the streaming reply, or CUT when words heard after `version` make its plan wrong."""
        raw = await self.next_raw(queue, version, peeked)
        if isinstance(raw, dict):
            writes = raw.get("action") in ("type", "clipboard_paste")
            if writes:
                new = {i: (e.get("role"), e.get("name")) for i in raw.get("fields") or [written_in(raw, self.last_click, self.focus_moved, self.s.ax) or raw.get("target")]
                       if isinstance(i, str) and (e := self.s.ax.get(i))}
                for f in [f for i, f in new.items() if i not in self.filled_fields]:  # one that has another id now counts once
                    self.filled_fields.pop(next((i for i, g in self.filled_fields.items() if g == f and i not in self.s.ax), None), None)
                self.filled_fields |= new
            there = {e.get("role") for i, e in self.s.ax.items()
                     if i in self.filled_fields or e.get("name") and (e.get("role"), e["name"]) in self.filled_fields.values()}
            # The only text, in a field of one line, is a search or an address: it does not wait.
            sends = can_send(raw, self.s.ax) and there and ("AXTextArea" in there or len(self.filled_fields) > 1)
            if sends:
                await self.s.heard_out(lambda: self.heard_version > version)
            await self.s.settled()
            if sends and self.heard_version > version:  # it would go out without those words
                return CUT
            if raw.get("action") == "click":
                self.last_click, self.focus_moved = raw, False
            elif raw.get("action") not in ("wait", "when", "screenshot", "scroll") and (raw.get("fields") or not writes or re.search(r"[\t\n]", str(raw.get("text")))):
                self.focus_moved = True
        return CUT if self.changed > version else raw

    async def next_raw(self, queue, version, peeked):
        if self.changed > version:
            return CUT
        if peeked:
            return peeked.pop()
        get, heard = asyncio.ensure_future(queue.get()), asyncio.ensure_future(self.heard_event.wait())
        done, _ = await asyncio.wait({get, heard}, return_when=asyncio.FIRST_COMPLETED)
        heard.cancel()
        if get in done:
            return get.result()
        get.cancel()
        return CUT

    async def plan_loop(self, spoken, last):
        s = self.s
        # How each plan of this instruction went, for a call that starts over in a new process.
        progress = [] if last == "none" else [last]
        stalls, earlier = 0, []  # earlier: the steps of the plans before this one
        observation, rested = None, False  # rested: the client saw the screen settle after the last step
        told_runs = False  # that its loop still runs, since its last plan
        result, asked_again = "", False  # a "finish" not told yet, because more words came
        seen = {}  # going_round's counts
        while self.budget_left():
            if self.persist and (self.last_input_tokens >= self.compact_at() or self.uploaded >= COMPACT_BYTES) \
                    and not self.copy and not (self.compact_task and not self.compact_task.done()):
                self.compact_task = s.spawn(self.compact(during_task=True))
            leads = self.short and self.led != s.active_request_id  # the short process's step would not be held back
            early = observation if observation and rested and not leads and await self.rests(*observation) else None
            if observation is not None:
                if not early and not await self.observe_after(*observation):
                    return self.say("stopped: the connection to the Mac was lost after the last step. "
                                    + self.done_so_far() + 'Say "keep going" once it is back.')
                observation = None
            if self.ahead:
                s.emit_status("planning", "Changing the plan…")
            call, self.ahead = self.ahead or await self.begin(last, spoken, "retry" if stalls else "plan"), None
            if early:
                reply, call.queue = call.queue, asyncio.Queue()
                call.leading = s.spawn(self.held_back(call, reply, early))
                asyncio.current_task().add_done_callback(lambda _, t=call.leading: t.cancel())
            version, frame, elements, screen, queue, task = call.version, call.frame, call.elements, call.screen, call.queue, call.task
            look, looked_at = (call.still or frame, []), call.at
            if self.short:
                names = s.spawn(short.name_parts(self, call, list(s.active_steps)))
                asyncio.current_task().add_done_callback(lambda _, t=names: t.cancel())
            sent, results, ids, end, held, error, n, counted = [], [], [], None, None, None, 0, 0
            first_call, partial_at, before = len(self.calls) == self.calls0, 0, None  # before: the elements just before the last step

            def unsure():
                """says_more for a first plan whose last press has an effect outside the page."""
                return first_call and sent and once and says_more(sent[-1], known, s.ax, [st.get("text") for st in earlier + sent])

            def finishes():
                """Whether the task ends with the plan's "finish", now that the steps so far have run."""
                # The planner sometimes finishes after only opening the app, so such a plan never ends the task.
                # A drawing after an action does not show that the action worked. A plan that only draws does nothing to verify.
                undrawn = [st for st in sent if st["action"] not in DRAWING]
                return (sent and not end and not held and not error and not call.extra and not self.looping()
                        and (first_call or not undrawn or before is not None and shows_result(sent[-1], before, s.ax, [st.get("text") for st in earlier + sent]))
                        and not all(st["action"] in SETUP_STEPS for st in sent)
                        and (not undrawn or undrawn[-1].get("check") or undrawn[-1]["action"] in ("create_artifact", "open_artifact", "move_mic", "live"))
                        and not unchecked_drag(sent) and not self.pending_edit() and not unsure()
                        and self.heard_version == version)

            def is_final(key, fields):
                """Whether the text being written is what the user gets as the final message."""
                if key == "finish":
                    return finishes()
                return fields.get("done") is True and not fields.get("unfinished") and not n and not self.looping() and self.doubt(fields.get("outcome")) is None
            prev_drag = False
            in_finder = (s.ax_app or s.frontmost_app or "").lower() == "finder"
            canvas_app = not in_finder and is_canvas_context(s.ax_app or s.frontmost_app, s.ax_window or getattr(s, "window_title", None), elements)
            # A canvas changes without its AX lines changing, so there only a repeated failure counts.
            screen = screen if elements and not canvas_app else None
            ran_at, once = 0, False  # when the last steps ended, and whether the last press must not be repeated
            timed, peeked = [], []  # steps that go out together; what following_wait took from the queue
            acted_at = None  # when the last step was done, if that was an input without a check
            known = elements  # what was there before the last input

            async def following_wait():
                """The wait that comes next in the reply, if one does."""
                peeked.append(await queue.get())
                try:
                    step = parse_step(peeked[0], n + 1, elements)
                except ValueError:
                    return None
                return step if step["action"] == "wait" and not await for_a_page(step, 1) else None

            async def for_a_page(step, taken=0):
                """Whether nothing but a look follows this wait in the reply: then it is for something to come, not for its
                length. `taken`: how many steps of `peeked` are this one."""
                if step["check"] or step["ms"] > PAGE_WAIT_MS:
                    return False
                if len(peeked) == taken:
                    peeked.insert(0, await queue.get())
                if isinstance(peeked[0], tuple) and peeked[0][0] == "writing":
                    return False
                return not isinstance(peeked[0], dict) or peeked[0].get("action") in ("screenshot", "read_text")

            async def shorten(step):
                """The client waited for the page that the last step opened, so this wait goes on only while the window changes.
                It is then 0 ms long. Any other wait counts from that step, and one for something to come ends in with_looks."""
                now = start = time.monotonic()
                page = await for_a_page(step)
                self.awaits = known if page else None
                if page and results and (results[-1].get("load") or {}).get("state") == "done":
                    while (now := time.monotonic()) - s.activity_at < LOADED_STILL_S and now - start < min(1, step["ms"] / 1000):
                        await asyncio.sleep(0.02)
                    if now - s.activity_at >= LOADED_STILL_S:
                        return {**step, "ms": 0}
                return {**step, "ms": max(1, step["ms"] - round((time.monotonic() - (acted_at or start)) * 1000))}

            async def carry_out(steps):
                """Runs the steps as one plan. False when the task ends or is put aside here."""
                nonlocal sent, results, ids, end, observation, rested, n, before, acted_at, known, ran_at, once
                if s.no_hands and any(st["action"] not in LOCAL_ACTIONS for st in steps):
                    s.needs_hands = True  # it waits for the mouse and keyboard, see ParallelJob
                    return False
                if self.dictating and any(st["action"] not in ("type", "clipboard_paste", "wait", "screenshot") for st in steps):
                    self.dictating, self.dictated_at = False, 0.0  # a request, not more to type
                if not ids:  # what moves half a second after the last step moves by itself
                    earlier = [f for f in s.recent if f.arrived <= looked_at + 0.5]
                    look[1].extend(earlier[-1:] + [f for f in s.recent if f.arrived > looked_at + 0.5])
                s.hide_typed(steps)
                s.show_steps([step_label(st, elements) for st in steps])
                label = step_label(steps[0], elements)
                s.emit_status("waiting" if steps[0]["action"] == "wait" else "acting", label)
                focused, elements_now = self.focused_fields(), dict(s.ax)
                if any(st["action"] not in ("when", "wait", "screenshot", "read_text", *LOCAL_ACTIONS) for st in steps):
                    known = elements_now
                # A wait right after an input counts from it, so it has to reach the client while that settles.
                follow = following_wait if steps[-1]["action"] in TIMED and not steps[-1]["check"] else None
                run = s.run_plan(steps, frame if not ids else None, via="plan", follow=follow)
                waits = follow or any(st["action"] in ("when", "wait") or st["check"] for st in steps)
                plan_id, p_sent, p_results, p_end = await (self.with_looks(run, spoken, version) if waits else run)
                self.awaits, ran_at = None, time.monotonic()
                self.go_on()
                if joined := p_sent[len(steps):]:
                    once = peeked.pop().get("once", once) is True
                    n += 1
                    s.show_steps([step_label(st, elements) for st in joined])
                sent, results, ids = sent + p_sent, results + p_results, ids + [plan_id]
                acted_at = None
                if follow and not joined and p_end["type"] == "plan.completed":
                    acted_at = time.monotonic() - p_results[-1].get("settle_ms", 0) / 1000
                before = elements_now if len(p_sent) == 1 else None  # within a group nothing shows what its last step changed
                self.settles += [r["settle_ms"] for r in p_results if "settle_ms" in r]  # the client settles steps
                if self.yielded:
                    self.acted_steps += carried_out(p_sent, p_results, p_end)
                    labels, i = [step_label(st, elements) for st in p_sent], len(p_results)
                    done = [st["label"] for st in s.active_steps[:-len(p_sent)] if st.get("status") == "done"] + labels[:i]
                    if p_sent[i]["action"] not in ("when", "wait"):
                        done.append(f"{labels[i]} (it ran; its check had not passed yet)")
                    s.put_aside((s.watch_origin or {}).get("task") or " ".join(self.heard), labels[i], done, labels[i + 1:])
                    self.yielded, self.said = False, "put aside while it waited"
                    return False
                if p_end["type"] == "plan.backgrounded":
                    self.acted_steps += carried_out(p_sent, p_results, p_end)
                    if first := s.watch_origin:  # it waits again: the user was told once already
                        s.later[(p_end["plan_id"], p_end["id"])] = first
                        s.emit_status("idle", "")
                        return False
                    s.later[(p_end["plan_id"], p_end["id"])] = {"task": " ".join(self.heard), "until": time.monotonic() + LATER_S}
                    self.say(self.later_say[1] if self.later_say else "I will tell you when it is there.")
                    return False
                self.acted_steps += carried_out(p_sent, p_results, p_end)
                shown = s.active_steps[-len(p_sent):]
                mark_plan(shown, p_results, p_end)
                if p_end["type"] != "plan.completed":
                    self.invalidate_completion()
                    end = p_end
                    if p_end["type"] != "plan.stopped" and p_end.get("reason") != "replaced":  # these are not shown
                        s.emit_status("planning", f"{shown[min(len(p_results), len(shown) - 1)].get('detail')}, retrying…")
                else:
                    for step in p_sent:
                        self.entered_text(step, focused)
                        self.remember(step, elements)
                    # These change nothing: what arrived while one ran is still news of the step before.
                    # An answer has settled when its step ends.
                    if (last_step := p_sent[-1]["action"]) not in ("wait", "screenshot", *DRAWING) and p_sent[-1].get("seen") != "answer":
                        observation = (s.frame, s.ax_version) if last_step not in ("create_artifact", "open_artifact", "read_text", "history", "live") else None
                        rested = self.frames and s.sends_stills and has_settled(p_results[-1]) and not shows_a_page(s.ax, s.ax_app or s.frontmost_app)
                    s.emit_status("acting", f"Done: {shown[-1]['label']}")
                return True

            while (raw := await self.next_step(queue, version, peeked)) is not StopAsyncIteration:
                if isinstance(raw, tuple) and raw[1].get("done") is True and self.heard_version != version:
                    raw = CUT  # an answer that lacks words of the instruction is not told
                if raw is CUT:
                    why = call.overtaken if call.overtaken and self.changed <= version else "the user said more"
                    if call.leading:
                        call.leading.cancel()
                    print(f"{self.name} call cut after {len(sent)} steps: {why}", flush=True)
                    if not self.ahead:  # else the reply being written is the new plan, made with those words
                        # The next turn sends the whole state: the stopped one may be missing in the conversation.
                        self.sent_ax_version, self.sent_hotkeys, self.sent_windows = None, [], []
                        self.stop_reply()
                    break
                if isinstance(raw, tuple) and raw[0] == "writing":  # shown when the steps before it are done
                    if queue.empty() and not (timed or end or held or error):
                        s.show_writing(*raw[1:])
                    continue
                if isinstance(raw, tuple):  # reply text; anything queued behind it is newer text or the end
                    key, fields, text, *points = raw
                    if queue.empty() and time.monotonic() - partial_at >= PARTIAL_S and not s.takeover.is_set() and not fields.get("remind") \
                            and is_final(key, fields) and not NO_INSTRUCTION.startswith(text.strip(" .").lower()):
                        partial_at = time.monotonic()
                        s.send({"type": "agent.message.partial", "text": text, **({"points": points[0]} if points else {})})
                    continue
                if not (isinstance(raw, dict) and raw.get("part")):  # else it belongs to the step before
                    n += 1
                    counted += not time_key(raw)
                if end or held or error:
                    continue
                step_limit = max(self.max_steps, CANVAS_MAX_STEPS) if self.max_steps >= 6 else self.max_steps
                try:
                    if counted > step_limit or n > MAX_TIMES:
                        raise ValueError(f"step {n}: a plan has at most {step_limit} steps")
                    now = None
                    if n > 1 and not timed and any(raw.get(k) in elements and not named_once(raw[k], elements)
                                                   for k in ("target", "to_target") if isinstance(raw.get(k), str)):
                        await asyncio.sleep(ran_at + short.SETTLE_S - time.monotonic())
                        now = s.ax
                    step = self.filled(parse_step(raw, n, elements, now), elements)
                    if "once" in raw or step["action"] not in ("wait", "when"):
                        once = raw.get("once") is True
                    once_enabled(step, timed, elements)
                    grouped = goes_with(step, timed)
                except ValueError as e:
                    error = str(e)
                    continue
                if s.needs_review(step):
                    held = (n, step)
                    continue
                is_draw_drag = step["action"] == "drag" and not step.get("files") and step.get("check") is None and not in_finder
                if is_draw_drag and (prev_drag or canvas_app):
                    step["fast"] = True
                prev_drag = is_draw_drag
                if grouped:
                    timed.append(step)
                    continue
                if timed:
                    steps, timed = spread(timed), []
                    if not await carry_out(steps):
                        return
                    if end:
                        continue
                planned = step.get("ms")
                if step["action"] == "wait" and not step["check"]:
                    step = await shorten(step)
                if not await carry_out(by_field(step)):
                    return
                if planned and step["ms"] == 0 and not end:
                    results[-1]["detail"] = f"the page had loaded and nothing moved, so this wait of {planned} ms ended at once"
            s.drop_writing()
            if timed and raw is not CUT and not end and not await carry_out(spread(timed)):
                return

            def followed():
                return f'; the page had moved since your picture: {sent[0]["id"]} went to {tuple(call.view.pixels(call.moved))}, where the same thing was by then' if call.moved else ""

            def ran():
                """What ran of a reply that was cut off, for a call that may not have it in its conversation."""
                self.task["plans"].append(len(sent))
                self.task["check_failures"] += bool(end and end["type"] == "plan.check_failed")
                label = f"reply streamed as {ids[0]}-{ids[-1]}" if len(ids) > 1 else ids[0]
                steps = ", ".join(step_label(st, elements) for st in sent)
                return f"{describe_plan(label, sent, results, end or {'type': 'plan.completed'})} (steps: {steps}){followed()}"
            if raw is CUT:
                progress += [ran()] if sent else []
                last = (f"so far for this instruction: {'; '.join(progress)}; the rest of your last reply did not run, because "
                        f"{why}" if progress else f"Your last reply was cut short because {why}")
                continue
            try:
                reply = await task
                self.settle_stopped(reply)
                # Steps can come before an agents request: the short one or those of its own plan.
                no_plan = not sent and not held and not end or not held and for_agents(task)
                if no_plan:
                    # Nothing ran: a done reply, an invalid first step, or a reply without JSON.
                    # The whole reply then gets the strict parse and its correction turn.
                    parsed = await self.parse_or_correct(reply, lambda text: self.seen_plan(
                        parse_plan(text, elements, self.max_steps, self.view, self.pieces)))
                self.go_on()
            except CallStalled as e:
                stalls += 1
                if sent:
                    progress.append(ran())
                if stalls > MAX_STALLS:
                    if isinstance(e, ProcessEnded):
                        raise RuntimeError(GAVE_UP) from None
                    raise
                self.put_back(call.notes)
                if not sent:
                    s.whole_screen = call.notes[4]
                self.history_note = self._summary_note()
                last = (f"so far for this instruction: {'; '.join(progress)}. " if progress else "") + \
                    f"Your last reply was cut off ({e}); reply with exactly one JSON object and nothing else."
                s.emit_status("planning", f"Retrying after interrupted reply (call {s.active_call + 1})…")
                continue
            if no_plan:
                if parsed is None:
                    return
                if "agents" in parsed:
                    want, so_far = parsed["agents"], f"{ran()}; " if sent else ""
                    if self.heard_version != version:
                        last = so_far + "the agents request of your last reply was not carried out, because the user said more"
                        continue
                    if s.no_hands and (want == "next" or isinstance(want, dict) and "open" in want):
                        s.needs_hands = True  # it brings another window to the front
                        return
                    self.ran = None
                    last = await s.agents.act(want)
                    if isinstance(last, dict):
                        return self.say(**{**last, "text": f"{parsed['message']} {last['text']}".strip()})
                    last = so_far + last
                    continue
                if parsed.get("done"):
                    changed = self.heard_version != version
                    if (parsed.get("message") or "").strip(" .").lower() == NO_INSTRUCTION and not changed:
                        if not self.acted_steps and len(self.heard) == 1 and s.not_an_instruction():
                            return
                        if self.said or result:  # the task had ended when the last words came
                            return self.said or self.succeed(result, True)
                        if (self.acted_steps or len(self.heard) > 1) and not asked_again:
                            # The last words were not for moonwalk; the task still has to end with its own result.
                            asked_again = True
                            self.heard[1:] = self.heard[1:-1]
                            last = "words that were no instruction were left out. Finish the instruction, or reply done with what happened"
                            continue
                    if parsed.get("unfinished") and spoken and not self.acted_steps:
                        if not changed:
                            return s.wait_for_more(self.heard, parsed["message"])
                        last = "you replied that the words break off; the user said more since"
                        continue
                    if changed:
                        last = "your last reply was not told, because the user said more"
                        continue
                    outcome = parsed.get("outcome")
                    if self.looping():
                        if not told_runs:
                            told_runs = True
                            last = ('you replied done, but your loop still runs. When what the user wanted is reached, end it with {"action":"loop"} '
                                    'and reply done then; else look again with {"action":"watch","ms":4000}')
                            continue
                    if getattr(s, "live", {}).get("on") and "loop" in (s.live_page or {}):
                        s.send({"type": "live.stop"})
                    if doubt := self.doubt(outcome):
                        self.doubted, last = True, doubt
                        continue
                    if outcome == "unable":
                        self.ran = None
                    return self.succeed(parsed["message"] or "done", points=parsed.get("points"), choices=parsed.get("choices"))
                self.ran = None  # not streamed: whole_plan runs it, so it is not cached
                last = await self.whole_plan(parsed["plan"], frame)
                observation, rested = (s.frame, s.ax_version), False
                if last is None:
                    return
                if stuck := self.going_round(seen, screen, look, *self.tried, elements):
                    return self.say(stuck)
                progress.append(last)
                continue
            if sent:
                told_runs = False
                self.task["plans"].append(len(sent))
                self.task["check_failures"] += bool(end and end["type"] == "plan.check_failed")
            finish = None
            try:
                finish = _reply(reply).get("finish")
            except ValueError:
                pass
            blind = unchecked_drag(sent)  # its finish is a guess until the next screenshot
            if isinstance(finish, str) and observation and sent and sent[-1].get("check") and (
                    unsure() == "late" if first_call else before is not None and not finishes()):
                # What the check saw can still be on its way; the next turn would wait for it too.
                if await self.observe_after(*observation):
                    observation = (None, None)  # seen, so the next turn does not wait again
            if finish and isinstance(finish, str) and finishes():  # an empty one tells nothing and is not the end
                return self.succeed(finish)
            result = finish if isinstance(finish, str) and self.heard_version != version else result
            label = f"reply streamed as {ids[0]}-{ids[-1]}" if len(ids) > 1 else (ids[0] if ids else "reply")
            last = describe_plan(label, sent, results, end or {"type": "plan.completed"}) if sent else ""
            if sent and (extra := call.extra):
                f = (elements.get(extra.get("target")) or {}).get("frame") if isinstance(extra.get("target"), str) else None
                at = extra["target"] if f else tuple(call.view.pixels([extra["x"], extra["y"]])) if "x" in extra else ""
                last += (f'; moonwalk did {sent[0]["id"]} by itself before your reply came: '
                         f'{step_label(extra, elements)}{f" ({at})" if at else ""}')
            last += followed() if sent else ""
            if blind and not end:
                last += ("; the drag used raw x,y and nothing checked it: look at the screen now and confirm the pane or "
                         "divider moved, and drag again from the right spot if it did not")
            if sent:
                progress.append(last)
            if error:
                print(f"{self.name} invalid step: {error}", flush=True)
                last += ("; " if last else "") + f"invalid {error}; it and later steps did not run"
            if sent and not end and not held and not error and observation is not None:
                if not sent[-1].get("check") and sent[-1]["action"] in ("click", "key", "shortcut") and "x" not in sent[-1] \
                        and results[-1].get("changed") is not False:
                    last += f'; nothing checked {sent[-1]["id"]} {sent[-1]["action"]}; it was done, so do not do it again to make sure'
                last += "; inspect the new screen state and verify the complete requested result before claiming success"
            self.tried = sent, end or {"type": "plan.completed"}
            earlier += sent
            if held:
                i, step = held
                self.ran = None  # a held step is not replayed
                last = await self.held_step(step, frame, last, n - i)
                observation, rested = (s.frame, s.ax_version), False
                if last is None:
                    return
                if sent:
                    progress.pop()
                progress.append(last)
            if stuck := self.going_round(seen, screen, look, *self.tried, elements):
                return self.say(stuck)
        self.say(f"stopped after {len(self.calls) - self.calls0} model calls, before the task was finished. "
                 + self.done_so_far() + 'Say "keep going" to go on.')

    def going_round(self, seen, screen, look, sent, end, elements):
        """A plain message when the task goes round in circles, else None: STUCK_REPEATS times the same step failing the
        same way, or the same plan on an unchanged screen. Other plans in between do not reset the counts, a changed
        screen does. `look` is the turn for step_showed."""
        def bare(step):
            return json.dumps({k: v for k, v in step.items() if k != "id"}, sort_keys=True)
        if not sent:
            return None
        here = screen, self.heard_version  # after new words the same plan is not a repeat
        if screen is None or here != seen.get("here") or step_showed(seen["look"], look):
            last = seen.get("last")  # a failure that comes again directly counts on any screen
            seen.update(plans={}, failed={last: seen["failed"][last]} if last else {})
        seen.update(here=here, look=look, last=None)
        failed = None
        if end["type"] != "plan.completed" and end.get("reason") != "replaced":
            failed = next((st for st in sent if st.get("id") == end.get("id")), sent[-1])
        if failed and failed["action"] != "when":
            key = seen["last"] = bare(failed), end["type"], end.get("reason")
            n = seen["failed"][key] = seen["failed"].get(key, 0) + 1
            if n >= STUCK_REPEATS:
                label = step_label(failed, elements)
                return (f"stopped before this was finished: {label} failed {n} times ({failure_note(end, label)}), so I did not "
                        "try it again. " + self.done_so_far())
        if any(st["action"] in ("when", "watch") for st in sent):  # waiting repeats on purpose
            if not failed:
                seen["plans"], seen["failed"] = {}, {}
            return None
        key = json.dumps([bare(st) for st in sent])
        n = seen["plans"][key] = seen["plans"].get(key, 0) + 1
        if screen is not None and n >= STUCK_REPEATS and n > self.times_named():
            return (f"stopped before this was finished: the same steps ran {n} times and the screen did not change after "
                    f"{step_label(sent[-1], elements)}. " + self.done_so_far())
        return None

    def times_named(self):
        """The largest number of times the request, or a stopped task it can go on with, asks for: 20 in "press it 20 times"."""
        said = " ".join([*self.heard, *(u["instruction"] for u in getattr(self.s, "unfinished", []))]).lower()
        said = " ".join(fastpath.numbers(re.sub(r"[-,.!?]", " ", said).split()))
        return max((int(a or b) for a, b in TIMES.findall(said)), default=0)

    def done_so_far(self):
        done = [st["label"] for st in self.s.active_steps if st.get("status") == "done"]
        if not done:
            return "Nothing was done yet. "
        return f"Done so far ({len(done)} steps), last: " + ", ".join(done[-3:]) + ". "

    async def held_step(self, step, frame, last, dropped):
        """Send a step the safety policy holds alone with the hold. Returns the text for the next turn, None on takeover."""
        s = self.s
        focused = self.focused_fields()
        for part in by_field(step):
            cmd = {k: v for k, v in part.items() if k not in ("check", "timeout_ms", "at_ms", "at_interval")}
            res = await s.run_command(cmd, frame, via="plan")
            if not res.get("ok"):
                break
        self.task["commands"] += 1
        self.tried = [*self.tried[0], step], {"type": "plan.completed"} if res.get("ok") else {"type": "failed", **res}
        if not res.get("ok"):
            self.invalidate_completion()
        if res.get("reason") == "user_takeover":
            s.emit_status("takeover", "Stopped: user takeover")
            s.send({"type": "agent.message", "text": "stopped: user takeover"})
            return None
        if res.get("ok"):
            self.entered_text(step, focused)
            self.acted_steps += 1
        await self.settle(cmd)
        last += ("; then " if last else "") + describe_result(cmd, res) + " (held for review, sent alone)"
        return last + (f"; steps after it not run: {dropped}" if dropped else "")

    async def whole_plan(self, steps, frame):
        """Run a parsed plan as one computer.plan up to its first held step, then that step alone.
        Returns the text for the next turn, None on takeover."""
        s = self.s
        self.dictating = False
        self.tried = [], None  # the steps that went out and how they ended, for going_round
        steps = spread(steps)
        in_finder = (s.ax_app or s.frontmost_app or "").lower() == "finder"
        if not in_finder:
            draw_idxs = [i for i, st in enumerate(steps)
                         if st["action"] == "drag" and not st.get("files") and st.get("check") is None]
            if len(draw_idxs) >= 2:
                steps = [({**st, "fast": True} if i in draw_idxs else st) for i, st in enumerate(steps)]
        held = next((i for i, st in enumerate(steps) if s.needs_review(st)), len(steps))
        last = ""
        if held:
            s.hide_typed(steps[:held])
            s.show_steps([step_label(st, s.ax) for st in steps[:held]])
            s.emit_status("acting", step_label(steps[0], s.ax))
            plan_id, sent, results, end = await s.run_plan(steps[:held], frame, via="plan")
            self.tried = sent, end
            self.settles += [r["settle_ms"] for r in results if "settle_ms" in r]
            if end["type"] == "user.takeover":
                s.emit_status("takeover", "Stopped: user takeover")
                s.send({"type": "agent.message", "text": "stopped: user takeover"})
                return None
            mark_plan(s.active_steps[-held:], results, end)
            self.task["plans"].append(len(sent))
            self.task["check_failures"] += end["type"] == "plan.check_failed"
            last = describe_plan(plan_id, sent, results, end)
            self.acted_steps += carried_out(sent, results, end)
            if end["type"] != "plan.completed":
                self.invalidate_completion()
                return last
            for step in sent:
                self.entered_text(step)
        if held < len(steps):
            return await self.held_step(steps[held], frame, last, len(steps) - held - 1)
        return last


async def stop_process(proc):
    """Ends a CLI process started by launch(), waiting for it to start first if it has not yet."""
    try:
        p = await proc
    except (Exception, asyncio.CancelledError):  # it never started: launch() raised or was cancelled
        return
    if p.returncode is None:
        p.stopped = True
        p.terminate()
        await p.wait()


# Words whose meaning depends on the screen or the last task: "click on it" twice can mean two different things.
DEICTIC = frozenset("pointer cursor mouse it this that these those there here them him her again same one above below next previous back".split())


CUT = object()  # next_step: the reply in flight was cut short


def plan_key(instruction):
    """Cache key for a completed plan, or None when the instruction refers to context and must not be replayed."""
    words = split_words(instruction)
    return None if DEICTIC.intersection(words) else " ".join(words)


def split_words(text):
    return [w for w in (w.strip(".,:;!?\"'()") for w in text.lower().split()) if w]


def was_said(step, key):
    """Whether the request `key` names all that step does. "Click To" does; "keep going" means something else
    each time."""
    t = step.get("target")
    does = [t.get("name") if isinstance(t, dict) else None, step.get("app"), step.get("text"), step.get("name"),
            *step.get("keys", [])]
    words = set(split_words(" ".join(str(d) for d in does if d)))
    return bool(words) and words <= set(key.split())

