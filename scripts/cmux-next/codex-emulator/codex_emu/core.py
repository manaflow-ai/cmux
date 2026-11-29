"""The emulator's engine: a seeded random source, a single-threaded event loop, and turn tasks.

One process can carry many sessions at once (acpmux may run several on one connection), so
nothing here blocks: a turn is a generator that yields `Sleep(seconds)` or `Answer(request id)`,
and the loop resumes it when its timer is due or its answer arrives. No threads, no polling:
the loop sleeps in `select` until the next timer or the next line on stdin.
"""
from __future__ import annotations

import heapq
import os
import select
import sys
import time

MASK = (1 << 64) - 1


def fnv64(text):
    """A stable 64-bit hash of `text` (FNV-1a): the same seed on every Python and machine."""
    h = 0xCBF29CE484222325
    for b in text.encode("utf-8"):
        h = ((h ^ b) * 0x100000001B3) & MASK
    return h


class Rng:
    """splitmix64: deterministic for a seed string, and cheap (no `random`, no hashlib)."""

    def __init__(self, seed):
        self.state = fnv64(str(seed))

    def next64(self):
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK
        return z ^ (z >> 31)

    def random(self):
        return (self.next64() >> 11) / float(1 << 53)

    def randint(self, lo, hi):
        """An int in [lo, hi]."""
        if hi <= lo:
            return lo
        return lo + self.next64() % (hi - lo + 1)

    def uniform(self, lo, hi):
        return lo + (hi - lo) * self.random()

    def chance(self, p):
        return self.random() < p

    def choice(self, seq):
        return seq[self.next64() % len(seq)]

    def hex(self, n):
        out = ""
        while len(out) < n:
            out += "%016x" % self.next64()
        return out[:n]

    def fork(self, label):
        """A child source for one part of a turn (a subagent), stable whatever the parent draws later."""
        return Rng("%d:%s" % (self.state, label))


def uuid_like(rng):
    """A UUID-shaped id (version 7 layout: time first), as Codex names its threads."""
    ms = int(time.time() * 1000)
    h = rng.hex(20)
    return "%08x-%04x-7%s-%s-%s" % (ms >> 16, ms & 0xFFFF, h[:3], "8" + h[3:6], h[6:18])


class Sleep:
    __slots__ = ("seconds",)

    def __init__(self, seconds):
        self.seconds = max(0.0, seconds)


class Answer:
    """Wait for the answer to the request `rid` sent to the client; the turn resumes with it."""

    __slots__ = ("rid",)

    def __init__(self, rid):
        self.rid = rid


class Cancelled(Exception):
    pass


class Timer:
    __slots__ = ("due", "fn", "dead")

    def __init__(self, due, fn):
        self.due, self.fn, self.dead = due, fn, False

    def __lt__(self, other):
        return self.due < other.due


class Loop:
    """Timers and readable fds; `run` returns when `stop()` is called or every reader is gone."""

    def __init__(self):
        self.timers = []
        self.readers = {}
        self.flushers = []
        self.stopped = False

    def later(self, delay, fn):
        t = Timer(time.monotonic() + delay, fn)
        heapq.heappush(self.timers, t)
        return t

    def reader(self, fd, fn):
        self.readers[fd] = fn

    def drop_reader(self, fd):
        self.readers.pop(fd, None)

    def stop(self):
        self.stopped = True

    def run(self):
        while not self.stopped:
            now = time.monotonic()
            while self.timers and (self.timers[0].dead or self.timers[0].due <= now):
                t = heapq.heappop(self.timers)
                if not t.dead:
                    guarded(t.fn)
                if self.stopped:
                    break
            for flush in self.flushers:
                flush()
            if self.stopped:
                break
            if not self.readers and not self.timers:
                break
            timeout = None
            if self.timers:
                timeout = max(0.0, self.timers[0].due - time.monotonic())
            fds = list(self.readers)
            try:
                ready = select.select(fds, [], [], timeout)[0] if fds else time.sleep(timeout or 0) or []
            except InterruptedError:
                continue
            for fd in ready:
                fn = self.readers.get(fd)
                if fn:
                    guarded(fn)
        for flush in self.flushers:
            flush()


class Task:
    """Drives one turn generator. `on_end(error)` runs once: None when it finished, the
    exception when it failed, `Cancelled()` when it was cancelled."""

    def __init__(self, loop, gen, on_end, speed=1.0):
        self.loop, self.gen, self.on_end = loop, gen, on_end
        self.speed = speed
        self.timer = None
        self.waiting = None
        self.done = False

    def start(self):
        self.timer = self.loop.later(0, lambda: self.step(None))

    def step(self, value):
        self.timer = None
        self.waiting = None
        if self.done:
            return
        try:
            cmd = self.gen.send(value)
        except StopIteration:
            return self.finish(None)
        except Exception as e:  # a scenario bug ends its turn, never the process
            return self.finish(e)
        if isinstance(cmd, Sleep):
            self.timer = self.loop.later(cmd.seconds / self.speed, lambda: self.step(None))
        elif isinstance(cmd, Answer):
            self.waiting = cmd.rid
        else:
            self.timer = self.loop.later(0, lambda: self.step(None))

    def answer(self, value, rid=None):
        """Resume the turn waiting on `rid` (any wait when `rid` is None) with `value`."""
        if self.done or self.waiting is None or (rid is not None and self.waiting != rid):
            return
        self.step(value)

    def cancel(self):
        if self.done:
            return
        if self.timer:
            self.timer.dead = True
        try:
            self.gen.close()
        except Exception:
            pass
        self.finish(Cancelled())

    def finish(self, error):
        if self.done:
            return
        self.done = True
        self.on_end(error)


class LineIO:
    """Newline-delimited JSON over stdin/stdout, buffered and flushed once per loop pass."""

    def __init__(self, loop, on_line, on_eof, infd=0, outfd=1):
        self.loop, self.on_line, self.on_eof = loop, on_line, on_eof
        self.infd, self.outfd = infd, outfd
        self.buf = b""
        self.out = []
        loop.reader(infd, self.readable)
        loop.flushers.append(self.flush)

    def readable(self):
        try:
            data = os.read(self.infd, 1 << 16)
        except (BlockingIOError, InterruptedError):
            return
        if not data:
            self.loop.drop_reader(self.infd)
            if self.buf.strip():
                self.on_line(self.buf)
            self.buf = b""
            self.on_eof()
            return
        self.buf += data
        while b"\n" in self.buf:
            line, self.buf = self.buf.split(b"\n", 1)
            if line.strip():
                self.on_line(line)

    def write(self, text):
        self.out.append(text)

    def flush(self):
        if not self.out:
            return
        data = "".join(self.out).encode("utf-8")
        self.out = []
        try:
            while data:
                n = os.write(self.outfd, data)
                data = data[n:]
        except BrokenPipeError:
            self.loop.stop()


def guarded(fn):
    """Run one timer or reader callback: a bug in one chat's callback is logged and never ends the
    process, which carries every other chat on the connection."""
    try:
        fn()
    except Exception as e:
        log("callback failed: %r" % (e,))


def log(msg):
    """One line to stderr, which acpmux keeps in the harness log."""
    try:
        sys.stderr.write("codex-emulator: %s\n" % msg)
        sys.stderr.flush()
    except Exception:
        pass
