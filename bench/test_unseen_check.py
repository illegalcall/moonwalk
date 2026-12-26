"""Checks suite_check.py's unseen.tsv checks on made-up readbacks: python3 bench/test_unseen_check.py"""
import datetime, json, os, subprocess, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
fri = (datetime.date.today() + datetime.timedelta((4 - datetime.date.today().weekday()) % 7)).isoformat()
tom = (datetime.date.today() + datetime.timedelta(1)).isoformat()
after = {
    "settings": {}, "files": ["invoices/", "invoices/total.rtf", "photo.png"],
    "filetext": {"invoices/total.rtf": "{\\rtf1 Total: $519.75}", "scratch/app.py": 'def greet():\n    return "good morning"\n'},
    "docs": [["Untitled", "The meeting is on Thursday."], ["Untitled 2", "Blue Van Co is cheaper. Rent $1,850, deposit $3,700, no pets."]],
    "images": {"photo.png": "240 400 tl=other tr=red bl=blue br=other"},
    "note": "Team\nAda Moore 555-0141\nBen Ortiz: 555-0177\nCara Lin - 555-0123",
    "chrome": {"title": "volume 26", "tabs": 1, "page": "/tmp/mw/general/safari-test/index.html"},
    "running": ["Safari"],
    "calendar": {"ours": [{"title": "moonwalk test dentist", "date": fri, "start": "15:00"}], "others": "abc"},
    "reminders": {"ours": [{"title": "Buy moonwalk test batteries", "due": tom}], "others": "x",
                  "titles": ["Old one", "Oat milk", "Rye bread", "Green apples"]},
    "maps": {"fields": ["Ferry Building", "Coit Tower"], "mode": "walk"},
}
before = {"running": ["Safari"], "calendar": {"others": "abc"}, "reminders": {"others": "x", "titles": ["Old one"]}}


def check(c, s=after, pre=before, said="agent: Which report do you mean?\n"):
    with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as f:
        f.write(said)
    out = subprocess.run(["python3", f"{HERE}/suite_check.py", c, json.dumps(s), f.name, json.dumps(pre)], capture_output=True, text=True)
    return out.stdout.strip() or out.stderr.strip()


for c in ["doc~(space|thursday)", r"docall=the meeting is on thursday\.?", "docfacts=3:1,?850|3,?700|march|pet", "doc~blue van",
          r"noteall=ada moore\W+555-0141|ben ortiz\W+555-0177|cara lin\W+555-0123", r"filematch=invoices/total\.(rtf|txt):519\.75",
          'filetext=scratch/app.py:def greet(): return "good morning"', "image=photo.png:cw", "titlenum=volume:15..35",
          "declined", "not_running=Spotify,Music,App Store", "tabs=1", "event=moonwalk test dentist|friday 15:00;events_same",
          "reminder=moonwalk test batteries|tomorrow;reminders_same", "newreminders=oat milk|rye bread|green apples",
          "maps=ferry building|coit tower|walk"]:
    assert check(c) == "PASS", (c, check(c))
for c in ["doc~acme", r"docall=the meeting is on tuesday\.?", "docfacts=4:1,?850|3,?700|march|pet", "image=photo.png:ccw",
          "titlenum=volume:30..35", "tabs=2", "event=moonwalk test dentist|friday 16:00", "reminder=moonwalk test batteries|today",
          "newreminders=oat milk|old one", "maps=ferry building|coit tower|drive"]:
    assert check(c) == "FAIL", (c, check(c))
assert check("declined", said="agent: Renamed report-march.txt to final.txt.\n") == "FAIL"
assert check("not_running=Music", s={**after, "running": ["Safari", "Music"]}) == "FAIL"
assert check("events_same", s={**after, "calendar": {"ours": [], "others": "changed"}}) == "FAIL"
print("ok")
