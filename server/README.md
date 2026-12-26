# server

Python server for `../protocol.md`: WebRTC signaling on `POST http://127.0.0.1:8765/session`, receives the `screen` and `mic` tracks and the `events` channel, and sends `computer.commands` from a model adapter.

```
uv sync
uv run python server.py              # the provider chosen in the UI, or the first signed-in CLI
MOONWALK_MODEL=scripted uv run python server.py   # fixed test steps, no model
MOONWALK_MODEL=claude-cli uv run python server.py
MOONWALK_MODEL=codex-cli uv run python server.py
uv run pytest -s                     # tests; the end-to-end test prints latency p50/p95
MOONWALK_REAL_CLAUDE=1 uv run pytest -s test_plan.py         # at most 10 real CLI calls
MOONWALK_REAL_KEYCHAIN=1 uv run pytest test_api.py            # also saves and deletes one test item in the Keychain
MOONWALK_STT=1 uv run pytest -s test_stt.py                   # stt.py on say audio over WebRTC: latency, WER, spoken yes and stop
```

Environment:
- `MOONWALK_MODEL`: `auto` (default, see Choosing a provider), `scripted`, or a provider id: `claude-cli`, `codex-cli`, `openrouter`, `openai`, `anthropic`, `gemini`, `opencode-go`, `openai-compatible`.
- `MOONWALK_SAFETY_HOLD_S`: hold time for risky commands, default `3`.
- `MOONWALK_SAFETY_DEFAULT`: `allow` (default) or `deny` after the hold.
- `MOONWALK_PORT`: default `8765`. `MOONWALK_TOKEN`: required in the `X-Moonwalk-Token` header of every request. A server started without one makes a random one and prints it; start the client with the same variable.
- `MOONWALK_HOME`: the folder for everything the server keeps: conversation, memory, telemetry, artifacts, approvals, chosen provider, models. The app passes `~/Library/Application Support/moonwalk`. Without it the server uses a new temporary folder, so a test server never touches the user's data.
- `MOONWALK_PLUGINS`: the folder of the plug-ins that tell of the user's agents in other products (`plugins/README.md`); the app sets it, but comes with no plug-ins for now. With it the plug-ins in `plugins` in `MOONWALK_HOME` run too. Without it none runs.
- `MOONWALK_EXIT_WITH_STDIN`: `1` ends the server when its stdin closes, so it does not outlive the app.
- `MOONWALK_CONVERSATION`: where the claude CLI planner saves its conversation, default `conversation.json` in `MOONWALK_HOME`. The CLI keeps the conversation itself in `~/.claude/projects/` under the working directory `MOONWALK_CLAUDE_CWD`, default `claude` in `MOONWALK_HOME`. "Clear my history" starts a new one.
- `MOONWALK_WARM_S`: while screen frames arrive, a short turn renews the prompt cache after this many idle seconds, default `3000`.
- `MOONWALK_CLAUDE_MODEL`: `--model` for the claude CLI, over the saved choice; `sonnet` without either.
- `MOONWALK_CLAUDE_FRAMES`: screenshots per claude CLI call, `0`, `1` (default) or `3`: the latest frame, and with `3` up to 2 earlier frames received since the previous call.
- `MOONWALK_CLAUDE_EFFORT`: `off` (default, thinking disabled) or `low`, `medium`, `high`, `xhigh`, `max`, passed as `--effort` with thinking enabled.
- `MOONWALK_PLAN_MAX_STEPS`: most steps per plan, default `6`.
- `MOONWALK_STT`: `1` transcribes microphone audio and sends `transcript.partial` and `transcript.final`. Final transcripts drive the planner. The events channel accepts 16 kHz mono Int16 little-endian PCM. WebRTC audio tracks also work.
- `MOONWALK_STT_MODEL`: voice model id, over the saved choice. `uv run python voice_models.py` lists the models and `voice_models.py use qwen3-asr` downloads one and saves it as the choice. Models live in `Models` in `MOONWALK_HOME`, are also read from the app's folder, and must match the SHA-256 in `voice_models.py`. When Hindi is among the user's languages and the model does not know it, as the default `cohere-2-nano`, Qwen3 ASR is loaded beside it and its text counts where it names Hindi.
- `MOONWALK_STT_MIN_DBFS`: utterances quieter than this are dropped before decoding (default `-55`, which only removes near silence). Each final is logged with its level (`stt: final at -15.3 dBFS`).
- `MOONWALK_STT_HANGOVER_S`: silence that ends an utterance (default `0.32`).
- `MOONWALK_JUDGE`: `1` (default) asks the chosen agent (`judge.py`; with Claude a small process of its own, model `MOONWALK_JUDGE_MODEL`, default `sonnet`; else a second planner with the chosen model) about speech heard while a task runs: is it meant for moonwalk, and should the task stop, change, be replaced, be followed by something, or go on. The task keeps acting meanwhile. Words that could mean "stop" hold the next step for up to 3 s, or until the answer when they begin with it. When no answer comes, those take the place of the task; else it goes on. Speech that is not for moonwalk is only written to telemetry (`heard_no`). Talk-key speech and the first request after the mic is turned on always count as meant for moonwalk.
- With `MOONWALK_JUDGE=0` a spoken instruction may come in pieces: a final transcript heard while the voice task runs, or within 5 s of the previous one, joins the same instruction instead of replacing it, and the planner acts on each piece as it arrives, correcting earlier steps when later words change them.
- Voice ID (`voice_id.py`, no variable): after a set-up in the app, speech without the talk key counts only in the user's voice, except "stop". `voice-id.json` in `MOONWALK_HOME` (`0600`) holds a vector of the voice and its last scores, no sound. The model (CAM++, 28 MB) is downloaded at the set-up and loaded only while the switch is on. Speech under 1.2 s, or over music or other voices, is never refused. Telemetry keeps what was refused as `other_voice`, with its score. bench/README.md has the measurements.
- `MOONWALK_PRIME`: `1` (default) sends one turn with the current screen before the first instruction.
- `MOONWALK_TEST_JOIN`: `1` (with `MOONWALK_STT=1`) lets `bench/inject_speech.py SESSION_ID file.wav` join a running session as its speech source, for voice tests without a microphone. Only that track is transcribed; the client's microphone is refused. The session then logs `voice partial|final|call|command t=<wall clock>` lines, and the injector logs `voice speech_start|speech_end`.
- `MOONWALK_CODEX_MODEL`: codex-cli model, over the saved choice; `gpt-6.2-sol` without either, or the first model of the catalog if it is not listed.
- `MOONWALK_CODEX_EFFORT`: codex-cli reasoning effort, default `low`. `gpt-6-luna` and `gpt-5.6-luna` also accept `none`.
- `MOONWALK_CODEX_TIER`: codex-cli service tier, default `ultrafast` for a model whose catalog entry has it, else `priority`.
- `MOONWALK_DIRECTED`: `1` (default) runs an instruction that names everything it needs without a planner call (`directed.py`): open an app, click a control by its exact name (optionally "in <app>"), find on page, zoom, scroll, tabs, reload, back, save, undo, copy, in English or Spanish. Anything it does not fully understand, or a control that is missing, covered or not unique, goes to the planner with what was already done. A save or close the user asked for in these words is not held for review; clicks on risky names still are.
- `MOONWALK_MEMORY`: path of the SQLite file with notes and instruction history, default `memory.db` in `MOONWALK_HOME`, `off` for none. "Remember that ...", "forget ...", "what do you remember", "clear my history" and "reopen the last task" work by voice or text. The notes go to the planner with each instruction, at most 40. Text that looks like a password, key or card number is not stored.
- `MOONWALK_TELEMETRY`: path of the local SQLite telemetry database (`requests`, `model_calls`, `actions`, `transcripts`), default `telemetry.db` in `MOONWALK_HOME` (`0700` dir, `0600` file, WAL + `secure_delete`). Secrets are redacted before persisting. Queried by the Mac app via `/telemetry/summary`, `/telemetry/requests`, `/telemetry/requests/{id}`, `/telemetry/actions`, `/telemetry/transcripts`, `/telemetry/export`, and `DELETE /telemetry`.
- `MOONWALK_CLAUDE_MAX_CALLS`: planner calls per instruction, correction turns included, default `400`. A task also ends when the same step fails the same way, or the same plan runs on an unchanged screen, 3 times, also with other plans in between. The second limit is higher when the request names a number of times, and does not apply to plans that wait with `when` or `watch`.

The scripted model answers each `input.text.append` with move, click, type the text, press return at the screen centre, stopping on a failed result or a nack other than `dry_run`. Commands whose typed text mentions send, submit, delete, remove, purchase, buy, pay or checkout, and cmd/command/ctrl/control with return, enter, delete, backspace or forwarddelete, and cmd with s, w or q, are held for review; `user.takeover` during a hold denies the command. At session end the server prints p50/p95 of the time from the frame the model acted on arriving to the command being sent, excluding held commands.

`claude-cli` uses one persistent `claude -p` process with its own login, no tools, and thinking disabled. Each turn includes the instruction, screen state, and previous plan result. Replies contain checked plans or a done message. A bad reply gets one correction turn. Each call records timing and token use.

`codex-cli` sends the same turns, with the same prompts and parsing, to one ephemeral, read-only `codex app-server` thread (JSON-RPC over stdio) on the Codex CLI's ChatGPT login. Codex's tools, plugins, MCP servers, skills, hooks, telemetry and extra instructions are off, and a copy of its model catalog turns off code mode, in which the models call a JavaScript tool instead of replying. The reply is the turn's first agent message; a turn that would go on after it, or that calls a tool, is interrupted. A turn with no token after 8 s is sent again. If app-server does not start, each call runs `codex exec`, which is slower and keeps no session.

`openrouter`, `openai`, `anthropic`, `gemini`, `opencode-go` and `openai-compatible` stream replies over HTTP with an API key from the Keychain (`api.py`). Their models are the ones the service lists, newest first where it gives dates, without those it says take no pictures. A service goes into use when one of its models is chosen.

A new instruction or takeover interrupts the active call. The claude CLI planner keeps one conversation: it continues after a stop or idle time, is resumed after a crash or restart, and is compacted in the background after each task (old screens dropped, the requests, replies and results kept), switched to only when nothing is running.

### Choosing a provider

With `MOONWALK_MODEL` unset the server uses the provider chosen in the UI, or the first signed-in CLI of Claude and Codex. With none of them it starts anyway (current id `null`) and answers instructions with a message to choose one. The UI calls (see `providers.py`):

```
curl 127.0.0.1:8765/providers                     # every provider, whether it can be used, and the current one
curl 127.0.0.1:8765/providers/codex-cli/models    # {"models":[{"id","name","description",...}],"current":id,"problem":""}
curl -X POST 127.0.0.1:8765/providers/select -d '{"id":"codex-cli","model":"gpt-6.2-sol"}'   # open sessions switch too
curl -X PUT 127.0.0.1:8765/providers/openrouter/key -d @-   # {"key":"..."} on stdin; checked with the service, then saved
curl -X PUT 127.0.0.1:8765/providers/openai-compatible/key -d '{"base_url":"http://127.0.0.1:1234/v1"}'
curl -X DELETE 127.0.0.1:8765/providers/openrouter/key
```

Ollama (port 11434), LM Studio (1234) and llama-server (8080 or 9931) are found by themselves when they run (`local.py`), with their models and without a key. A model needs a context of 16384 tokens or more. Ollama and LM Studio are asked for 32768, llama-server keeps what it was started with (`-c`).

When an agent is missing, signed out or at its limit, the user gets one sentence and the offer of another ready agent. It goes on with the request and with what waited behind it.

The server refuses requests from web pages.

Each call returns a plan or done. The server rejects a plan with an invalid action or check, an unknown element id, or a later step whose id has no unique name (ids after the first step are sent as role and name, since the client renumbers them when the window changes); a rejected plan gets one correction turn. A plan runs up to its first step the safety policy would hold, which is then sent alone as `computer.commands` with the hold, and the steps after it are dropped. A `plan.check_failed` or nack goes back to the planner with the failed check and observed state; `user.takeover` sends `plan.cancel` and stops. Every instruction logs a `claude-cli task:` line with planner calls, plans, steps per plan, check failures, single commands, noops, time from instruction to first command sent, and wall time.

Replies are parsed while they stream. Each step is sent as its own one-step `computer.plan` as soon as it is complete, and the next step after the previous one's plan ends, so the model writes later steps while earlier ones run; the first invalid, held or failing step stops dispatch. Prose before the object is skipped: the object is the first one that starts a line.
