"""Asks server/judge.py about the cases in judge_cases.py with real Claude calls.

    cd server && uv run python ../bench/judge.py [--model haiku | --agent opencode [--model M]] [--runs 3] [--set open|held|new|pairs|pairs_held|goes_on|goes_on_held] [--jobs 4] [--log FILE]

--jobs 1 asks one at a time on a ready process, as the app does, which is what the times are for."""
import argparse
import asyncio
import collections
import json
import random
import statistics
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent / "server"))
import judge
import providers
from judge_cases import CASES, DEV, HELD, NEW

TOUCHES = {"stop", "quit", "change", "add", "more", "instead", "between", "own", "ask", "after"}


def mistake(want, got, recent):
    best = want.split()[0]
    if got == "more" and not recent:
        got = "add"  # with nothing heard before, the server treats it as one
    if got in want.split():
        return None
    if best == "stop":
        return "missed stop"
    if got == "no":
        return "wrongly ignored"
    if best in ("no", "keep") and got in TOUCHES:
        return "wrongly stopped or changed"
    return "wrong kind"


async def main(a):
    cases = [c for c in CASES if c[0] == {"open": DEV, "held": HELD, "new": NEW}.get(a.set, a.set)]
    cases = cases[::max(1, len(cases) // a.cases)] if a.cases else cases
    rows, asked = [], f"{a.agent or 'claude'} {a.model or ''}".strip()
    providers.add_cli_dirs()
    make = a.agent and await providers.factory(a.agent, a.model)

    async def run(n):
        """One worker: its own process, its share of every run in shuffled order."""
        j = judge.AgentJudge(make) if make else judge.Judge(a.model)
        work = [(r, c) for r in range(a.runs) for c in random.Random(f"{r}").sample(cases, len(cases))][n::a.jobs]
        j.start()
        await (j.planner.proc if make else j.proc)
        await asyncio.gather(*j.tasks, return_exceptions=True)
        for r, (_, want, base, heard, extra) in work:
            if j.asked == 0:
                await asyncio.sleep(3)  # a ready process, as in the app
            situation, t = judge.describe(**{**base, **extra}), time.monotonic()
            try:
                got, answer = await j.ask(situation, heard)
            except (RuntimeError, ValueError, OSError) as e:
                got, answer = "error", str(e)
                if "limit" in str(e).lower():
                    print("STOPPED:", e, flush=True)
                    raise SystemExit(3)
            rows.append({"run": r, "want": want, "heard": heard, "got": got, "answer": answer,
                         "ms": round((time.monotonic() - t) * 1000), "mistake": mistake(want, got, extra.get("recent"))})
        await j.close()

    await asyncio.gather(*(run(n) for n in range(a.jobs)))
    if a.log:
        with open(a.log, "a") as f:
            f.writelines(json.dumps({"model": asked, "set": a.set, "jobs": a.jobs, **r}, ensure_ascii=False) + "\n" for r in rows)
    for r in rows:
        if r["mistake"]:
            print(f"  {r['mistake']:27} want {r['want']:12} got {r['got']:8} {r['heard']!r} {r['answer'][:90]}")
    ms, count = sorted(r["ms"] for r in rows), collections.Counter(r["mistake"] for r in rows)
    print(f"{asked}: {len(rows)} calls, {count[None]} right, " + ", ".join(
        f"{count[k]} {k}" for k in ("missed stop", "wrongly ignored", "wrongly stopped or changed", "wrong kind"))
        + f"; {statistics.median(ms):.0f} ms median, {ms[int(len(ms) * .95)]} p95, {ms[-1]} slowest ({a.jobs} at a time)")


p = argparse.ArgumentParser()
p.add_argument("--model", help=f"default {judge.MODEL}, or the agent's own")
p.add_argument("--agent", choices=[i for i in providers.IDS if i != providers.CLAUDE])
p.add_argument("--cases", type=int, help="only this many, taken evenly")
p.add_argument("--runs", type=int, default=3)
p.add_argument("--set", choices=("open", "held", "new", "pairs", "pairs_held", "goes_on", "goes_on_held"), default="open")
p.add_argument("--jobs", type=int, default=4)
p.add_argument("--log")
if __name__ == "__main__":
    asyncio.run(main(p.parse_args()))
