"""Voice timeline from inject_speech.py and server logs: times relative to speech start, in ms."""
import re, sys
ev = []
for path in sys.argv[1:]:
    for line in open(path):
        m = re.match(r"voice (\w+) t=([\d.]+) ?(.*)", line.strip())
        if m:
            ev.append((float(m[2]), m[1], m[3]))
ev.sort()
start = next((e[0] for e in ev if e[1] == "speech_start"), None)
# Several runs can share one server log, so take each event after this run's speech start.
t = {"speech_start": start}
t.update({k: next((e[0] for e in ev if e[1] == k and start is not None and e[0] >= start), None)
          for k in ("speech_end", "final")})
typed = next((e[0] for e in ev if e[1] == "typed"), None)
if t["speech_start"] is None and typed:
    cmd = next((e for e in ev if e[1] == "command" and e[0] >= typed), None)
    call = next((e for e in ev if e[1] == "call" and e[0] >= typed), None)
    rel = lambda x: "-" if x is None else f"{(x - typed) * 1000:.0f}"
    print(f"timeline ms from Return in the launcher: first planner call {rel(call and call[0])}, "
          f"first command {rel(cmd and cmd[0])}")
    sys.exit(0)
s0 = t["speech_start"]
if s0 is None:
    sys.exit("no speech_start")
first = lambda kind, after: next((e for e in ev if e[1] == kind and e[0] >= after), None)
rel = lambda x: "-" if x is None else f"{(x - s0) * 1000:.0f}"
part, call, cmd = first("partial", s0), first("call", s0), first("command", s0)
cmd_after_final = t["final"] and first("command", t["final"])
print(f"timeline ms from speech start: first partial {rel(part and part[0])}, first planner call {rel(call and call[0])}, "
      f"speech end {rel(t['speech_end'])}, final {rel(t['final'])}, first command {rel(cmd and cmd[0])}, "
      f"first command after final {rel(cmd_after_final and cmd_after_final[0])}")
end = t["speech_end"]
if end and cmd:
    after = "-" if not cmd_after_final else f"{(cmd_after_final[0] - end) * 1000:.0f}"
    print(f"KEY end of speech -> first command: {(cmd[0] - end) * 1000:.0f} ms; "
          f"end of speech -> first command after final: {after} ms")
early = [e for e in ev if e[1] == "command" and t["final"] and e[0] < t["final"]]
print(f"commands before the final transcript: {len(early)}")
for e in early:
    print(f"  early {rel(e[0])} ms: {e[2][:120]}")
for e in ev:
    if e[1] in ("partial", "final"):
        print(f"  {e[1]} {rel(e[0])} ms: {e[2][:100]}")
