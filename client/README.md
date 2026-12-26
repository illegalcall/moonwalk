# moonwalk client

macOS client for [protocol.md](../protocol.md). It streams the main display (H.264) and the microphone (Opus) to the server over WebRTC and runs the `computer.commands` it receives over the `events` data channel.

```
swift build
swift test
MOONWALK_SCREEN_TESTS=1 swift test         # also the tests that take keyboard focus
# The tests with real times (.inTime), which `swift test` skips, four at once:
MOONWALK_REAL_TIMES=1 SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=4 swift test --filter "$(cd Tests/MoonwalkClientTests; grep -l '@Test(.inTime' * | paste -sd'|' -)"
.build/debug/moonwalk --check-permissions
.build/debug/moonwalk                      # dry-run: commands are logged and nacked with dry_run
.build/debug/moonwalk --live               # posts real mouse and keyboard events
.build/debug/moonwalk --server http://127.0.0.1:8765/session
.build/debug/moonwalk --mic                # send the microphone; without it no audio input is opened
.build/release/moonwalk --ax-bench Safari  # time ax.snapshot and ax.diff on a running app's focused window
.build/debug/moonwalk --launcher           # floating panel; --hotkey cmd+shift+k to change ctrl+option+space
```

Type an instruction and press return to send it as `input.text.append`.

## The Mac app

```
./build-app.sh            # dist/moonwalk.app, with the server's Python files inside
open dist/moonwalk.app
.build/debug/moonwalk --app ../server   # the same without a bundle
```

The app installs the server's packages with `uv` into `~/Library/Application Support/moonwalk/venv`, starts `server.py` on a free port, and starts it again when it ends by itself (after 1, 2, 4, 8 and 16 s, then it gives up). `server.log` is in the same folder. The server ends with the app, also when the app crashes.

- Island: drag it anywhere; it snaps to the vertical centre line. It shows the status, transcripts and replies, and has the microphone and Stop buttons. Right-click for Settings.
- Holding right Option or pressing Control+Space talks, Command+Shift+J types, Escape or saying stop stops. While you use the mouse or keyboard, each command waits up to 2 s and then runs. When another app holds Control+Space, Talk uses Control+Option+Space, then Control+Shift+Space; Settings > Talking shows the keys in use. Only apps that register their shortcut with macOS are detected, not ones that watch the keyboard themselves. The microphone is open only while the island says listening.
- Menu bar item with the same commands and the Dock icon switch. The window has Tasks, Memory, Usage and Settings (Agent, Talking, On your Mac, Permissions).
- Overlay: the agent's cursor with a caption, a ring on clicks, and the shapes of `overlay.annotate`. Commands do not wait for the drawing. Reduce Motion turns the travel off.
- VoiceOver announces work starting, questions, replies and stops.
- Permissions belong to the app. An ad-hoc signature changes with every build, so macOS asks again after a rebuild; run `./setup-dev-cert.sh` once, or set `MOONWALK_SIGN_IDENTITY`, to keep them.
- `~/Library/Logs/moonwalk` has the client's log: a new file at each start and after 20 MB, the last 5 stay. An app with `MOONWALK_HOME` or `MOONWALK_SUPPORT_DIR` set writes none.
- `MOONWALK_DRY_RUN=1` draws and logs commands without running them, `MOONWALK_MODEL` picks the planner, `MOONWALK_SUPPORT_DIR` moves the support folder. `../bench/app.sh` is the smoke test.

With `--launcher` the CLI shows the island alone, and the hotkey opens the text field or hides it. Return sends the text, and the island then gives keyboard focus back to the frontmost app. Stop works like Escape: `user.takeover`, queued commands nacked, the plan ended. With `--mic`, the mic button opens and closes the microphone; it starts closed. Without `--mic` it does nothing. The capture filter excludes this process. Commands at a point inside one of the app's windows, and `type` or `key` while one has keyboard focus, are nacked `safety` with detail `launcher_panel`. While the island has focus, the frontmost app and the AX tree come from the frontmost app window under it.

Permissions go to the app that runs the binary (Terminal, iTerm, ...), in System Settings > Privacy & Security:

- Screen Recording: video track.
- Microphone: only with `--mic`.
- Input Monitoring: Escape, and waiting while you use the mouse or keyboard.
- Accessibility: `ax.snapshot`, `ax.diff`, command targets, and `--live`.

Notes:

- WebRTC comes from [stasel/WebRTC](https://github.com/stasel/WebRTC), a SwiftPM binary build of Google's libwebrtc.
- Video is capped at 1440 px on the long edge and at 3600 macroblocks (H.264 level 3.1, which aiortc answers with), so a 2560x1440 display streams at 1280x720.
- Escape while a task runs sends `user.takeover`, nacks queued commands with `user_takeover`, and nacks new ones until the next typed instruction.
- `ax.snapshot` and `ax.diff` cover the frontmost app's focused window. The client checks the frontmost app and window every 100 ms and walks the tree again after an AX notification or at least once a second. The walk skips subtrees outside the window or their scroll area and stops at 300 elements or 5000 visited nodes. Names are the title, description, static text value, or placeholder; the value of an AXSecureTextField is never read.
- A command target is resolved from the latest walk and its frame read again. A single left click uses AXPress when the element supports it; other actions use the frame centre. In dry-run the resolved element and point are logged.
- `state_snapshot.symbolic_hotkeys` lists the enabled hotkeys from CopySymbolicHotKeys whose key has a protocol name. CopySymbolicHotKeys gives no id, so the id comes from `com.apple.symbolichotkeys` (changed hotkeys only) or a table of default keys, and the action is the System Settings label for known ids, `hotkey <id>` for other ids, or `unknown`.
- `computer.plan` steps go through the same target resolution, app guard and dry-run as `computer.commands`. Any nack ends the plan, so in dry-run a plan stops at its first step. A step with bad arguments or a bad check rejects the whole plan before it runs, with `plan.step_result` `ok:false` and an `error`. Checks are polled every 50 ms after the settle; `frontmost_app` is a case-insensitive equality and `contains` a case-insensitive substring.
- Key commands are limited to an allowlist (`allowedKeys` in `Hotkeys.swift`): plain and shifted keys except F-keys, cmd with a, b, i, u, n, z or an arrow, cmd+shift+z, and option with an arrow or delete. Anything else, or a combination macOS uses as a hotkey, is nacked `safety` with detail `key_not_allowed`.
- `--test-scope DIR` is required to allow Safari, Finder or Notes. It limits the agent to pages under `DIR/safari-test` (no other address, no link out), files under `DIR/finder-test`, and notes it created itself (ids in `DIR/notes-owned`). Clicks there need a target, text stops when focus moves, and the planner is only told about elements in scope. Refusals are nacked `safety` with detail `outside_test_scope`.
- `open_app` uses an in-memory index of the app folders (file name, CFBundleName, CFBundleDisplayName and the localized names), launches with NSWorkspace and checks the bundle id of what came to the front.
- A drag presses, waits for macOS to start a drag session, and then holds over the target long enough for a web page to accept the drop. Without a session (a slider, a text selection) it releases on arrival. Takeover during a drag presses Escape and releases.
- `zoom` posts magnify gesture events, which have no public CGEvent API.
