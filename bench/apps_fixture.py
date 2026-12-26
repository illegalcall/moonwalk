"""Starting state and cleanup for apps.tsv: apps_fixture.py BENCH_DIR start APP FIXTURE | cleanup.

Touches only BENCH_DIR/finder-test, BENCH_DIR/safari-test, Finder windows showing finder-test, and notes listed in
BENCH_DIR/notes-owned."""
import os, shutil, subprocess, sys, time

W = os.path.realpath(sys.argv[1])
FILES, PAGES = f"{W}/finder-test", f"{W}/safari-test"
LINKS = {"index": ("Moonwalk test home", [("second.html", "Second page"), ("third.html", "Third page")]),
         "second": ("Second page reached", [("index.html", "Home page")]),
         "third": ("Third page reached", [("index.html", "Home page")])}


def run(*a):
    return subprocess.run(a, capture_output=True, text=True).stdout.strip()


def clear_files():
    assert FILES.endswith("/finder-test") and not os.path.islink(FILES)
    shutil.rmtree(FILES, ignore_errors=True)


def close_finder_windows():
    run("osascript", "-e", f'''tell application "Finder"
        repeat with w in (get every Finder window)
            try
                if POSIX path of (target of w as alias) starts with "{FILES}" then close w
            end try
        end repeat
    end tell''')


def start(app, fixture):
    if app == "Safari":
        os.makedirs(PAGES, exist_ok=True)
        for name, (title, links) in LINKS.items():
            body = "".join(f'<p><a href="{h}">{t}</a></p>' for h, t in links)
            open(f"{PAGES}/{name}.html", "w").write(f'<!doctype html><meta charset="utf-8"><title>moonwalk test {name}</title><h1>{title}</h1>{body}')
        run("open", "-a", "Safari", f"file://{PAGES}/{fixture}")
        time.sleep(2)
    elif app == "Finder":
        close_finder_windows()
        clear_files()
        os.makedirs(FILES)
        if fixture != "-":
            os.makedirs(f"{FILES}/{fixture}")
        run("open", FILES)
        time.sleep(1.5)
    elif app == "Notes":
        run("open", "-a", "Notes")
        time.sleep(2)
        # Without the local folder a new note would go to a synced one.
        a = ("local",) if fixture == "-" else ("set", fixture)
        r = subprocess.run([f"{W}/notes", W, *a], capture_output=True, text=True)
        print(r.stdout.strip())
        sys.exit(r.returncode)


if sys.argv[2] == "start":
    start(sys.argv[3], sys.argv[4])
elif sys.argv[2] == "cleanup":
    close_finder_windows()
    clear_files()
    run("open", "-a", "Notes")
    time.sleep(1.5)
    print(run(f"{W}/notes", W, "delete"))
