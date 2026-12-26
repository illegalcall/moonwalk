"""Closes this bench's TextEdit documents without saving: only those whose every word comes from the test texts.
usage: close_docs.py BENCH_DIR; `close_docs.py --check` tests the rule."""
import re, subprocess, sys, time
WORDS = set("moonwalk plan live test line two 2 alpha beta gamma keep this oops".split())


def ours(text):
    return all(w in WORDS for w in re.findall(r"\w+", text.replace("\\n", " ").replace("\\", " ").lower()))


if sys.argv[1] == "--check":
    assert ours("") and ours(r"Moonwalk plan test\nLine two") and ours("alpha beta gamma")
    assert not ours("Shopping list") and not ours("test the login page")
    sys.exit("ok")
for attempt in range(3):  # TextEdit can report a document without its text while a window opens or closes
    left = []
    for line in subprocess.run([f"{sys.argv[1]}/alldocs"], capture_output=True, text=True).stdout.splitlines():
        m = re.match(r'(Untitled[^:]*): \["\\"(.*)\\""\]$', line)
        if m and ours(m[2]):
            subprocess.run([f"{sys.argv[1]}/closedoc", m[1], "Delete"], capture_output=True)
        elif not line.startswith("Open:"):  # the Open panel
            left.append(line.split(":")[0])
    if not left:
        break
    time.sleep(1)
for name in left:
    print(f"left open, not a test document: {name}")
