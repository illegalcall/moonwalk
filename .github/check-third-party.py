"""Fails when a package of the server or the client is not in THIRD_PARTY.md with one of the licenses in $LICENSES."""
import json
import os
import sys
import tomllib

licenses = tuple(os.environ["LICENSES"].split(", "))
rows = [line.lower().split("|")[1:-1] for line in open("THIRD_PARTY.md", encoding="utf-8") if line.startswith("| ")]


def problem(name, where, version=""):
    row = next((r for r in rows if where in r[0]), None)
    if row is None:
        return f"{name} is not in THIRD_PARTY.md"
    if version not in row[0]:
        return f"THIRD_PARTY.md does not name version {version} of {name}"
    if not row[1].strip().startswith(tuple(x.lower() for x in licenses)):
        return f"{name}: the license in THIRD_PARTY.md is not one of {', '.join(licenses)}"


packages = {p["name"]: p for p in tomllib.load(open("server/uv.lock", "rb"))["package"]}
used, more = set(), ["moonwalk-server"]
while more:  # without the packages that only the tests need
    name = more.pop()
    if name not in used:
        used.add(name)
        p = packages[name]
        more += [d["name"] for deps in [p.get("dependencies", []), *p.get("optional-dependencies", {}).values()] for d in deps]
problems = [problem(n, f"https://pypi.org/project/{n}/") for n in sorted(used - {"moonwalk-server"})]
for pin in json.load(open("client/Package.resolved"))["pins"]:
    problems.append(problem(pin["identity"], f"[{pin['identity']}]", pin["state"].get("version", "")))
problems = [p for p in problems if p]
print("\n".join(problems) or f"{len(used) - 1} server packages and the client's are in THIRD_PARTY.md")
sys.exit(bool(problems))
