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
TOOL = re.compile(r"POOLTOOL_[0-9]+")


def emit(arm, stage, **fields):
    print(json.dumps({"arm": arm, "stage": stage, **fields}), flush=True)


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_PAGE_KIB = os.sysconf("SC_PAGESIZE") // 1024 if hasattr(os, "sysconf") else 4
_CLK_TCK = float(os.sysconf("SC_CLK_TCK")) if hasattr(os, "sysconf") else 100.0


def _ps_is_system() -> bool:
    ps_bin = shutil.which("ps")
    return ps_bin in ("/bin/ps", "/usr/bin/ps")


def _pgrep_is_system() -> bool:
    pgrep_bin = shutil.which("pgrep")
    return pgrep_bin in ("/bin/pgrep", "/usr/bin/pgrep")


def _linux_pgrep_f(patterns, prefilters=(), proc: str = "/proc") -> list[int]:
    my_pid = os.getpid()
    found: list[int] = []
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                pid = int(name)
                if pid == my_pid:
                    continue
                try:
                    fd = os.open(f"{proc}/{name}/cmdline", os.O_RDONLY)
                    try:
                        raw = os.read(fd, 65536)
                    finally:
                        os.close(fd)
                except OSError:
                    continue
                if not raw:
                    continue
                if prefilters and not any(pf in raw for pf in prefilters):
                    continue
                cmd = raw.rstrip(b"\x00").replace(b"\x00", b" ")
                if any(pat.search(cmd) for pat in patterns):
                    found.append(pid)
    except OSError:
        return []
    found.sort()
    return found


def _linux_ppid(pid: int, proc: str = "/proc") -> int:
    try:
        fd = os.open(f"{proc}/{pid}/stat", os.O_RDONLY)
        try:
            raw = os.read(fd, 4096)
        finally:
            os.close(fd)
    except OSError:
        return 0
    rparen = raw.rfind(b")")
    if rparen < 0:
        return 0
    fields = raw[rparen + 2:].split()
    if len(fields) < 2:
        return 0
    try:
        return int(fields[1])
    except ValueError:
        return 0


def _pgrep_sock_pids(name: str) -> list[int]:
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN and _pgrep_is_system():
        pat = re.compile(rb"listen unix://.*" + re.escape(name.encode("utf-8")) + rb"\.sock")
        return _linux_pgrep_f((pat,), (b"listen", name.encode("utf-8")))
    out = subprocess.run(["pgrep", "-f", f"listen unix://.*{name}.sock"],
                         capture_output=True, text=True, timeout=15).stdout
    return [int(p) for p in out.split() if p.isdigit()]


def _linux_rss_kib(pids, proc: str = "/proc") -> int:
    total = 0
    for pid in pids:
        try:
            with open(f"{proc}/{pid}/statm", "r", encoding="ascii") as fh:
                parts = fh.read().split()
            if len(parts) >= 2 and parts[1].isdigit():
                total += int(parts[1]) * _PAGE_KIB
        except OSError:
            pass
    return total


def _linux_cpu_s(pids, proc: str = "/proc") -> float:
    total = 0.0
    for pid in pids:
        try:
            with open(f"{proc}/{pid}/stat", "rb") as fh:
                raw = fh.read()
            rparen = raw.rfind(b")")
            if rparen < 0:
                continue
            fields = raw[rparen + 2:].split()
            if len(fields) >= 13:
                total += (int(fields[11]) + int(fields[12])) / _CLK_TCK
        except (OSError, ValueError):
            pass
    return total


def rss_kib(pids):
    if not pids:
        return 0
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN and _ps_is_system():
        return _linux_rss_kib(pids)
    out = subprocess.run(["ps", "-o", "rss=", "-p", ",".join(map(str, pids))],
                         capture_output=True, text=True, timeout=10).stdout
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


def cpu_s(pids):
    """CPU seconds (user + system) the processes used so far."""
    if not pids:
        return 0.0
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN and _ps_is_system():
        return _linux_cpu_s(pids)
    out = subprocess.run(["ps", "-o", "time=", "-p", ",".join(map(str, pids))],
                         capture_output=True, text=True, timeout=10).stdout
    total = 0.0
    for t in out.split():
        days, _, hms = t.rpartition("-")
        parts = [float(x) for x in hms.split(":")]
        while len(parts) < 3:
            parts.insert(0, 0.0)
        total += (int(days) if days else 0) * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]
    return total


def pct(values, p):
    values = sorted(values)
    return round(values[min(len(values) - 1, int(p / 100 * len(values)))] * 1000, 1)


def sse(event):
    return f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode()


class Provider:
    def __init__(self):
        self.requests = 0
        self.errors = []
        # A prompt naming POOLSLOW_n is held the first time, until released or 60 s.
        self.held = {}
        self.release = {}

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
            self.held[slow[-1]] = time.monotonic()
            release = self.release.setdefault(slow[-1], asyncio.Event())
            try:
                await asyncio.wait_for(release.wait(), 60)
            except asyncio.TimeoutError:
                pass
        # A prompt naming POOLTOOL_n (as its last input) runs `sleep 30` through the shell tool.
        try:
            req = json.loads(body)
        except ValueError:
            req = {}
        items = req.get("input") or []
        last = items[-1] if items else {}
        tools = [t.get("name") or t.get("type") for t in req.get("tools", [])]
        if last.get("type") != "function_call_output" and TOOL.search(json.dumps(last)):
            self.requests += 1
            rid = f"resp_{self.requests}"
            name = "exec_command" if "exec_command" in tools else "shell"
            args = {"cmd": "sleep 30"} if name == "exec_command" else {"command": ["sleep", "30"]}
            item = {"type": "function_call", "id": f"fc_{self.requests}", "call_id": f"call_{self.requests}",
                    "name": name, "arguments": json.dumps(args)}
            data = sse({"type": "response.created", "response": {"id": rid}})
            data += sse({"type": "response.output_item.done", "item": item})
            data += sse({"type": "response.completed", "response": {"id": rid, "usage": {
                "input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}})
            writer.write(f"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                         f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode() + data)
            await writer.drain()
            return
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
        self.started = []
        self.tool_started = asyncio.Event()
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
                elif msg.get("method") == "item/started":
                    kind = (msg.get("params") or {}).get("item", {}).get("type")
                    self.started.append(kind)
                    if kind == "commandExecution":
                        self.tool_started.set()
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

    async def turn(self, tid, marker, **extra):
        self.completed.clear()
        await self.rpc("turn/start", {"threadId": tid, "input": [
            {"type": "text", "text": marker, "text_elements": []}], **extra})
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

    async def spawn(self, chat_no, stderr=None, codex=None, extra_env=None):
        env = dict(self.env)
        env.update(extra_env or {})
        env.update(ACPMUX_SESSION_ID=f"bench-chat-{chat_no}",
                   ACPMUX_CODEX_POOL_THREAD_ENV="ACPMUX_SESSION_ID")
        if self.name == "own":
            argv = [self.codex, "app-server"]
        else:
            argv = [self.acpmux, "codex-link", "--", codex or self.codex, "app-server"]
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
        if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN and _pgrep_is_system():
            tmp_b = os.fsencode(str(self.tmp))
            p1 = re.compile(rb"listen unix://" + re.escape(tmp_b))
            p2 = re.compile(rb"codex-pool-serve " + re.escape(tmp_b))
            return _linux_pgrep_f((p1, p2), (tmp_b,))
        out = subprocess.run(["pgrep", "-f", f"listen unix://{self.tmp}"],
                             capture_output=True, text=True, timeout=15).stdout
        keepers = subprocess.run(["pgrep", "-f", f"codex-pool-serve {self.tmp}"],
                                 capture_output=True, text=True, timeout=15).stdout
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
        load0, cpu0 = os.getloadavg()[0], cpu_s(self.server_pids())
        for _ in range(args.turns):
            t0 = time.monotonic()
            await live.turn(lt, self.next_marker())
            lat.append(time.monotonic() - t0)
        emit(self.name, "duress_live_turn_with_idle_attached", idle=n,
             turn_p50_ms=pct(lat, 50), turn_p95_ms=pct(lat, 95), turn_max_ms=pct(lat, 100),
             turns_ms=[round(x * 1000) for x in lat], load1=[round(load0, 1), round(os.getloadavg()[0], 1)],
             cpus=os.cpu_count(), server_cpu_s=round(cpu_s(self.server_pids()) - cpu0, 2))

        # A Codex that cannot serve the pool keeps an app-server per chat: no shared server runs.
        pooled = bool(self.server_pids()) if self.name == "pool" else False
        if self.name == "pool":
            emit(self.name, "pooled", pooled=pooled, servers=len(self.server_pids()) // 2)
        if not pooled:
            pass
        elif self.name == "pool" and args.crash:
            await self.crash(args, provider, live, lt, chats, threads, live_err)
        if pooled and args.upgrade:
            await self.upgrade(args, provider)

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


    @staticmethod
    def native_pid(name):
        """The shared server's own process: npm's `codex` may be a node launcher whose child, the
        native server, has the same command line; a crash is the native server's."""
        pids = _pgrep_sock_pids(name)
        parents = {}
        use_proc = sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN and _ps_is_system()
        for pid in pids:
            if use_proc:
                parents[pid] = _linux_ppid(pid)
            else:
                out = subprocess.run(["ps", "-o", "ppid=", "-p", str(pid)],
                                     capture_output=True, text=True, timeout=15).stdout
                parents[pid] = int(out.strip() or 0)
        parent_set = set(parents.values())
        leaves = [p for p in pids if p not in parent_set]
        assert len(leaves) == 1, (pids, parents)
        return leaves[0]

    async def crash(self, args, provider, live, lt, chats, threads, live_err):
        live_err.flush()
        live_err.seek(0)
        found = re.search(r"shared Codex app-server (\S+)", live_err.read())
        assert found, "the live chat is not on a shared server"
        name = found.group(1)
        pids = [str(self.native_pid(name))]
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
        restarted = [str(p) for p in _pgrep_sock_pids(name)]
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

        # A turn that had started a command when the server is killed ends as failed, with why,
        # and the chat's next turn runs.
        pids = [str(self.native_pid(name))]
        live.tool_started.clear()
        task = asyncio.create_task(live.turn(lt, f"{self.next_marker()} POOLTOOL_{self.marker}",
                                             sandboxPolicy={"type": "dangerFullAccess"}))
        await asyncio.wait_for(live.tool_started.wait(), 60)
        t0 = time.monotonic()
        os.kill(int(pids[0]), 9)
        try:
            turn = await asyncio.wait_for(task, 60)
            status, why = turn.get("status"), (turn.get("error") or {}).get("message", "")
        except Exception as exc:  # noqa: BLE001 - a hang is what this stage must never see
            status, why = repr(exc), ""
        ended = time.monotonic() - t0
        try:
            nxt = (await live.turn(lt, self.next_marker())).get("status")
        except Exception as exc:  # noqa: BLE001
            nxt = repr(exc)
        emit(self.name, "crash_kill9_after_tool", live_turn=status, ended_ms=round(ended * 1000),
             says_restarted="restarted" in why, next_turn=nxt)

    async def upgrade(self, args, provider):
        """Upgrade Codex under a running turn: the turn finishes on the old server, new and woken
        chats go to a server of the new binary, and the old one ends once idle."""
        bin_dir = self.tmp / "upgrade-bin"
        bin_dir.mkdir(exist_ok=True)
        wrapper = bin_dir / "codex"
        real = shutil.which(self.codex) or self.codex

        def install(version):
            new = bin_dir / "codex.new"
            new.write_text(f"#!/bin/sh\n# {version}\nexec {real} \"$@\"\n")
            new.chmod(0o755)
            os.replace(new, wrapper)

        def server_of(err):
            err.flush()
            found = re.search(r"shared Codex app-server (\S+)", open(err.name).read())
            return found.group(1) if found else None

        def pid_of(name):
            out = _pgrep_sock_pids(name)
            return out[0] if out else None

        idle_env = {"ACPMUX_CODEX_POOL_SERVER_IDLE_SECS": "4"}
        install("v1")
        err_a = open(self.tmp / "upgrade-a.err", "w")
        a = await self.spawn(9001, stderr=err_a, codex=str(wrapper), extra_env=idle_env)
        ta = (await a.rpc("thread/start", {"cwd": str(self.workspace), "model": "mock-model",
                                           "approvalPolicy": "never", "sandbox": "read-only"}))["thread"]["id"]
        old = server_of(err_a)
        old_pid = pid_of(old)
        marker = f"POOLSLOW_{self.marker}"
        task = asyncio.create_task(a.turn(ta, f"{self.next_marker()} {marker}"))
        while marker not in provider.held:
            await asyncio.sleep(0.01)
        install("v2")
        err_b = open(self.tmp / "upgrade-b.err", "w")
        b = await self.spawn(9002, stderr=err_b, codex=str(wrapper), extra_env=idle_env)
        tb = (await b.rpc("thread/start", {"cwd": str(self.workspace), "model": "mock-model",
                                           "approvalPolicy": "never", "sandbox": "read-only"}))["thread"]["id"]
        new = server_of(err_b)
        provider.release.setdefault(marker, asyncio.Event()).set()
        a_turn = (await asyncio.wait_for(task, 60)).get("status")
        b_turn = (await b.turn(tb, self.next_marker())).get("status")
        old_alive_during_turn = pid_of(old) == old_pid
        # A goes idle (hibernate) and wakes: on the new binary's server, with its thread.
        await a.stop()
        err_a2 = open(self.tmp / "upgrade-a2.err", "w")
        a2 = await self.spawn(9001, stderr=err_a2, codex=str(wrapper), extra_env=idle_env)
        t_wake = time.monotonic()
        r = await a2.rpc("thread/resume", {"threadId": ta})
        wake_ms = round((time.monotonic() - t_wake) * 1000)
        woke_on = server_of(err_a2)
        a2_turn = (await a2.turn(ta, self.next_marker())).get("status")
        t0 = time.monotonic()
        while pid_of(old) and time.monotonic() - t0 < 60:
            await asyncio.sleep(0.5)
        emit(self.name, "upgrade_drain", new_chat_on_new_server=new != old and new is not None,
             running_turn_on_old=a_turn, old_server_kept_through_turn=old_alive_during_turn,
             new_server_turn=b_turn, woken_chat_on_new_server=woke_on == new,
             woken_thread=r["thread"]["id"] == ta, woken_resume_ms=wake_ms, woken_turn=a2_turn,
             old_server_ended_after_idle_s=round(time.monotonic() - t0, 1) if not pid_of(old) else None)
        await a2.stop()
        await b.stop()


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
    p.add_argument("--unload-wait", type=float, default=7.0,
                   help="seconds after hibernate (a pooled server unloads after 5 s)")
    p.add_argument("--no-crash", dest="crash", action="store_false",
                   help="skip the kill -9 stages")
    p.add_argument("--no-upgrade", dest="upgrade", action="store_false",
                   help="skip the upgrade drain stage")
    args = p.parse_args()
    args.codex = shutil.which(args.codex) or sys.exit("codex not found")
    asyncio.run(main_async(args))


if __name__ == "__main__":
    main()
