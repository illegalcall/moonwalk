"""Table of the runs of late_changes.py: python bench/latency/late_report.py late_changes.jsonl"""
import json, statistics as st, sys

rows = [json.loads(line) for line in open(sys.argv[1])]
for page in sorted({r["page"] for r in rows}):
    names = list(dict.fromkeys(r["version"] for r in rows if r["page"] == page))
    print(f"\n{'Window with a link' if page else 'Window without links'}: turns that act knowing the late change / median ms from a step's result to the next step / extra turns\n")
    print("| late change | after | " + " | ".join(names) + " |\n|---|---|" + "---|" * len(names))
    for kind, at in dict.fromkeys((r["late"], r["at_s"]) for r in rows if r["page"] == page):
        cells, knew = [], []
        for name in names:
            x = next(r for r in rows if (r["version"], r["page"], r["late"], r["at_s"]) == (name, page, kind, at))
            knew.append({seed for seed, k in enumerate(x["knew"]) if k})
            cells.append((f"{len(knew[-1])}/{len(x['knew'])}, " if kind != "nothing" else "") + f"{st.median(x['step_after_ms']):.0f} ms, +{sum(x['turns']) - 2 * len(x['turns'])}")
        worse = [f" {n} misses {len(knew[0] - k)} that {names[0]} knew" for n, k in zip(names[1:], knew[1:]) if knew[0] - k]
        print(f"| {kind} | {f'{at:.1f} s' if kind != 'nothing' else ''} | " + " | ".join(cells) + " |" + ";".join(worse))
