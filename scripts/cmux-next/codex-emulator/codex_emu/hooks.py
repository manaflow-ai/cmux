"""Codex's configuration and hooks, as a terminal Codex reads and runs them.

cmux's `codex` shim hands Codex its hooks as `-c hooks.<Event>=[{hooks=[{type="command",...}]}]`
overrides plus `--enable hooks`, and turns off the copies installed in `<CODEX_HOME>/hooks.json`
with `-c hooks.state={"<path>:<label>:<group>:<hook>"={enabled=false}}`. This module parses those
overrides as Codex does (a TOML value after the first `=`, else the raw text), reads the emulator
home's own `config.toml` and `hooks.json` (read only, and never the person's `~/.codex`), and runs
each hook as Codex runs it: `sh -c <command>` with the event's JSON on stdin, its stdout read as
the hook's answer. Hook runs are queued so cmux sees the events in the order Codex fires them.
"""
from __future__ import annotations

import json
import os
import re
import subprocess

from .core import log

EVENTS = ["SessionStart", "UserPromptSubmit", "Stop", "PermissionRequest", "PreToolUse", "PostToolUse",
          "PreCompact", "PostCompact", "SubagentStart", "SubagentStop", "SessionEnd"]
LABELS = {"PreToolUse": "pre_tool_use", "PermissionRequest": "permission_request", "PostToolUse": "post_tool_use",
          "PreCompact": "pre_compact", "PostCompact": "post_compact", "SessionStart": "session_start",
          "SessionEnd": "session_end", "UserPromptSubmit": "user_prompt_submit", "SubagentStart": "subagent_start",
          "SubagentStop": "subagent_stop", "Stop": "stop"}
DEFAULT_TIMEOUT = 600.0
MAX_PAYLOAD = 60 * 1024


# -- a TOML subset: what `-c` values and an emulator home's config.toml use ---------------------
class TomlError(ValueError):
    pass


ESCAPES = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "\\": "\\", "b": "\b", "f": "\f"}


def unescape(raw):
    """A TOML basic string's escapes (the text between its quotes)."""
    out, i = [], 0
    while i < len(raw):
        c = raw[i]
        if c == "\\" and i + 1 < len(raw):
            n = raw[i + 1]
            if n in ("u", "U"):
                width = 4 if n == "u" else 8
                out.append(chr(int(raw[i + 2:i + 2 + width], 16)))
                i += 2 + width
                continue
            if n in "\r\n":  # a line-ending backslash joins the lines
                i += 2
                while i < len(raw) and raw[i] in " \t\r\n":
                    i += 1
                continue
            out.append(ESCAPES.get(n, n))
            i += 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


class _Reader:
    def __init__(self, text):
        self.s, self.i = text, 0

    def ws(self, newlines=False):
        while self.i < len(self.s):
            c = self.s[self.i]
            if c in " \t" or (newlines and c in "\r\n"):
                self.i += 1
            elif c == "#" and newlines:
                while self.i < len(self.s) and self.s[self.i] != "\n":
                    self.i += 1
            else:
                break

    def peek(self):
        return self.s[self.i] if self.i < len(self.s) else ""

    def expect(self, c):
        if self.peek() != c:
            raise TomlError("expected %r at %d" % (c, self.i))
        self.i += 1

    def value(self):
        self.ws()
        c = self.peek()
        if c == '"':
            if self.s.startswith('"""', self.i):
                return self.multiline('"""')
            return self.basic()
        if c == "'":
            if self.s.startswith("'''", self.i):
                return self.multiline("'''")
            end = self.s.find("'", self.i + 1)
            if end < 0:
                raise TomlError("unterminated string")
            v = self.s[self.i + 1:end]
            self.i = end + 1
            return v
        if c == "[":
            self.i += 1
            out = []
            while True:
                self.ws(True)
                if self.peek() == "]":
                    self.i += 1
                    return out
                out.append(self.value())
                self.ws(True)
                if self.peek() == ",":
                    self.i += 1
                elif self.peek() != "]":
                    raise TomlError("expected , or ] at %d" % self.i)
        if c == "{":
            self.i += 1
            out = {}
            while True:
                self.ws(True)
                if self.peek() == "}":
                    self.i += 1
                    return out
                key = self.key()
                self.ws()
                self.expect("=")
                set_path(out, key, self.value())
                self.ws(True)
                if self.peek() == ",":
                    self.i += 1
                elif self.peek() != "}":
                    raise TomlError("expected , or } at %d" % self.i)
        m = re.compile(r"true|false|[-+]?(?:0x[0-9a-fA-F_]+|[0-9_]+(?:\.[0-9_]+)?(?:[eE][-+]?[0-9_]+)?|inf|nan)").match(self.s, self.i)
        if not m:
            raise TomlError("bad value at %d" % self.i)
        self.i = m.end()
        w = m.group(0)
        if w in ("true", "false"):
            return w == "true"
        w = w.replace("_", "")
        if w.lower().startswith(("0x", "+0x", "-0x")):
            return int(w, 16)
        try:
            return int(w)
        except ValueError:
            return float(w)

    def basic(self):
        j = self.i + 1
        while j < len(self.s) and self.s[j] != '"':
            j += 2 if self.s[j] == "\\" else 1
        if j >= len(self.s):
            raise TomlError("unterminated string")
        raw, self.i = self.s[self.i + 1:j], j + 1
        return unescape(raw)

    def multiline(self, q):
        end = self.s.find(q, self.i + 3)
        if end < 0:
            raise TomlError("unterminated string")
        v = self.s[self.i + 3:end]
        self.i = end + 3
        if v.startswith("\n"):
            v = v[1:]
        return unescape(v) if q == '"""' else v

    def key(self):
        parts = []
        while True:
            self.ws()
            c = self.peek()
            if c == '"':
                parts.append(self.basic())
            elif c == "'":
                end = self.s.find("'", self.i + 1)
                parts.append(self.s[self.i + 1:end])
                self.i = end + 1
            else:
                m = re.compile(r"[A-Za-z0-9_-]+").match(self.s, self.i)
                if not m:
                    raise TomlError("bad key at %d" % self.i)
                parts.append(m.group(0))
                self.i = m.end()
            self.ws()
            if self.peek() == ".":
                self.i += 1
                continue
            return parts


def set_path(table, path, value):
    for part in path[:-1]:
        nxt = table.get(part)
        if not isinstance(nxt, dict):
            nxt = table[part] = {}
        table = nxt
    table[path[-1]] = value


def toml_value(text):
    r = _Reader(text.strip())
    v = r.value()
    r.ws()
    if r.i != len(r.s):
        raise TomlError("trailing text")
    return v


def toml_document(text):
    """Tables, arrays of tables and `key = value` lines."""
    root = {}
    table = root
    r = _Reader(text)
    while True:
        r.ws(True)
        if r.i >= len(r.s):
            return root
        if r.s.startswith("[[", r.i):
            r.i += 2
            path = r.key()
            r.expect("]")
            r.expect("]")
            parent = root
            for part in path[:-1]:
                parent = parent.setdefault(part, {})
            arr = parent.setdefault(path[-1], [])
            table = {}
            arr.append(table)
        elif r.peek() == "[":
            r.i += 1
            path = r.key()
            r.expect("]")
            table = root
            for part in path:
                table = table.setdefault(part, {})
        else:
            path = r.key()
            r.ws()
            r.expect("=")
            set_path(table, path, r.value())


def apply_overrides(config, pairs):
    """`-c key=value` as Codex applies it: a dotted key, a TOML value, else the raw text."""
    for pair in pairs:
        if "=" not in pair:
            continue
        key, raw = pair.split("=", 1)
        try:
            value = toml_value(raw)
        except (TomlError, ValueError, IndexError):
            value = raw.strip()
        try:
            path = _Reader(key).key()
        except TomlError:
            path = key.strip().split(".")
        set_path(config, path, value)
    return config


def get(config, dotted, default=None):
    cur = config
    for part in dotted.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return default
        cur = cur[part]
    return cur


def load_config(home, overrides, enables, disables):
    """The emulator home's config.toml (when there is an emulator home), then the overrides."""
    config = {}
    if home:
        path = os.path.join(home, "config.toml")
        try:
            with open(path) as f:
                config = toml_document(f.read())
        except FileNotFoundError:
            pass
        except (OSError, TomlError, ValueError) as e:
            log("config.toml ignored: %s" % e)
    apply_overrides(config, overrides)
    features = config.get("features")
    if not isinstance(features, dict):
        features = {}
    for name in enables:
        features[name] = True
    for name in disables:
        features[name] = False
    config["features"] = features
    return config


# -- hooks ---------------------------------------------------------------------------------
class Handler:
    __slots__ = ("event", "command", "timeout", "matcher", "origin")

    def __init__(self, event, command, timeout, matcher, origin):
        self.event, self.command, self.timeout, self.matcher, self.origin = event, command, timeout, matcher, origin

    def matches(self, tool):
        if not self.matcher or self.matcher == "*" or tool is None:
            return True
        try:
            return re.search(self.matcher, tool) is not None
        except re.error:
            return self.matcher == tool


def handlers_from(table, origin, state, home_file=None):
    out = []
    if not isinstance(table, dict):
        return out
    for event in EVENTS:
        groups = table.get(event)
        if isinstance(groups, dict):
            groups = [groups]
        for g, group in enumerate(groups or []):
            if not isinstance(group, dict):
                continue
            for h, hook in enumerate(group.get("hooks") or []):
                if not isinstance(hook, dict) or hook.get("type", "command") != "command" or not hook.get("command"):
                    continue
                if home_file:
                    key = "%s:%s:%d:%d" % (home_file, LABELS[event], g, h)
                    if (state.get(key) or {}).get("enabled") is False:
                        continue
                timeout = hook.get("timeout") or hook.get("timeout_sec") or DEFAULT_TIMEOUT
                out.append(Handler(event, str(hook["command"]), float(timeout), group.get("matcher"), origin))
    return out


def load_hooks(config, home):
    """Every hook Codex would run: config layers (here the overrides and the emulator home's
    config.toml) and the emulator home's hooks.json, minus those `hooks.state` turns off."""
    if not get(config, "features.hooks") and not get(config, "features.codex_hooks"):
        return []
    hooks = config.get("hooks") if isinstance(config.get("hooks"), dict) else {}
    state = hooks.get("state") if isinstance(hooks.get("state"), dict) else {}
    out = handlers_from(hooks, "config", state)
    if home:
        path = os.path.join(home, "hooks.json")
        try:
            with open(path) as f:
                doc = json.load(f)
        except (OSError, ValueError):
            doc = None
        if isinstance(doc, dict):
            out += handlers_from(doc.get("hooks") or doc, "hooks.json", state, home_file=path)
    return out


class Runner:
    """Runs hook commands on the loop, one event at a time (its handlers side by side)."""

    def __init__(self, loop, handlers, cwd):
        self.loop = loop
        self.handlers = handlers
        self.cwd = cwd
        self.queue = []
        self.busy = False
        self.fired = []  # (event, handler count) for the report and the tests

    def has(self, event):
        return any(h.event == event for h in self.handlers)

    def fire(self, event, payload, done=None, tool=None):
        """Queue `event`; `done(outputs)` runs once every handler of it has answered."""
        hs = [h for h in self.handlers if h.event == event and h.matches(tool)]
        self.fired.append((event, len(hs)))
        if not hs:
            if done:
                self.loop.later(0, lambda: done([]))
            return
        self.queue.append((event, hs, payload, done))
        if not self.busy:
            self.next()

    def next(self):
        if not self.queue:
            self.busy = False
            return
        self.busy = True
        event, hs, payload, done = self.queue.pop(0)
        data = json.dumps(payload).encode("utf-8")
        if len(data) > MAX_PAYLOAD:
            data = json.dumps(trim(payload)).encode("utf-8")
        outputs = [None] * len(hs)
        left = [len(hs)]

        def one_done(i, out):
            outputs[i] = out
            left[0] -= 1
            if left[0] == 0:
                if done:
                    try:
                        done([o for o in outputs if o is not None])
                    except Exception as e:  # a bad answer never stops the queue
                        log("hook answer for %s failed: %r" % (event, e))
                self.next()

        for i, h in enumerate(hs):
            self.run(h, data, lambda out, i=i: one_done(i, out))

    def run(self, handler, data, done):
        try:
            proc = subprocess.Popen(["/bin/sh", "-c", handler.command], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, cwd=self.cwd if os.path.isdir(self.cwd) else None,
                                    close_fds=True)
        except OSError as e:
            log("hook %s did not start: %s" % (handler.event, e))
            return self.loop.later(0, lambda: done(None))
        try:
            proc.stdin.write(data)
            proc.stdin.close()
        except (BrokenPipeError, OSError):
            pass
        fd = proc.stdout.fileno()
        os.set_blocking(fd, False)
        buf = []
        state = {"done": False}

        def finish():
            if state["done"]:
                return
            state["done"] = True
            self.loop.drop_reader(fd)
            timer.dead = True
            try:
                proc.stdout.close()
            except OSError:
                pass
            if proc.poll() is None:
                try:
                    proc.wait(timeout=0.5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            done(parse_answer(b"".join(buf)))

        def readable():
            try:
                chunk = os.read(fd, 65536)
            except (BlockingIOError, InterruptedError):
                return
            except OSError:
                chunk = b""
            if not chunk:
                return finish()
            buf.append(chunk)

        def timed_out():
            if proc.poll() is None:
                log("hook %s timed out after %.0fs" % (handler.event, handler.timeout))
                proc.kill()
            finish()

        timer = self.loop.later(handler.timeout, timed_out)
        self.loop.reader(fd, readable)


def parse_answer(raw):
    text = raw.decode("utf-8", "replace").strip()
    if not text:
        return {}
    for candidate in (text, text.splitlines()[-1]):
        try:
            v = json.loads(candidate)
            return v if isinstance(v, dict) else {}
        except ValueError:
            continue
    return {}


def trim(payload):
    p = dict(payload)
    for k in ("last_assistant_message", "prompt", "tool_response"):
        v = p.get(k)
        if isinstance(v, str) and len(v) > 8000:
            p[k] = v[:8000]
        elif isinstance(v, dict):
            p[k] = {"truncated": True}
    return p
