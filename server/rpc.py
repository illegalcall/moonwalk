"""JSON-RPC over the stdio of a child process, one message per line."""
import asyncio
import json
import os


class RPCError(RuntimeError):
    def __init__(self, message, data=None):
        super().__init__(message)
        self.data = data if isinstance(data, dict) else {}  # the error's data, as the process sent it


class RPC:
    """Responses resolve request(); notifications go to the `events` queue, which gets None when the process exits.
    `on_request(method, params)` returns the result for a request the process makes, or None to refuse it."""

    def __init__(self, proc, name, on_request=lambda method, params: None):
        self.proc, self.name, self.on_request = proc, name, on_request
        self.events = asyncio.Queue()
        self.pending = {}
        self.next_id = 0
        self.reader = asyncio.ensure_future(self.read())

    @classmethod
    async def launch(cls, argv, env, name, cwd=None, **kw):
        proc = await asyncio.create_subprocess_exec(*argv, env=env, stdin=asyncio.subprocess.PIPE,
                                                    stdout=asyncio.subprocess.PIPE, limit=1 << 24, cwd=cwd)
        return cls(proc, name, **kw)

    @property
    def returncode(self):
        return self.proc.returncode

    def terminate(self):
        if self.proc.returncode is None:
            self.proc.terminate()

    async def wait(self):
        await self.proc.wait()
        await self.reader

    def write(self, msg):
        self.proc.stdin.write((json.dumps({"jsonrpc": "2.0", **msg}) + "\n").encode())

    def notify(self, method, params):
        self.write({"method": method, "params": params})

    async def request(self, method, params, timeout=None):
        self.next_id += 1
        i, fut = self.next_id, asyncio.get_running_loop().create_future()
        self.pending[i] = fut
        try:
            self.write({"id": i, "method": method, "params": params})
            await self.proc.stdin.drain()
            return await asyncio.wait_for(fut, timeout)
        except TimeoutError:
            raise RPCError(f"{self.name} {method} timed out") from None
        except ConnectionError:
            raise RPCError(f"{self.name} exited") from None
        finally:
            self.pending.pop(i, None)

    async def read(self):
        while line := await self.proc.stdout.readline():
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if not isinstance(m, dict):
                continue
            if "method" in m and "id" in m:
                result = self.on_request(m["method"], m.get("params") or {})
                self.write({"id": m["id"], "result": result} if result is not None else
                           {"id": m["id"], "error": {"code": -32601, "message": "unsupported"}})
            elif "method" in m:
                self.events.put_nowait(m)
            elif (fut := self.pending.get(m.get("id"))) and not fut.done():
                if "error" in m:
                    fut.set_exception(RPCError(f"{self.name}: {error_text(m['error'])}", (m["error"] or {}).get("data")))
                else:
                    fut.set_result(m.get("result") or {})
        code = await self.proc.wait()
        for fut in self.pending.values():
            if not fut.done():
                fut.set_exception(RPCError(f"{self.name} exited with code {code}"))
        self.events.put_nowait(None)


def child_env(*drop):
    """This environment without the named variables and without OTEL_*, which would export the agent's prompts."""
    return {k: v for k, v in os.environ.items() if k not in drop and not k.startswith("OTEL_")}


def error_text(error):
    data = error.get("data")
    return str((data.get("message") if isinstance(data, dict) else None) or error.get("message") or error)
