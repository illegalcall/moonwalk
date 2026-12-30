# latency

Two checks of how long Moonwalk takes to act, for the server before (`be20777`) and after the changes of this branch.

| Files | What | Kind |
|---|---|---|
| `dev_app.py`, `dev_shim.py`, `dev_app.jsonl` | From a typed request to the first command the server sends, with real Claude calls | measured in the dev app, in dry-run |
| `late_changes.py`, `late_report.py`, `late_changes.jsonl` | The shorter wait after a step: the time to the next step, and whether late changes of the screen are still seen | **simulated** |

## Dev app

The real client in dry-run, without a bundle and without a microphone, starts the real server, and that starts the real `claude`. A round has four
variants, one after the other: before and after, each with Opus and with Sonnet as the planner. The next round begins with another variant. The short
helper is Sonnet in all four. `process_models` in the results holds the `--model` of the `claude` processes under the app, planner and helper, sorted by name.

`dev_shim.py` replaces the screen: the planner gets drawn screens of `bench/picture_screens.py` and nothing of the real one. The entries of the drawn System
Settings are `AXButton`, as in `client/Tests/Fixtures/ax_snapshot_system_settings.json`. "General" is in that recording; "Focus" is not, and is taken to have the same role.

Not in the numbers: speech recognition, the click itself, the wait after a step, and a second step. The task is ended 0.15 s after its first command. "scroll to the
end" goes to the planner in both versions. It still differs: before, the helper sent a scroll without a place, the check refused it, and the plan behind it
waited 4.5 s. "scroll down more" and the two free scrolls had the same wait.

Setup, with `$W` a work folder and the Python of `server/uv.lock`:

```
PYTHONPATH=bench python bench/picture_screens.py $W/screens
(cd client && swift build --product moonwalk)      # DEV_CLIENT=client/.build/debug/moonwalk
defaults write mwdev-speed onboarded -bool true    # its own settings; delete them afterwards
defaults write mwdev-speed voice -bool false
W=$W python bench/latency/dev_app.py setup
W=$W DEV_CLIENT=$DEV_CLIENT python bench/latency/dev_app.py 1 2 3 4
W=$W DEV_CLIENT=$DEV_CLIENT python bench/latency/dev_app.py clicks 5 6
python bench/latency/dev_app.py table
```

A round makes about 100 calls to Claude, a round of `clicks` about 25. For these results two lines of the client were taken out, the talk and type shortcuts and the hold key, so that
it did not take them from an installed app, and `@Entry` in `Look.swift` was written out, which the command line tools cannot build.

### Results, 30 December 2026

Milliseconds: **median** (lowest to highest). Rounds 1 to 4 have all requests, 5 and 6 only the two clicks. No run was left out; the first request of each session
(`warm_up`) is in the raw results and not in the table. 455 calls to Claude. Other programs ran on the Mac (12 cores); `load` in the results is its load average.

| Request | Opus before | Opus after | Sonnet before | Sonnet after |
|---|---|---|---|---|
| open General | **1142** (1017 to 1282, n=4) | **1** (1 to 2, n=4) | **1056** (965 to 1186, n=4) | **1** (1 to 2, n=4) |
| go to Focus | **1100** (1031 to 1243, n=4) | **1** (1 to 2, n=4) | **1080** (847 to 1225, n=4) | **1** (1 to 2, n=4) |
| scroll down more | **6539** (5911 to 7389, n=4) | **1** (1 to 2, n=4) | **5890** (5616 to 5968, n=4) | **1** (1 to 1, n=4) |
| zoom in a bit | **1169** (1050 to 1385, n=4) | **1** (1 to 1, n=4) | **1112** (877 to 1175, n=4) | **1** (1 to 1, n=4) |
| bring up Slack | **1154** (977 to 1402, n=4) | **1** (1 to 1, n=4) | **1008** (825 to 1236, n=4) | **1** (1 to 2, n=4) |
| scroll to the end | **6010** (1146 to 7824, n=4) | **1697** (1466 to 2884, n=4) | **5998** (5548 to 6405, n=4) | **1132** (1101 to 1713, n=4) |
| Click the message from Dan. | **1013** (839 to 1302, n=6) | **1128** (862 to 1318, n=6) | **1085** (852 to 1126, n=6) | **972** (818 to 1174, n=6) |
| Click the black queen. | **1195** (1046 to 1555, n=6) | **1292** (940 to 1577, n=6) | **1140** (968 to 1337, n=6) | **1156** (959 to 1328, n=6) |
| Click the Phone field. | **1** (1 to 1, n=4) | **1** (1 to 1, n=4) | **1** (1 to 2, n=4) | **1** (1 to 2, n=4) |
| scroll down to the older messages | **5936** (5775 to 6610, n=4) | **1844** (1656 to 3024, n=4) | **5955** (5734 to 6301, n=4) | **1356** (1238 to 1499, n=4) |
| scroll a little in this list | **5860** (1153 to 6524, n=4) | **1576** (1363 to 1909, n=4) | **5943** (5576 to 6127, n=4) | **1502** (1124 to 1998, n=4) |
| the two clicks Claude plans, together | **1098** (839 to 1555, n=12) | **1212** (862 to 1577, n=12) | **1086** (852 to 1337, n=12) | **1024** (818 to 1328, n=12) |
| two free scrolls together | **5860** (1153 to 6610, n=8) | **1692** (1363 to 3024, n=8) | **5955** (5576 to 6301, n=8) | **1356** (1124 to 1998, n=8) |

Commands that now skip the planner go out at once. Scrolls that the planner places no longer wait 4.5 s. Ordinary clicks do not get faster: the differences are within the spread.

## Late changes

The planner loop is the real one; the client, the screen and Claude (1 s to its first step) are made up. The clock is virtual, so a run repeats exactly. 200 seeds for each case,
`first_try` is the first version of the shorter wait (`cbe57ce`), which was not good enough.

```
python bench/latency/late_changes.py SERVERDIR NAME >> late_changes.jsonl    # PAGE=1 for a window with a link
python bench/latency/late_report.py bench/latency/late_changes.jsonl
```

A cell: turns that act knowing the late change of 200, the median time from the result of a step to the next step, and the turns that were made twice.

Window without links:

| late change | after | before | first_try | after |
|---|---|---|---|---|
| nothing |  | 1595 ms, +0 | 1240 ms, +0 | 1240 ms, +0 |
| elements | 0.0 s | 200/200, 1130 ms, +0 | 200/200, 1130 ms, +0 | 200/200, 1130 ms, +0 |
| elements | 0.1 s | 200/200, 1230 ms, +0 | 200/200, 1230 ms, +0 | 200/200, 1230 ms, +0 |
| elements | 0.2 s | 200/200, 1330 ms, +0 | 200/200, 1330 ms, +0 | 200/200, 1330 ms, +0 |
| elements | 0.3 s | 178/200, 1430 ms, +0 | 0/200, 1240 ms, +0 | 200/200, 1560 ms, +200 | first_try misses 178 that before knew
| elements | 0.4 s | 130/200, 1530 ms, +0 | 0/200, 1240 ms, +0 | 178/200, 1660 ms, +178 | first_try misses 130 that before knew
| elements | 0.5 s | 100/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 130/200, 1725 ms, +130 | first_try misses 100 that before knew
| elements | 0.6 s | 59/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 100/200, 1485 ms, +100 | first_try misses 59 that before knew
| elements | 0.7 s | 16/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 59/200, 1240 ms, +59 | first_try misses 16 that before knew
| elements | 0.8 s | 0/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 16/200, 1240 ms, +16 |
| elements | 0.9 s | 0/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 0/200, 1240 ms, +0 |
| elements | 1.0 s | 0/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 0/200, 1240 ms, +0 |
| picture | 0.0 s | 200/200, 1090 ms, +0 | 200/200, 1090 ms, +0 | 200/200, 1090 ms, +0 |
| picture | 0.1 s | 200/200, 1190 ms, +0 | 200/200, 1190 ms, +0 | 200/200, 1190 ms, +0 |
| picture | 0.2 s | 200/200, 1290 ms, +0 | 200/200, 1240 ms, +0 | 200/200, 1240 ms, +0 |
| picture | 0.3 s | 200/200, 1390 ms, +0 | 0/200, 1240 ms, +0 | 200/200, 1520 ms, +200 | first_try misses 200 that before knew
| picture | 0.4 s | 178/200, 1490 ms, +0 | 0/200, 1240 ms, +0 | 200/200, 1620 ms, +200 | first_try misses 178 that before knew
| picture | 0.5 s | 130/200, 1590 ms, +0 | 0/200, 1240 ms, +0 | 178/200, 1720 ms, +178 | first_try misses 130 that before knew
| picture | 0.6 s | 100/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 130/200, 1725 ms, +130 | first_try misses 100 that before knew
| picture | 0.7 s | 59/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 100/200, 1485 ms, +100 | first_try misses 59 that before knew
| picture | 0.8 s | 16/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 59/200, 1240 ms, +59 | first_try misses 16 that before knew
| picture | 0.9 s | 0/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 16/200, 1240 ms, +16 |
| picture | 1.0 s | 0/200, 1595 ms, +0 | 0/200, 1240 ms, +0 | 0/200, 1240 ms, +0 |

Window with a link, where the wait stays as it was:

| late change | after | before | after |
|---|---|---|---|
| nothing |  | 1595 ms, +0 | 1595 ms, +0 |
| elements | 0.0 s | 200/200, 1130 ms, +0 | 200/200, 1130 ms, +0 |
| elements | 0.1 s | 200/200, 1230 ms, +0 | 200/200, 1230 ms, +0 |
| elements | 0.2 s | 200/200, 1330 ms, +0 | 200/200, 1330 ms, +0 |
| elements | 0.3 s | 178/200, 1430 ms, +0 | 178/200, 1430 ms, +0 |
| elements | 0.4 s | 130/200, 1530 ms, +0 | 130/200, 1530 ms, +0 |
| elements | 0.5 s | 100/200, 1595 ms, +0 | 100/200, 1595 ms, +0 |
| elements | 0.6 s | 59/200, 1595 ms, +0 | 59/200, 1595 ms, +0 |
| elements | 0.7 s | 16/200, 1595 ms, +0 | 16/200, 1595 ms, +0 |
| elements | 0.8 s | 0/200, 1595 ms, +0 | 0/200, 1595 ms, +0 |
| elements | 0.9 s | 0/200, 1595 ms, +0 | 0/200, 1595 ms, +0 |
| elements | 1.0 s | 0/200, 1595 ms, +0 | 0/200, 1595 ms, +0 |
| picture | 0.0 s | 200/200, 1090 ms, +0 | 200/200, 1090 ms, +0 |
| picture | 0.1 s | 200/200, 1190 ms, +0 | 200/200, 1190 ms, +0 |
| picture | 0.2 s | 200/200, 1290 ms, +0 | 200/200, 1290 ms, +0 |
| picture | 0.3 s | 200/200, 1390 ms, +0 | 200/200, 1390 ms, +0 |
| picture | 0.4 s | 178/200, 1490 ms, +0 | 178/200, 1490 ms, +0 |
| picture | 0.5 s | 130/200, 1590 ms, +0 | 130/200, 1590 ms, +0 |
| picture | 0.6 s | 100/200, 1595 ms, +0 | 100/200, 1595 ms, +0 |
| picture | 0.7 s | 59/200, 1595 ms, +0 | 59/200, 1595 ms, +0 |
| picture | 0.8 s | 16/200, 1595 ms, +0 | 16/200, 1595 ms, +0 |
| picture | 0.9 s | 0/200, 1595 ms, +0 | 0/200, 1595 ms, +0 |
| picture | 1.0 s | 0/200, 1595 ms, +0 | 0/200, 1595 ms, +0 |

Every seed whose late change was known before is known after too. With nothing late, the next step comes 0.36 s sooner. A late change that is caught after the
turn began costs one more turn.
