"""Planner numbers from server logs, for comparing models: report.py LABEL LOG... [-- LABEL LOG...]

Calls exclude the priming call. Warm calls are all calls after it. Per action is total wall time over total actions."""
import os, re, statistics as st, subprocess, sys


def spread(v):
    return f"{min(v):.0f} / {st.median(v):.0f} / {max(v):.0f} (n={len(v)})" if v else "-"


def report(label, logs):
    ttfc, speech, warm, plain, think = [], [], [], [], []
    calls = actions = wall = tasks = invalid = fails = 0
    for log in logs:
        text = open(log).read()
        for m in re.finditer(r"[\w-]+ task: .*?planner_calls=(\d+).*?check_failures=(\d+).*?first_command=(\w+) ms actions=(\d+).*?wall=(\d+) ms", text):
            tasks += 1; calls += int(m[1]); fails += int(m[2]); actions += int(m[4]); wall += int(m[5])
            if m[3] != "None":
                ttfc.append(int(m[3]))
        invalid += len(re.findall(r"[\w-]+ invalid (?:reply|step)", text))
        for m in list(re.finditer(r"[\w-]+ call \d+: ttft=(\d+) ms.*?thinking=(\w+)", text))[1:]:
            t = int(m[2]) if m[2].isdigit() else 0
            warm.append(int(m[1])); think.append(t)
            if not t:
                plain.append(int(m[1]))
        here = os.path.dirname(log)
        for inj in sorted(f for f in os.listdir(here) if f.endswith(".inject.log")):
            out = subprocess.run([sys.executable, os.path.join(os.path.dirname(__file__), "timeline.py"), f"{here}/{inj}", log],
                                 capture_output=True, text=True).stdout
            if m := re.search(r"first command after final: (-?\d+) ms", out):
                speech.append(int(m[1]))
    print(f"{label}\n  tasks {tasks}, calls {calls}, invalid replies {invalid}, failed checks {fails}")
    print(f"  first command ms (min/median/max)   {spread(ttfc)}")
    if speech:
        print(f"  end of speech -> first command ms   {spread(speech)}")
    print(f"  per action ms                       {wall / max(actions, 1):.0f} ({actions} actions)")
    print(f"  warm call first token, median ms    {st.median(warm):.0f} (n={len(warm)}); without thinking {st.median(plain):.0f} (n={len(plain)})")
    print(f"  warm calls that thought             {100 * sum(t > 0 for t in think) / len(think):.0f}%")


group = []
for a in sys.argv[1:] + ["--"]:
    if a == "--":
        if group:
            report(group[0], group[1:])
        group = []
    else:
        group.append(a)
