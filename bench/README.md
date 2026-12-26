# bench

Live drivers for the claude-cli planner against TextEdit and Calculator. They run the real client with `--live --allow-apps TextEdit,Calculator`, so only run them when nobody is using the Mac.

```
bench/build.sh                                   # probes into $MOONWALK_BENCH_DIR (default /tmp/mw)
ROUND=r1 BUDGET=40 bench/compare.sh T1-single:TextEdit:single:10 T2-change:Calculator:change:15
ROUND=v1 bench/voice.sh T1-a:TextEdit:12 T2-a:Calculator:14   # needs $W/voice/T1.wav and T2.wav (say, 48 kHz mono)
```

`compare.sh` modes: `single`, `plan`, `change`, `screenshot`. `voice.sh` runs with `MOONWALK_STT=1` and speaks the WAV into the session through `inject_speech.py`; `timeline.py` merges the injector and server logs. `DRY=1` runs either driver with a dry-run client and a fake `claude` from `$W/fakebin`.

The probes: `wins` lists on-screen windows, `hit` prints the app under a point and the frontmost app, `readback` prints TextEdit's focused text and fonts or Calculator's display, `alldocs` lists TextEdit documents, `closedoc TITLE BUTTON` closes one and presses BUTTON in its save sheet (the drivers only use it on their own unsaved test documents, with Delete).

`suite.sh typed|voice [MOONWALK_ env...]` runs the tasks in `suite.tsv` in one session: TextEdit tasks start from a fresh document whose text is set through AX (`settext`), and each task passes or fails from its AX readback (`suite_check.py`). A task whose check has `env` depends on the state of the app and fails as `FAIL-ENV`: `calc_sign` needs the Change Sign button on screen. `ONLY=regex` runs only the task ids that match. Speech files are `$W/voice/suite/<id>.wav`. Example: `ROUND=r1 bench/suite.sh typed MOONWALK_CLAUDE_MAX_CALLS=6`.

No driver passes `--mic`, so the client opens no audio input; `voice.sh` and `suite.sh voice` only hear the injected WAV. Every driver stops the run if the client's startup log or CoreAudio (`micuse PID`) says otherwise. `MOONWALK_CLAUDE_MODEL` picks the planner model (default `sonnet`).

`SUITE=apps bench/suite.sh typed|voice ...` runs `apps.tsv`: three tasks each in Safari, Finder and Notes. The client runs with `--test-scope $W`, so it acts only on pages in `$W/safari-test`, files in `$W/finder-test` and notes it created; the planner gets no screenshots and only the elements the scope allows. Test notes go to the local "On My Mac" folder and are removed by id afterwards. `guard_probe.py` sends commands to a dry-run client and prints which ones the guards refuse on the real screen.

`SUITE=general bench/suite.sh typed|voice ...` runs `general.tsv`: 22 everyday tasks across Chrome (separate profile), Mail (drafts only, never sent), Finder, Notes, System Settings (read-only), TextEdit, 5 multi-app flows, and 3 Chrome canvas tasks, under `--test-scope $W/general` (`general_fixture.py`, `chrome`, `test_general_check.py`). Generate voice clips first with `python3 bench/general_fixture.py /tmp/mw voices`. Run the AX tasks without screenshots (`SHOTS=0`, default) and the 3 canvas tasks with screenshots (`SHOTS=1 ONLY=^cv_`). Skip Mail tasks with `SKIP='^(mail_draft|mx_notes_mail|cv_)'` on machines without a configured Mail account (draft deletion on unconfigured Mail leaves a stale index).

`SUITE=unseen bench/suite.sh typed` runs `unseen.tsv`: 30 tasks in apps the other suites never used (Calendar, Reminders, Preview, Maps, the suite's own VS Code), reading and answering into a TextEdit document, pointing with annotations, work across apps, vague or wrong requests and pages with little accessibility data. It runs with 1 screenshot per turn, as the app does, through `serve.py`, which logs each `overlay.annotate` so `points=` can compare the shapes with the control's AX frame. Test events and reminders have "moonwalk test" in their titles and are deleted afterwards (Reminders keeps them in Recently Deleted). `bench/lock.sh CMD` runs a driver holding `$W/screen.lock` after 60 s without user input.

`MOONWALK_MODEL=codex-cli bench/suite.sh ...` runs the suite on another provider (any id from `server/providers.py`).

`planner.py [rounds]` compares providers without touching the Mac: `cd server && MOONWALK_MODEL=codex-cli uv run python ../bench/planner.py 2` sends 8 instructions per round, each with an AX snapshot and a screenshot drawn from it (`render_ax.swift`), to one warm session and prints first token, first command and how many first actions were right.

## Voice models

`cd server && uv run python ../bench/stt_models.py [MODEL ...]` compares the models in `server/voice_models.py` on generated speech: 8 commands each in a US and an Indian English voice, 4 in Hindi and 4 in Hinglish. `--endpoint` plays 20 English commands through `stt.py` in real time, `--commands` checks spoken stop phrases, yes/no answers and site names. Measured on an M4 Pro with other work running, 5 decodes per clip:

| Model | Decode ms p50 / p95 | WER US / Indian English | WER Hindi / Hinglish | Final after endpoint ms p50, without / with early decode |
|---|---|---|---|---|
| Cohere Transcribe 2 Nano (default) | 33 / 39 | 0% / 4% | 82% / 35% | 47 / 0.2 |
| Parakeet TDT v2 | 47 / 87 | 0% / 0% | 53% / 39% | 59 / 0.2 |
| Parakeet TDT v3 | 48 / 110 | 0% / 2% | 65% / 48% | 59 / 0.2 |
| Moonshine Streaming Small | 44 / 77 | 4% / 12% | 88% / 78% | 67 / 0.4 |
| Qwen3 ASR 0.6B | 114 / 239 | 12% / 10% | 12% / 9% | 105 / 0.2 |
| Whisper Large v3 Turbo | 773 / 868 | 0% / 0% | 35% / 22% | 1141 / 1011 |
| Parakeet TDT v2 on MLX (before) | 39 / 45 | 0% / 0% | 53% / 39% | not measured |

The endpoint comes 378 ms (median, 426 max) after the last sound for every model. Most of Qwen3's English errors are joined words ("OpenTextEdit"), and Cohere's Indian English error is "moon walk". The Hindi and Hinglish sets have 17 and 23 words, so one word is 4 to 6 points. Nemotron 3.5 ASR was also tried: 6% on Hindi, but it writes Indian English in Devanagari.

`stt_lang.py` asks which language setup writes the user's languages (English and Hindi by default, `MOONWALK_LANGUAGES` or `voice_models.py languages`) as spoken: 24 English sentences in two US and two Indian voices, 12 Hindi, 16 mixed (as Devanagari with English words, and romanized), 17 short words, each clean and with other languages spoken, music or room noise 10 dB below, plus 10 clips of noise or other people alone. WER, clean / speech / music / room; "other script" counts texts with letters outside Latin and Devanagari or accented Latin, of 628:

| Setup | US English | Indian English | Short English | Hindi | Mixed | Other script | Alone written | Decode ms p50 / p95 |
|---|---|---|---|---|---|---|---|---|
| Cohere, language guessed (before) | 2 / 15 / 1 / 5% | 16 / 17 / 16 / 17% | 0 / 80 / 0 / 10% | 79 / 85 / 73 / 85% | 50 / 55 / 50 / 55% | 33 | 6 of 10, all other script | 30 / 47 |
| Cohere, first user language fixed (now) | 2 / 16 / 1 / 5% | 16 / 17 / 16 / 17% | 0 / 120 / 0 / 10% | 75 / 94 / 79 / 85% | 49 / 56 / 49 / 55% | 1 | 6 of 10, all other script | 29 / 38 |
| Qwen3, language guessed | 1 / 47 / 1 / 8% | 16 / 17 / 16 / 16% | 10 / 100 / 10 / 30% | 4 / 62 / 4 / 33% | 5 / 45 / 13 / 23% | 76 | 6 of 10, all other script | 113 / 256 |
| Qwen3, again in English when another language is heard (now) | 1 / 22 / 1 / 8% | 16 / 16 / 16 / 16% | 0 / 10 / 0 / 10% | 4 / 52 / 4 / 42% | 5 / 41 / 12 / 19% | 0 | 6 of 10, none | 94 / 170 |

Cohere's file as Q8_0 (528 MB, before), Q5_K_M (386 MB, now) and Q4_K_M (335 MB) on these 628 clips with English as the user's language: 85, 79 and 85 of 2,392 English words wrong, 591, 582 and 576 of 3,240 in all sets, 26 ms each (median). Q4_K_M has 3 words wrong in clean Indian English, the others 1.

Short Hindi words are often heard as other languages. A clip up to 1.5 s that is in none of the user's languages is therefore read in both. Texts right, before / after, clean and with room noise 10 dB below, in Lekha and three Piper voices: 10 Hindi stops 47 / 64% and 32 / 52%, 18 other short words 31 / 49% and 17 / 40%. Short English words, names and 320 recorded words (Speech Commands): as before when both readings count, and 3 to 8% have the English one second. At real speed the final comes 44 ms later (median of 10 such clips). "रुको" alone stays poor. Cohere has no Hindi and does not change. Asked to write another language's speech in English, Qwen3 translates it ("Tomorrow we go to the beach with my cousins."), so those finals are marked doubtful. With the early decode the final is ready 0.3 / 0.5 ms (p50 / p95) after the endpoint with Cohere and 0.2 / 37 ms with Qwen3. Fixing Hindi made Qwen3 write English in Devanagari; dropping texts in other languages lost 3 of 10 short English words.

## How requests end

`python bench/endings.py run OUT A=SERVERDIR B=SERVERDIR 1,2,3` compares how two server trees end 63 made-up requests: ones that can be done, ones that cannot, ones that stop at a robot check or sign-in, ones after which a download, a recording or a timer goes on, and ones that rule out a way. It makes real Claude calls; `check OUT` tests the made-up apps without them.

`python bench/parts.py run OUT A=SERVERDIR B=SERVERDIR 1,2,3` compares how two server trees answer speech with pauses: descriptions said in parts, short requests, finished statements and talk in the room. It makes real Claude calls. `PARTS_WAIT_LOAD=999` runs it on a busy Mac; those rows count for the answers, not for the times.

## Voice ID

Measured through the server's own speech detector and `voice_id.py`, after a set-up of three sentences. Recordings: 109 people of VCTK with two microphones each. The laptop, the headset, 3 m distance and quiet speech are simulated.

| | Before moonwalk knows the user's usual score | After |
|---|---|---|
| User refused, over 1.2 s of speech | 3 of about 7,645 | 7 of 6,720 |
| Others ignored, over 2 s of speech | 74.5% | 260,556 of 284,472 (91.6%) |

- User refused, by condition: same microphone 0 of 448, another microphone 0 of 780, laptop 0 of 386, headset 2 of 379, 3 m away 0 of 383, quiet 1 of 375, 25% faster 0 of 328, music at 10 / 5 / 0 dB 0 of 1,202, room noise 0 of 382, a video at 10 / 5 / 0 dB 1 of 431 / 1 of 431 / 2 of 432, a video before or after the user 0 of 763.
- The user's 0.7 to 1.0 s directly after a video, without a pause: heard in 287 of 289 clips at a limit of 0.38, 240 without the test for a changed voice.
- Others ignored for the 103 users with five learnt scores: 92.7%; 14 of them are under 90%, the worst has 86%.
- Simulated whisper: 31 of 148 refused at the strictest limit, 1 at the lowest. Simulated cold: 3 and 0. The first words after a click on the microphone are never refused, and they lower the limit.
- Time added at the end of a sentence, in the running server at load 11 to 18: median 0.4 ms, at most 3.8 ms, over 23 pairs of 3 speakers. The same clip twice without Voice ID differs by up to 68 ms.
- A text never waits more than 8 ms for its score. At load 20 to 40, 8 of 24 scores in the running server came later. A late score of another voice takes the request back if its first step has not run. With every score late on purpose and 2 s of planning, 6 of 24 clips of others started a task, 24 of 24 without this; what is left is too short to judge or not sure. No clip of the 2 users was refused.
- Memory while the switch is on: about 100 MB.
- Not measured: Apple's voice processing.

## Speech heard during a task

`cd server && uv run python ../bench/judge.py [--agent ID] [--model M] [--runs N] [--cases N] [--set open|held|new] [--jobs N]` asks `server/judge.py` about the cases in `judge_cases.py`; `heard_clips.py` plays 47 generated clips through the recogniser and the judge. Both make real calls. One run of the 44 open cases, one call at a time:

| Model | Right | Missed stops | Wrongly ignored | Wrongly stopped or changed | Median / slowest ms |
|---|---|---|---|---|---|
| `sonnet` (default) | 44 | 0 | 0 | 0 | 973 / 1568 |
| `haiku` | 34 | 0 | 1 | 2 | 898 / 1420 |

`app.sh` is the smoke test of `client/dist/moonwalk.app`, dry-run with the scripted model: start, text field, confirmation, Escape, a killed server, a killed app. It takes `$W/screen.lock` and waits for 60 s without user input.

`live_windows.py` checks the two-display requests against the running `moonwalk.app`: what is open on each display, and "Open another Chrome window on my laptop display" with a pointer nudge, a scroll and a key press, stopped with Escape and resumed, or with a click in its own Scratch window, each 3 times, with step times from the client log. Its input comes from `poke`, marked so `inputwatch` can tell it from the user's; it takes `/tmp/mw/screen.lock`, starts after 5 minutes without user input, stops when the user is back, and closes only the Chrome windows it opened. `--dry` checks the setup without input, `--replay LOG` prints the requests in a client log.

`shift.py` serves a page that moves down after `?after=MS` milliseconds and has a frame of another site with a "Click Here" picture. It prints whether a click landed on the target, the frame or the page.

`caps.py` (run from `server/` with `uv run python ../bench/caps.py`) checks the capabilities live in Chrome (its own instance and profile), Safari and Finder with its own page (`caps.html`) and files in `/tmp/mw/caps`. A task passes on what the page or the file system saw. `--said` types instructions to the claude-cli planner instead; `-k` filters tasks, `-n` repeats them. It takes `/tmp/mw/screen.lock`, starts after 60 s without user input and repeats a task the user interrupted.
