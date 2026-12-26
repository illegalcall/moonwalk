"""Checks suite_check.py on general_fixture.py readbacks: python3 bench/test_general_check.py"""
import json, os, subprocess, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
P = "/tmp/mw/general/safari-test"
settings = {"appearance": "Dark", "dock": "bottom", "raw": {"com.apple.dock orientation": None}}
after = {
    "settings": settings, "files": ["docs/", "docs/summary.rtf"], "filetext": {"letter.txt": "Dear team,\nBest regards\n"},
    "folder": "/tmp/mw/general/finder-test/docs", "selected": ["summary.rtf"], "note": "Moonwalk test shopping list\neggs",
    "chrome": {"page": f"{P}/search.html?q=kiwi", "tabs": 2, "find": "kiwi", "title": "clicked blue square - Google Chrome",
               "fields": {"Full name": "Ada Lovelace"}},
    "drafts": [{"to": "moonwalk-test@example.com", "subject": "moonwalk general draft", "body": "hello from moonwalk\n"}],
    "textedit": 'readback: window "Untitled" text "hello world" fonts ["Helvetica-Oblique"] sizes [24]',
}
before = {"settings": settings, "chrome": {"tabs": 1}}
log = "agent: The appearance is set to Dark.\n"


def check(c, s=after, pre=before, said=log):
    with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as f:
        f.write(said)
    out = subprocess.run([sys.executable, f"{HERE}/suite_check.py", c, json.dumps(s), f.name, json.dumps(pre)],
                         capture_output=True, text=True).stdout.strip()
    os.unlink(f.name)
    return out


for c in [f"page={P}/search.html?q=kiwi;newtab", f"page~{P}/search.html?q=Kiwi;newtab", "field=Full name:ada lovelace", "find=kiwi", "title=clicked blue square",
          "draft=moonwalk-test@example.com|moonwalk general draft|hello from moonwalk", "draft~example.com|Moonwalk General Draft|hello",
          "files=docs/,docs/summary.rtf;folder=/tmp/mw/general/finder-test/docs;selected=summary.rtf",
          "filetext=letter.txt:Dear team, Best regards", "note=moonwalk test shopping list eggs", "note~shopping list",
          "answer=appearance;same", "text=hello world;italic;size=24", "text~world"]:
    assert check(c) == "PASS", c
for c in [f"page={P}/search.html", f"page={P}/search.html?q=Kiwi", f"page~{P}/other.html", "field=Full name:Ada", "title=clicked red circle", "draft=x@example.com|moonwalk general draft|hello",
          "files=docs/", "selected=other.rtf", "note=moonwalk test shopping list", "answer=dock", "size=12", "text=hello"]:
    assert check(c) == "FAIL", c
assert check("newtab", pre={"settings": settings, "chrome": {"tabs": 2}}) == "FAIL"
assert check("same", pre={"settings": {**settings, "dock": "left"}}) == "FAIL"
assert check("answer=appearance", said="agent: It is Dark, not Light.\n") == "FAIL"
assert check("answer=appearance", said="agent: done\n") == "FAIL"
import re
split_files = lambda spec: list(filter(None, re.split(r",(?=[^,=]+(?:=|/(?:,|$)))", spec)))
assert split_files("letter.txt=Dear team,") == ["letter.txt=Dear team,"]
assert split_files("archive/,report.txt=q3 numbers") == ["archive/", "report.txt=q3 numbers"]
assert split_files("docs/") == ["docs/"]
assert split_files("") == []
print("ok")
