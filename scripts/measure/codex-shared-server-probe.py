#!/usr/bin/env python3
"""What a shared `codex app-server --listen unix://PATH` gives each connection, on the real binary
(the facts cmux-tui/crates/acpmux/src/codex_pool.rs builds on).

Leo, 2026-12-04: "i heard codex's app server stuff and thread unloading we can do more there".

A local mock Responses provider (no inference, no credentials, a disposable CODEX_HOME) answers a
"RUN:<cmd>" prompt with one `exec_command` call. Stages (stdout, one JSON line each):
  turns        each connection's thread runs its own command: its `shell_environment_policy.set`
               (per-thread env) and cwd, and the server's own env
  isolation    which notifications about one connection's thread reach the other
  approvals    which connection gets an approval request of an `untrusted` thread
  unload_on_disconnect  a closed connection's thread unloads (`thread_unload_delay_secs = 1`)
  wake_via_proxy / resume_with_config  a resume does not keep a start's config; one that sends it does
  many_*       N connections with one thread each: server RSS per chat, unload, wake p50/p95
Run: python3 -I scripts/measure/codex-shared-server-probe.py codex [N]   (a Mac with Codex >= 0.174)
"""
import asyncio, base64, struct, json, os, re, shutil, subprocess, sys, tempfile, time
from pathlib import Path
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

MAX_BODY = 8 << 20


def rss(pid):
    try:
        return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip())
    except Exception:
        return None


def sse(ev):
    return f"event: {ev['type']}\ndata: {json.dumps(ev)}\n\n".encode()


class Provider:
    def __init__(self):
        self.tools = None
        self.outputs = []
        self.errors = []
        self.n = 0

    async def respond(self, reader, writer):
        try:
            await asyncio.wait_for(self.handle(reader, writer), 60)
        except Exception as e:
            self.errors.append(repr(e))
        finally:
            writer.close()

    async def handle(self, reader, writer):
        header = await reader.readuntil(b"\r\n\r\n")
        lines = header.decode("latin1").split("\r\n")
        method, path, _ = lines[0].split()
        fields = dict(l.lower().split(":", 1) for l in lines[1:] if ":" in l)
        body = await reader.readexactly(int(fields.get("content-length", "0")))
        if method == "GET":
            return await self.json(writer, {"object": "list", "data": [{"id": "mock-model", "object": "model", "created": 0, "owned_by": "x"}]})
        if not path.split("?")[0].endswith("/responses"):
            return await self.json(writer, {})
        req = json.loads(body)
        self.n += 1
        self.tools = [t.get("name") or t.get("type") for t in req.get("tools", [])]
        items = req.get("input", [])
        last = items[-1] if items else {}
        rid = f"resp_{self.n}"
        out = sse({"type": "response.created", "response": {"id": rid}})
        if last.get("type") == "function_call_output":
            o = last.get("output")
            self.outputs.append(o if isinstance(o, str) else json.dumps(o))
            item = {"type": "message", "role": "assistant", "id": f"msg_{self.n}", "content": [{"type": "output_text", "text": "done"}]}
        else:
            text = json.dumps(last)
            m = re.search(r"RUN:([^\"]+)", text)
            if m:
                cmd = m.group(1).replace("\\u0024", "$")
                if "exec_command" in self.tools:
                    item = {"type": "function_call", "id": f"fc_{self.n}", "call_id": f"call_{self.n}", "name": "exec_command", "arguments": json.dumps({"cmd": cmd})}
                else:
                    item = {"type": "function_call", "id": f"fc_{self.n}", "call_id": f"call_{self.n}", "name": "shell", "arguments": json.dumps({"command": ["bash", "-lc", cmd]})}
            else:
                item = {"type": "message", "role": "assistant", "id": f"msg_{self.n}", "content": [{"type": "output_text", "text": "ok"}]}
        out += sse({"type": "response.output_item.done", "item": item})
        out += sse({"type": "response.completed", "response": {"id": rid, "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}})
        writer.write(f"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {len(out)}\r\nConnection: close\r\n\r\n".encode() + out)
        await writer.drain()

    @staticmethod
    async def json(writer, v):
        d = json.dumps(v).encode()
        writer.write(f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {len(d)}\r\nConnection: close\r\n\r\n".encode() + d)
        await writer.drain()


class Client:
    def __init__(self, name, proc):
        self.name, self.proc = name, proc
        self.next_id = 0
        self.pending = {}
        self.notes = []
        self.requests = []
        self.done = {}
        self.ev = asyncio.Event()
        self.task = asyncio.create_task(self.pump())

    async def send(self, m):
        self.proc.stdin.write(json.dumps(m).encode() + b"\n")
        await self.proc.stdin.drain()

    async def pump(self):
        try:
            while line := await self.proc.stdout.readline():
                m = json.loads(line)
                if "method" in m and "id" in m:
                    self.requests.append(m)
                    await self.send({"id": m["id"], "result": {"decision": "accept"}})
                elif "id" in m:
                    f = self.pending.get(m["id"])
                    if f and not f.done():
                        f.set_result(m)
                else:
                    self.notes.append(m)
                    if m.get("method") == "turn/completed":
                        self.done[m["params"]["threadId"]] = m["params"]["turn"]
                        self.ev.set()
        finally:
            for f in self.pending.values():
                if not f.done():
                    f.set_exception(RuntimeError(f"{self.name} reader ended"))

    async def rpc(self, method, params):
        self.next_id += 1
        i = self.next_id
        f = asyncio.get_running_loop().create_future()
        self.pending[i] = f
        await self.send({"id": i, "method": method, "params": params})
        m = await asyncio.wait_for(f, 45)
        self.pending.pop(i, None)
        if "error" in m:
            raise RuntimeError(f"{method}: {m['error']}")
        return m["result"]

    async def turn(self, tid, text):
        self.done.pop(tid, None)
        await self.rpc("turn/start", {"threadId": tid, "input": [{"type": "text", "text": text, "text_elements": []}]})
        t0 = time.monotonic()
        while tid not in self.done:
            self.ev.clear()
            if time.monotonic() - t0 > 60:
                raise TimeoutError("turn")
            try:
                await asyncio.wait_for(self.ev.wait(), 1)
            except asyncio.TimeoutError:
                pass
        return self.done[tid]


class WS:
    """Minimal WebSocket client over a Unix socket, shaped like a subprocess's stdin/stdout."""
    def __init__(self, r, w):
        self.r, self.w = r, w
        self.buf = []
        self.pid = None
        self.stdin = self
        self.stdout = self
        self.proc_closed = False

    @classmethod
    async def open(cls, sock):
        r, w = await asyncio.open_unix_connection(sock, limit=MAX_BODY)
        key = base64.b64encode(os.urandom(16)).decode()
        w.write(f"GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n".encode())
        await w.drain()
        head = await r.readuntil(b"\r\n\r\n")
        if b" 101 " not in head.split(b"\r\n")[0]:
            raise RuntimeError(head[:200])
        return cls(r, w)

    def write(self, data):
        payload = data.rstrip(b"\n")
        mask = os.urandom(4)
        n = len(payload)
        hdr = bytes([0x81])
        if n < 126: hdr += bytes([0x80 | n])
        elif n < 65536: hdr += bytes([0x80 | 126]) + struct.pack(">H", n)
        else: hdr += bytes([0x80 | 127]) + struct.pack(">Q", n)
        self.w.write(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    async def drain(self):
        await self.w.drain()

    async def readline(self):
        msg = b""
        while True:
            try:
                h = await self.r.readexactly(2)
            except asyncio.IncompleteReadError:
                return b""
            op, n = h[0] & 0x0F, h[1] & 0x7F
            if n == 126: n = struct.unpack(">H", await self.r.readexactly(2))[0]
            elif n == 127: n = struct.unpack(">Q", await self.r.readexactly(8))[0]
            data = await self.r.readexactly(n)
            if op == 8:
                return b""
            if op == 9:
                continue
            msg += data
            if h[0] & 0x80 and op in (0, 1, 2):
                return msg + b"\n"

    def close(self):
        self.w.close()

    def kill(self):
        self.w.close()

    async def wait(self):
        return 0


async def connect(binary, env, sock, name, cwd):
    t0 = time.monotonic()
    p = await WS.open(sock)
    c = Client(name, p)
    await c.rpc("initialize", {"clientInfo": {"name": "acpmux_probe", "title": "probe", "version": "0.1"}, "capabilities": {"experimentalApi": True}})
    await c.send({"method": "initialized"})
    return c, time.monotonic() - t0


async def close(c):
    c.proc.stdin.close()
    try:
        await asyncio.wait_for(c.proc.wait(), 5)
    except asyncio.TimeoutError:
        c.proc.kill()
    c.task.cancel()


async def loaded(c):
    return set((await c.rpc("thread/loaded/list", {}))["data"])


def out(stage, **kw):
    print(json.dumps({"stage": stage, **kw}), flush=True)


async def main(binary, n):
    tmp = Path(tempfile.mkdtemp(prefix="cx-pool-probe-"))
    home = tmp / "home"; ch = home / ".codex"; ch.mkdir(parents=True)
    wa = tmp / "wa"; wb = tmp / "wb"; wa.mkdir(); wb.mkdir()
    prov = Provider()
    srv = await asyncio.start_server(prov.respond, "127.0.0.1", 0, backlog=512)
    port = srv.sockets[0].getsockname()[1]
    (ch / "config.toml").write_text(f"""
model = "mock-model"
model_provider = "fx"
approval_policy = "never"
sandbox_mode = "danger-full-access"
thread_unload_delay_secs = 1
check_for_update_on_startup = false
[model_providers.fx]
name = "fx"
base_url = "http://127.0.0.1:{port}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
supports_websockets = false
requires_openai_auth = false
""")
    env = {k: os.environ[k] for k in ("PATH", "LANG", "USER", "LOGNAME", "TERM") if k in os.environ}
    env.update(HOME=str(home), CODEX_HOME=str(ch), TMPDIR=str(tmp), CODEX_APP_SERVER_DISABLE_MANAGED_CONFIG="1", NO_PROXY="127.0.0.1,localhost", SERVER_ONLY="server")
    sock = str(tmp / "s.sock")
    err = (tmp / "server.err").open("wb")
    t0 = time.monotonic()
    server = await asyncio.create_subprocess_exec(binary, "app-server", "--listen", f"unix://{sock}", env=env, cwd=str(tmp), stdin=asyncio.subprocess.DEVNULL, stdout=err, stderr=err)
    while not os.path.exists(sock):
        await asyncio.sleep(0.02)
        if time.monotonic() - t0 > 20:
            raise SystemExit("no socket")
    out("server_up", s=round(time.monotonic() - t0, 3), rss_kib=rss(server.pid))
    try:
        a, ta = await connect(binary, env, sock, "A", str(wa))
        b, tb = await connect(binary, env, sock, "B", str(wb))
        out("connected", a_s=round(ta, 3), b_s=round(tb, 3), server_rss_kib=rss(server.pid))
        ta_ = (await a.rpc("thread/start", {"cwd": str(wa), "config": {"shell_environment_policy": {"set": {"CHAT_TAG": "alpha"}}}}))["thread"]["id"]
        tb_ = (await b.rpc("thread/start", {"cwd": str(wb), "config": {"shell_environment_policy": {"set": {"CHAT_TAG": "beta"}}}}))["thread"]["id"]
        ra = await a.turn(ta_, "RUN:echo tag=$CHAT_TAG pwd=$(pwd) srv=$SERVER_ONLY")
        rb = await b.turn(tb_, "RUN:echo tag=$CHAT_TAG pwd=$(pwd) srv=$SERVER_ONLY")
        out("turns", a=ra.get("status"), b=rb.get("status"), outputs=prov.outputs, tools=prov.tools[:12] if prov.tools else None)
        a_foreign = [m["method"] for m in a.notes if tb_ in json.dumps(m.get("params", {}))]
        b_foreign = [m["method"] for m in b.notes if m.get("params", {}).get("threadId") == ta_]
        out("isolation", a_foreign=a_foreign, a_thread_started=[m["params"]["thread"].get("id")==tb_ for m in a.notes if m.get("method")=="thread/started"], a_saw_b=len(a_foreign), b_saw_a=len(b_foreign), a_notes=len(a.notes), b_notes=len(b.notes))
        # approvals: a's thread asks; only a's connection gets the request
        na, nb = len(a.requests), len(b.requests)
        tap = (await a.rpc("thread/start", {"cwd": str(wa), "approvalPolicy": "untrusted", "sandbox": "read-only"}))["thread"]["id"]
        await a.turn(tap, "RUN:touch approved_file")
        out("approvals", a_got=[m["method"] for m in a.requests[na:]], b_got=[m["method"] for m in b.requests[nb:]])
        # disconnect A without unsubscribe: does its thread unload?
        await close(a)
        t1 = time.monotonic()
        while ta_ in await loaded(b):
            await asyncio.sleep(0.1)
            if time.monotonic() - t1 > 20:
                break
        out("unload_on_disconnect", unloaded=ta_ not in await loaded(b), after_s=round(time.monotonic() - t1, 2), b_still_loaded=tb_ in await loaded(b))
        # wake A: new proxy + resume, env preserved?
        t2 = time.monotonic()
        a2, _ = await connect(binary, env, sock, "A2", str(wa))
        r = await a2.rpc("thread/resume", {"threadId": ta_})
        wake = time.monotonic() - t2
        ra2 = await a2.turn(ta_, "RUN:echo tag=$CHAT_TAG pwd=$(pwd)")
        out("wake_via_proxy", s=round(wake, 3), cwd=r.get("cwd"), outputs=prov.outputs[-1:])
        await a2.rpc("thread/unsubscribe", {"threadId": ta_})
        # resume with config overrides re-given
        r = await a2.rpc("thread/resume", {"threadId": ta_, "config": {"shell_environment_policy": {"set": {"CHAT_TAG": "alpha2"}}}})
        await a2.turn(ta_, "RUN:echo tag=$CHAT_TAG")
        out("resume_with_config", outputs=prov.outputs[-1:])
        # many idle chats: n proxies each with one thread, then disconnect
        base = rss(server.pid)
        cs = []
        tids = []
        for i in range(n):
            c, _ = await connect(binary, env, sock, f"C{i}", str(wa))
            t = (await c.rpc("thread/start", {"cwd": str(wa)}))["thread"]["id"]
            await c.turn(t, "hello")
            cs.append(c); tids.append(t)
        prx = [0]
        out("many_connected", n=n, server_rss_kib=rss(server.pid), server_growth_kib_per_chat=round(((rss(server.pid) or 0) - (base or 0)) / n, 1), proxy_rss_kib_p50=sorted(prx)[len(prx) // 2])
        for c in cs:
            await close(c)
        t3 = time.monotonic()
        while set(tids) & await loaded(b):
            await asyncio.sleep(0.2)
            if time.monotonic() - t3 > 30:
                break
        out("many_unloaded", left=len(set(tids) & await loaded(b)), s=round(time.monotonic() - t3, 2), server_rss_kib=rss(server.pid))
        waits = []
        for t in tids[:20]:
            t4 = time.monotonic()
            c, _ = await connect(binary, env, sock, "W", str(wa))
            await c.rpc("thread/resume", {"threadId": t})
            waits.append(time.monotonic() - t4)
            await close(c)
        waits.sort()
        out("wake_proxy_resume", p50_ms=round(waits[len(waits) // 2] * 1000, 1), p95_ms=round(waits[int(len(waits) * .95) - 1] * 1000, 1))
        out("provider", errors=prov.errors[:3])
    finally:
        server.terminate()
        await server.wait()
        err.close()
        safe_print((tmp / "server.err").read_text(errors="replace")[-1500:], file=sys.stderr)


if __name__ == "__main__":
    asyncio.run(main(shutil.which(sys.argv[1] if len(sys.argv) > 1 else "codex"), int(sys.argv[2]) if len(sys.argv) > 2 else 20))
