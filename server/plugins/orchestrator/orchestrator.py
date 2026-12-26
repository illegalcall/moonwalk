"""Orchestrator's sessions for moonwalk: an MCP server on stdin and stdout with the tools of ../README.md.

It reads Orchestrator's local service and changes nothing there."""
import asyncio
import json
import os
import sys
import time
from datetime import datetime
from pathlib import Path
from urllib.parse import quote

import aiohttp

RUNNING = Path.home() / ".ao/running.json"  # Orchestrator writes its port here
URL = os.environ.get("MOONWALK_ORCHESTRATOR", "")  # another address, for tests
REST_S = 3  # least time between two reads of the list; its changes come several times a second
RETRY_S = 3  # between tries while Orchestrator is closed
WAIT_S = 50  # longest wait for a change
ASKS = ("waiting_input", "blocked")
TOOLS = [
    {"name": "sessions", "description": "The sessions; with `after`, once they differ from that version",
     "inputSchema": {"type": "object", "properties": {"after": {"type": "string"}}}},
    {"name": "read", "description": "What a session said last",
     "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]}},
    {"name": "open", "description": "Shows a session in Orchestrator",
     "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]}}]


def address():
    return URL or f"http://127.0.0.1:{int(json.loads(RUNNING.read_text())['port'])}"


def seconds(at):
    return datetime.fromisoformat(at).timestamp() if at else None


def title(s):
    name = " ".join(str(s.get("displayName") or s["id"]).split())
    project, _, rest = name.partition(":")
    own = s.get("kind") != "orchestrator" and project.strip().lower() == str(s.get("projectId")).lower()
    return rest.strip() if own and rest.strip() else name


def asked(request):
    """What a pending approval or question asks, in one line."""
    d = request.get("detail") or {}
    if request.get("activityKind") == "approval":
        return f"May it run: {request.get('summary') or d.get('command') or ''}"
    fields = ((d.get("schema") or {}).get("properties") or {}).values()
    options = [str(o.get("title") or o.get("const")) for f in fields
               for o in (f.get("oneOf") or []) + ((f.get("items") or {}).get("anyOf") or [])]
    questions = [f["description"] for f in fields if f.get("description") and (f.get("oneOf") or f.get("items"))]
    text = d.get("message") or " ".join(dict.fromkeys(questions)) or request.get("summary") or ""
    return text + (f" ({', '.join(options)})" if options else "")


class Orchestrator:
    def __init__(self):
        self.http, self.found, self.listed = None, {}, []
        self.version, self.news = 0, asyncio.Condition()
        self.changed, self.read_at, self.reading = asyncio.Event(), 0.0, asyncio.Lock()
        self.asks = {}  # session id -> (its last change, what it asks, since when)

    async def get(self, path):
        async with self.http.get(f"{address()}/api/v1/{path}", timeout=aiohttp.ClientTimeout(total=10)) as r:
            r.raise_for_status()
            return await r.json()

    async def pending(self, id):
        c = await self.get(f"sessions/{quote(id, safe='')}/conversation?limit=20&outputLimit=64")
        return [a for a in c.get("activities") or [] if a.get("status") == "pending" and a.get("activityKind") in ("approval", "user_input")]

    async def ask(self, s):
        """What a waiting session asks, or one of its subagents, and since when."""
        stamp = s.get("updatedAt")
        if self.asks.get(s["id"], (None,))[0] != stamp:
            found = await self.pending(s["id"])
            if not found:
                below = await self.get(f"sessions?kind=subagent&active=true&parentSessionId={quote(s['id'], safe='')}")
                for each in below["sessions"]:
                    if (each.get("activity") or {}).get("state") in ASKS:
                        found += await self.pending(each["id"])
            first = min(found, key=lambda a: a.get("createdAt") or "", default={})
            since = first.get("createdAt") or (s.get("activity") or {}).get("lastActivityAt") or stamp
            self.asks[s["id"]] = stamp, asked(first) if first else s.get("latestMessage") or "", seconds(since)
        return self.asks[s["id"]][1:]

    async def row(self, s):
        """The session as ../README.md describes it, or None when it has ended and nothing is left to do."""
        out = {"id": s["id"], "title": title(s), "project": s.get("projectId") or "", "state": "idle"}
        state, ended = (s.get("activity") or {}).get("state"), s.get("status") == "exited"
        ready = [p for p in s.get("prs") or [] if p.get("state") == "open" and p.get("mergeability") == "mergeable" and p.get("ci") == "passing"]
        if state in ASKS or s.get("status") == "needs_input":
            text, since = await self.ask(s)
            return {**out, "state": "asks", "text": text, "since": since}
        if state == "active":
            return {**out, "state": "working"}
        if s.get("lastTurnError") and (s.get("unread") or not ended):
            return {**out, "state": "failed", "text": s["lastTurnError"], "since": seconds(s.get("replyAt") or s.get("updatedAt"))}
        if ready:
            return {**out, "state": "ready", "text": f"PR {ready[0].get('number')} is ready to merge", "since": seconds(ready[0].get("updatedAt"))}
        if ended:
            return None
        if s.get("unread") and s.get("lastUserMessageAt") and s["lastUserMessageAt"] == s.get("lastInteractionAt"):
            return {**out, "state": "finished", "text": s.get("latestMessage") or "", "since": seconds(s.get("replyAt"))}
        return out

    async def refresh(self):
        async with self.reading:
            self.changed.clear()
            self.read_at = time.monotonic()
            found = (await self.get("sessions?active=true"))["sessions"]
            rows = [r for s in found if (r := await self.row(s))]
            self.found = {s["id"]: s for s in found}
            self.asks = {i: a for i, a in self.asks.items() if i in self.found}
        await self.tell(rows)

    async def tell(self, rows):
        if rows != self.listed or not self.version:
            async with self.news:
                self.listed, self.version = rows, self.version + 1
                self.news.notify_all()

    async def follow(self):
        """Reads the list again after Orchestrator's stream says that something changed."""
        while True:
            try:
                async with self.http.get(f"{address()}/api/v1/events?after=latest", timeout=aiohttp.ClientTimeout(total=None, sock_connect=5, sock_read=60)) as r:
                    r.raise_for_status()
                    self.changed.set()
                    reader = asyncio.ensure_future(self.keep_up())
                    try:
                        async for line in r.content:
                            if line.startswith(b"data:") and b'"sessionId"' in line:
                                self.changed.set()
                            if reader.done():
                                break
                    finally:
                        reader.cancel()
                    await asyncio.gather(reader, return_exceptions=True)
            except (aiohttp.ClientError, OSError, TimeoutError, ValueError, KeyError):
                pass
            await self.tell([])
            await asyncio.sleep(RETRY_S)

    async def keep_up(self):
        while True:
            await self.changed.wait()
            await asyncio.sleep(max(0, self.read_at + REST_S - time.monotonic()))
            await self.refresh()

    # The tools

    async def sessions(self, after=None):
        if after is None:
            try:
                await self.refresh()
            except (aiohttp.ClientError, OSError, TimeoutError, ValueError, KeyError):
                await self.tell([])
        else:
            async with self.news:
                try:
                    async with asyncio.timeout(WAIT_S):
                        await self.news.wait_for(lambda: str(self.version) != after)
                except TimeoutError:
                    pass
        return {"version": str(self.version), "sessions": self.listed}

    async def read(self, id):
        c = await self.get(f"sessions/{quote(id, safe='')}/conversation?limit=14&outputLimit=64")
        said = [m["text"].strip() for m in c.get("messages") or [] if m.get("role") == "assistant" and (m.get("text") or "").strip()]
        s = self.found.get(id) or {}
        waits = (await self.ask(s))[0] if (s.get("activity") or {}).get("state") in ASKS else ""
        return {"text": "\n".join(t for t in (said[-1] if said else "", waits and f"It waits for an answer: {waits}") if t)}

    async def open(self, id):
        project = self.found[id].get("projectId") or ""
        p = await asyncio.create_subprocess_exec("open", f"ao://sessions/{quote(project, safe='')}/{quote(id, safe='')}",
                                                 stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE)
        _, err = await p.communicate()
        if p.returncode:
            raise ValueError(err.decode(errors="replace").strip() or f"open ended with {p.returncode}")
        return {"opened": True}

    async def call(self, name, arguments):
        if name not in [t["name"] for t in TOOLS]:
            raise ValueError(f"no tool {name}")
        if "id" in arguments and arguments["id"] not in self.found:
            raise ValueError(f"no session {arguments['id']}")
        return await getattr(self, name)(**arguments)


async def main():
    it, tasks = Orchestrator(), set()

    def write(id, **answer):
        print(json.dumps({"jsonrpc": "2.0", "id": id, **answer}), flush=True)

    async def answer(m):
        method, params = m["method"], m.get("params") or {}
        if method == "initialize":
            write(m["id"], result={"protocolVersion": params.get("protocolVersion"), "capabilities": {"tools": {}},
                                   "serverInfo": {"name": "orchestrator", "version": "1"}})
        elif method == "tools/list":
            write(m["id"], result={"tools": TOOLS})
        elif method == "tools/call":
            try:
                found = await it.call(params["name"], params.get("arguments") or {})
                write(m["id"], result={"content": [{"type": "text", "text": json.dumps(found)}], "structuredContent": found})
            except (aiohttp.ClientError, OSError, TimeoutError, ValueError, KeyError, TypeError) as e:
                write(m["id"], result={"content": [{"type": "text", "text": str(e) or type(e).__name__}], "isError": True})
        else:
            write(m["id"], error={"code": -32601, "message": f"no method {method}"})

    lines = asyncio.StreamReader()
    await asyncio.get_running_loop().connect_read_pipe(lambda: asyncio.StreamReaderProtocol(lines), sys.stdin)
    async with aiohttp.ClientSession() as it.http:
        follow = asyncio.ensure_future(it.follow())
        while line := await lines.readline():
            m = json.loads(line)
            if "id" in m and "method" in m:
                tasks.add(t := asyncio.ensure_future(answer(m)))
                t.add_done_callback(tasks.discard)
        for t in [follow, *tasks]:
            t.cancel()


if __name__ == "__main__":
    asyncio.run(main())
