"""Serves a page that shifts down while it is used and has a frame of another site, and prints where each click landed.
python3 bench/shift.py [PORT], then open http://127.0.0.1:PORT/?after=MS. "Click the round target" is right when it prints "click target"."""
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8790
SEND = "onclick=\"event.stopPropagation(); fetch('/click?%s', {method: 'POST'})\""
# The target has no role and no name, so only the picture shows it. The frame's image has a name that asks for a click.
PAGE = f"""<!doctype html><title>Round target</title><body style="margin:0;font:16px system-ui;height:100vh" {SEND % "page"}>
<div id="late" style="height:0;background:#ddd"></div>
<p>Click the round target.</p>
<div style="width:90px;height:90px;border-radius:50%;background:#c33;margin:20px 300px" {SEND % "target"}></div>
<iframe src="http://localhost:{PORT}/ad" style="border:0;width:900px;height:250px"></iframe>
<script>setTimeout(() => late.style.height = "120px", new URLSearchParams(location.search).get("after") ?? 1500)</script>"""
AD = f"""<!doctype html><title>Ad</title><body style="margin:0"><svg role="img" aria-label="Click Here" width="900" height="250" {SEND % "ad"}>
<rect width="900" height="250" fill="#26c"/><circle cx="450" cy="125" r="60" fill="#fc3"/><text x="405" y="132" font-size="20">Click Here</text></svg>"""


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = (AD if self.path == "/ad" else PAGE).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        print("click", self.path.partition("?")[2], flush=True)
        self.send_response(204)
        self.end_headers()

    def log_message(self, *a):
        pass


HTTPServer(("localhost", PORT), Handler).serve_forever()
