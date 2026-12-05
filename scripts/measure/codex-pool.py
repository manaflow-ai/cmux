#!/usr/bin/env python3
"""Codex chats as processes against Codex chats as threads of one shared app-server
(cmux-tui/crates/acpmux/src/codex_pool.rs), on the real Codex binary.

Leo, 2026-12-04: "i heard codex's app server stuff and thread unloading we can do more there;
there was some exciting stuff that happened".

The harness of manaflow-ai/prism `scripts/bench-codex-unload-resume.py` (a local mock Responses
provider: no inference, no credentials, a disposable CODEX_HOME, no MCP servers), run through the
two launches acpmux makes:

  own    `codex app-server` per chat over stdio (acpmux before; `ACPMUX_CODEX_POOL=0`)
  pool   `acpmux codex-link -- codex app-server` per chat: a relay to one shared app-server

For each arm: N chats each start a thread and run one real turn, then sit idle (what a chat costs
before acpmux hibernates it: RSS of every process the arm runs, per chat). Hibernate ends every
chat's process (the relay unsubscribes its thread). Wake: R chats start again and resume their
thread (`initialize` + `thread/resume`, timed from the spawn). Duress: N chats idle and attached,
and one live chat running T turns back to back (p50/p95 per turn), then the same with every idle
chat hibernated. Crash (pool): with the N chats idle and attached and the live chat in a turn the
provider holds, `kill -9` the live chat's shared server (the one with 31 idle chats; a server
holds at most 32): the time until the live turn completes again, turns lost, and how many idle
chats then run a turn without an error. Leo, 2026-12-05: "if the shared server crashes does it
really crash tho? and cant we simply have good lifecycles?"

Usage: codex-pool.py --acpmux PATH [--codex codex] [--chats 100] [--resumes 20] [--turns 20]
Lines (stdout), one JSON object each: {"arm": ..., "stage": ..., ...}.
Run: on a fleet Mac with Codex >= 0.174 (cmux34 has it):
  python3 -I scripts/measure/codex-pool.py --acpmux /path/to/acpmux --chats 100
"""
import argparse
import asyncio
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

MAX_BODY = 8 << 20
MARKER = re.compile(r"POOLBENCH_[0-9]+")
SLOW = re.compile(r"POOLSLOW_[0-9]+")


def emit(arm, stage, **fields):
    print(json.dumps({"arm": arm, "stage": stage, **fields}), flush=True)


def rss_kib(pids):
    if not pids:
        return 0
    out = subprocess.run(["ps", "-o", "rss=", "-p", ",".join(map(str, pids))],
                         capture_output=True, text=True).stdout
    return sum(int(x) for x in out.split() if x.isdigit())


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # A zombie child counts as gone.
    try:
        with open(f"/proc/{pid}/stat") as f:
            return f.read().split(") ", 1)[1][:1] != "Z"
    except OSError:
        return True


def pct(values, p):
    values = sorted(values)
    return round(values[min(len(values) - 1, int(p / 100 * len(values)))] * 1000, 1)


def sse(event):
    return f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode()


class Provider:
    def __init__(self):
        self.requests = 0
        self.errors = []
        # A prompt naming POOLSLOW_n is held the first time (until the server is killed).
        self.held = {}

    async def respond(self, reader, writer):
        try:
            await asyncio.wait_for(self.handle(reader, writer), 120)
        except Exception as exc:  # noqa: BLE001 - a bench records, never raises here
            self.errors.append(repr(exc))
        finally:
            writer.close()

    async def handle(self, reader, writer):
        header = await reader.readuntil(b"\r\n\r\n")
        lines = header.decode("latin1").split("\r\n")
        method, path, _ = lines[0].split()
        fields = dict(line.lower().split(":", 1) for line in lines[1:] if ":" in line)
        body = await reader.readexactly(int(fields.get("content-length", "0")))
        if method == "GET":
            return await self.json(writer, {"object": "list", "data": [
                {"id": "mock-model", "object": "model", "created": 0, "owned_by": "fixture"}]})
        if not path.split("?")[0].endswith("/responses"):
            return await self.json(writer, {})
        text = body.decode("utf-8", "replace")
        markers = MARKER.findall(text)
        marker = markers[-1] if markers else "none"
        slow = SLOW.findall(text)
        if slow and slow[-1] not in self.held:
            self.held[slow[-1]] = asyncio.Event()
            self.held[slow[-1]].set()
            await asyncio.sleep(60)
        self.requests += 1
        rid = f"resp_{self.requests}"
        item = {"type": "message", "role": "assistant", "id": f"msg_{self.requests}",
                "content": [{"type": "output_text", "text": marker}]}
        data = sse({"type": "response.created", "response": {"id": rid}})
        data += sse({"type": "response.output_item.done", "item": item})
        data += sse({"type": "response.completed", "response": {"id": rid, "usage": {
            "input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}})
        writer.write(f"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                     f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode() + data)
        await writer.drain()

    @staticmethod
    async def json(writer, value):
        data = json.dumps(value).encode()
        writer.write(f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                     f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode() + data)
        await writer.drain()


class Chat:
    """One chat's harness process (an app-server, or a relay to the shared one)."""

    def __init__(self, proc):
        self.proc = proc
        self.next_id = 0
        self.pending = {}
        self.completed = asyncio.Event()
        self.last_completed = None
        self.reader = asyncio.create_task(self.pump())

    async def pump(self):
        try:
            while line := await self.proc.stdout.readline():
                msg = json.loads(line)
                if "method" in msg and "id" in msg:
                    await self.send({"id": msg["id"], "error": {"code": -32601, "message": "no"}})
                elif "id" in msg:
                    f = self.pending.pop(msg["id"], None)
                    if f and not f.done():
                        f.set_result(msg)
                elif msg.get("method") == "turn/completed":
                    self.last_completed = msg
                    self.completed.set()
        finally:
            for f in self.pending.values():
                if not f.done():
                    f.set_exception(RuntimeError("harness output ended"))

    async def send(self, msg):
        self.proc.stdin.write(json.dumps(msg).encode() + b"\n")
        await self.proc.stdin.drain()

    async def rpc(self, method, params):
        self.next_id += 1
        f = asyncio.get_running_loop().create_future()
        self.pending[self.next_id] = f
        await self.send({"id": self.next_id, "method": method, "params": params})
        msg = await asyncio.wait_for(f, 60)
        if "error" in msg:
            raise RuntimeError(f"{method}: {msg['error']}")
        return msg["result"]

    async def turn(self, tid, marker):
        self.completed.clear()
        await self.rpc("turn/start", {"threadId": tid, "input": [
            {"type": "text", "text": marker, "text_elements": []}]})
        await asyncio.wait_for(self.completed.wait(), 90)
        return self.last_completed["params"]["turn"]

    async def stop(self):
        self.proc.stdin.close()
        try:
            await asyncio.wait_for(self.proc.wait(), 10)
        except asyncio.TimeoutError:
            self.proc.kill()
            await self.proc.wait()
        self.reader.cancel()


class Arm:
    def __init__(self, name, acpmux, codex, env, workspace, tmp):
        self.name, self.acpmux, self.codex = name, acpmux, codex
        self.env, self.workspace, self.tmp = env, workspace, tmp
        self.marker = 0

    def next_marker(self):
        self.marker += 1
        return f"POOLBENCH_{self.marker}"

    async def spawn(self, chat_no, stderr=None):
        env = dict(self.env)
        env.update(ACPMUX_SESSION_ID=f"bench-chat-{chat_no}",
                   ACPMUX_CODEX_POOL_THREAD_ENV="ACPMUX_SESSION_ID")
        if self.name == "own":
            argv = [self.codex, "app-server"]
        else:
            argv = [self.acpmux, "codex-link", "--", self.codex, "app-server"]
        proc = await asyncio.create_subprocess_exec(
            *argv, cwd=self.workspace, env=env, stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE, stderr=stderr or asyncio.subprocess.DEVNULL, limit=MAX_BODY)
        chat = Chat(proc)
        await chat.rpc("initialize", {"clientInfo": {
            "name": "acpmux_pool_bench", "title": "acpmux pool bench", "version": "0.1.0"}})
        await chat.send({"method": "initialized"})
        return chat

    def server_pids(self):
        if self.name == "own":
            return []
        out = subprocess.run(["pgrep", "-f", f"listen unix://{self.tmp}"],
                             capture_output=True, text=True).stdout
        keepers = subprocess.run(["pgrep", "-f", f"codex-pool-serve {self.tmp}"],
                                 capture_output=True, text=True).stdout
        return [int(p) for p in (out + keepers).split()]

    async def run(self, args, provider):
        n = args.chats
        chats, threads = [], []
        # The live chat first: on the pool it shares the first server with 31 idle chats.
        live_err = open(self.tmp / f"{self.name}-live.err", "w+")
        live = await self.spawn(n, stderr=live_err)
        lt = (await live.rpc("thread/start", {"cwd": str(self.workspace), "model": "mock-model",
                                              "approvalPolicy": "never", "sandbox": "read-only"}))["thread"]["id"]
        for i in range(n):
            chat = await self.spawn(i)
            t = await chat.rpc("thread/start", {"cwd": str(self.workspace), "model": "mock-model",
                                                "approvalPolicy": "never", "sandbox": "read-only"})
            tid = t["thread"]["id"]
            await chat.turn(tid, self.next_marker())
            chats.append(chat)
            threads.append(tid)
        await asyncio.sleep(2)
        chat_pids = [c.proc.pid for c in chats]
        total = rss_kib(chat_pids + self.server_pids())
        emit(self.name, "idle_attached", chats=n, total_rss_mib=round(total / 1024, 1),
             per_chat_rss_mib=round(total / 1024 / n, 2),
             harness_rss_p50_kib=int(statistics.median(rss_kib([p]) for p in chat_pids)),
             server_rss_mib=round(rss_kib(self.server_pids()) / 1024, 1))

        # Duress: one live chat runs turns while N chats sit idle and attached.
        lat = []
        for _ in range(args.turns):
            t0 = time.monotonic()
            await live.turn(lt, self.next_marker())
            lat.append(time.monotonic() - t0)
        emit(self.name, "duress_live_turn_with_idle_attached", idle=n,
             turn_p50_ms=pct(lat, 50), turn_p95_ms=pct(lat, 95))

        if self.name == "pool" and args.crash:
            await self.crash(args, provider, live, lt, chats, threads, live_err)

        # Hibernate every idle chat (acpmux ends its harness; the relay unsubscribes).
        t0 = time.monotonic()
        for chat in chats:
            await chat.stop()
        emit(self.name, "hibernate", s=round(time.monotonic() - t0, 2))
        await asyncio.sleep(args.unload_wait)
        emit(self.name, "after_hibernate", total_rss_mib=round(
            rss_kib(self.server_pids() + [live.proc.pid]) / 1024, 1))
        lat = []
        for _ in range(args.turns):
            t0 = time.monotonic()
            await live.turn(lt, self.next_marker())
            lat.append(time.monotonic() - t0)
        emit(self.name, "duress_live_turn_with_idle_hibernated", idle=n,
             turn_p50_ms=pct(lat, 50), turn_p95_ms=pct(lat, 95))

        # Wake: a new harness per chat and `thread/resume`, from the spawn.
        wake = []
        for i, tid in enumerate(threads[: args.resumes]):
            t0 = time.monotonic()
            chat = await self.spawn(i)
            r = await chat.rpc("thread/resume", {"threadId": tid})
            wake.append(time.monotonic() - t0)
            assert r["thread"]["id"] == tid
            await chat.turn(tid, self.next_marker())
            await chat.stop()
        emit(self.name, "wake_to_resumed", count=len(wake),
             p50_ms=pct(wake, 50), p95_ms=pct(wake, 95))
        await live.stop()
        # The shared server outlives its chats (it ends after its idle period): end it, and wait,
        # so it stops writing under the scratch CODEX_HOME before that folder is removed.
        pids = self.server_pids()
        for pid in pids:
            try:
                os.kill(pid, 15)
            except OSError:
                pass
        deadline = time.monotonic() + 10
        while pids and time.monotonic() < deadline:
            pids = [pid for pid in pids if alive(pid)]
            await asyncio.sleep(0.1)


    async def crash(self, args, provider, live, lt, chats, threads, live_err):
        live_err.flush()
        live_err.seek(0)
        found = re.search(r"shared Codex app-server (\S+)", live_err.read())
        assert found, "the live chat is not on a shared server"
        name = found.group(1)
        pids = subprocess.run(["pgrep", "-f", f"listen unix://.*{name}.sock"],
                              capture_output=True, text=True).stdout.split()
        assert len(pids) == 1, pids
        marker = f"POOLSLOW_{self.marker}"
        task = asyncio.create_task(live.turn(lt, f"{self.next_marker()} {marker}"))
        while marker not in provider.held:
            await asyncio.sleep(0.01)
        t0 = time.monotonic()
        os.kill(int(pids[0]), 9)
        lost = 0
        status = None
        try:
            turn = await asyncio.wait_for(task, 60)
            status = turn.get("status")
            lost = 0 if status == "completed" else 1
        except Exception as exc:  # noqa: BLE001 - a hang or a closed chat is a lost turn
            status = repr(exc)
            lost = 1
        recovered = time.monotonic() - t0
        restarted = subprocess.run(["pgrep", "-f", f"listen unix://.*{name}.sock"],
                                   capture_output=True, text=True).stdout.split()
        rejoined = re.findall(r"rejoined the shared Codex app-server in (\d+) ms", open(live_err.name).read())
        # Every idle chat runs a turn: those on the killed server rejoined it without a word.
        ok = failed = 0
        lat = []
        for chat, tid in zip(chats, threads):
            t1 = time.monotonic()
            try:
                turn = await chat.turn(tid, self.next_marker())
                if turn.get("status") == "completed":
                    ok += 1
                    lat.append(time.monotonic() - t1)
                else:
                    failed += 1
            except Exception:  # noqa: BLE001
                failed += 1
        emit(self.name, "crash_kill9_mid_turn", idle=len(chats), chats_on_killed_server=min(len(chats) + 1, 32),
             live_turn=status, turns_lost=lost, recovery_ms=round(recovered * 1000),
             live_rejoin_ms=[int(x) for x in rejoined], server_restarted=bool(restarted) and restarted != pids,
             idle_turns_ok=ok, idle_turns_failed=failed,
             idle_turn_p50_ms=pct(lat, 50) if lat else None)


async def main_async(args):
    with tempfile.TemporaryDirectory(prefix="cxpb-", dir="/tmp", ignore_cleanup_errors=True) as tmp:
        tmp = Path(tmp)
        provider = Provider()
        listener = await asyncio.start_server(provider.respond, "127.0.0.1", 0, backlog=1024)
        port = listener.sockets[0].getsockname()[1]
        home = tmp / "home"
        codex_home = home / ".codex"
        codex_home.mkdir(parents=True)
        workspace = tmp / "w"
        workspace.mkdir()
        (codex_home / "config.toml").write_text(f"""
model = "mock-model"
model_provider = "fixture"
approval_policy = "never"
sandbox_mode = "read-only"
thread_unload_delay_secs = {args.unload_delay}
check_for_update_on_startup = false

[model_providers.fixture]
name = "fixture"
base_url = "http://127.0.0.1:{port}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
supports_websockets = false
requires_openai_auth = false
""")
        env = {k: os.environ[k] for k in ("PATH", "LANG", "USER", "LOGNAME", "TERM") if k in os.environ}
        env.update(HOME=str(home), CODEX_HOME=str(codex_home), TMPDIR=str(tmp),
                   ACPMUX_HOME=str(tmp / "a"), CODEX_APP_SERVER_DISABLE_MANAGED_CONFIG="1",
                   NO_PROXY="127.0.0.1,localhost")
        version = subprocess.check_output([args.codex, "--version"], text=True).strip()
        emit("-", "binary", codex=version, chats=args.chats, host=os.uname().nodename)
        for name in args.arms.split(","):
            await Arm(name, args.acpmux, args.codex, env, workspace, tmp).run(args, provider)
        emit("-", "done", native_turns=provider.requests, provider_errors=provider.errors[:3])
        listener.close()


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--acpmux", required=True)
    p.add_argument("--codex", default="codex")
    p.add_argument("--chats", type=int, default=100)
    p.add_argument("--resumes", type=int, default=20)
    p.add_argument("--turns", type=int, default=20)
    p.add_argument("--arms", default="own,pool")
    p.add_argument("--unload-delay", type=int, default=1,
                   help="thread_unload_delay_secs (Codex's default is 60)")
    p.add_argument("--unload-wait", type=float, default=3.0)
    p.add_argument("--no-crash", dest="crash", action="store_false",
                   help="skip the kill -9 stage")
    args = p.parse_args()
    args.codex = shutil.which(args.codex) or sys.exit("codex not found")
    asyncio.run(main_async(args))


if __name__ == "__main__":
    main()
