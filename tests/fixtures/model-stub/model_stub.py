#!/usr/bin/env python3
"""The shared model stub: a stand-in model endpoint for agent tests, so no test needs a real model login.

One small server that speaks the two wire formats the harnesses use:
  - Anthropic Messages (POST /v1/messages, streamed or not, plus /v1/messages/count_tokens), for Claude Code
    with ANTHROPIC_BASE_URL=http://127.0.0.1:PORT;
  - OpenAI Responses (POST /v1/responses, streamed or not), for Codex with a model provider whose base_url is
    http://127.0.0.1:PORT/v1.
GET /v1/models answers both shapes, plus Codex's {"models": [...]}. Standard library only, Python 3.9+, so it runs
on a runner, a Cloud machine or a Mac as it is.

A script says what the model does. It is JSON: {"version": 1, "steps": [...]}. A request's step is the number of
tool results already in its conversation, so the reply never depends on server state, and a retried request gets
the same answer. Past the last step the last step repeats. A step is one of:
  {"text": "..."}                    a text reply that ends the turn;
  {"shell": "echo hi"}               one shell tool call, sent as the shell tool the client offered: Claude Code's
                                     Bash, or Codex's exec_command, shell or local_shell;
  {"tool": {"name": N, "input": {...}}}  one call to a named tool, verbatim (for OpenAI, "arguments" may stand in
                                     for "input"); "name_match": REGEX in place of "name" calls the first tool the
                                     client offered whose name matches (an MCP tool is mcp__SERVER__TOOL in Claude Code
                                     and named its own way in Codex: "this_folder$" finds it in both);
  {"error": {"status": 429, "type": "rate_limit_error", "message": "...", "retry_after": 2}}
                                     an HTTP error in the protocol's own error shape (Anthropic {"type": "error",
                                     "error": {...}}, OpenAI {"error": {"type", "code", "message"}}), with Retry-After.
Any step may also carry "delay_ms": N, a pause before the answer, so a test can hold a turn open (steer, transfer or
revoke access while it runs).
Any step may also carry "pause": S (0 to 10 seconds): the stub waits that long before it answers with the step, so a
turn of tool calls with no shell in them (a Read, which no policy asks a person about) still runs at a set pace.

Faults (the Cloud self-test, plans/cmux-next/cloud-selftest-DESIGN.md) are queued at run time, for the requests that
offer tools (turns; side requests never take one): POST /__stub/faults {"faults": [{"status": 401, "type":
"authentication_error", "message": M, "retry_after": S, "delay_ms": N, "count": 1, "path": "/v1/messages"}]} appends
them; each answers the next `count` turn requests whose path starts with `path` (any model path when absent), in
order, then is gone. A fault with only delay_ms delays the answer and then answers as the script says. GET
/__stub/faults lists what is left, DELETE /__stub/faults clears it. A faulted request is logged with "fault".
Text and commands are templates: {{nonce}} is --nonce, {{result.N}} is the text of the conversation's Nth tool
result (from 0, trimmed), and {{result.N~REGEX}} is the first group of REGEX (case-insensitive, dot matches
newline) in that text, or "" when it does not match (a REGEX cannot end in "}"). {{prompt}} and {{prompt~REGEX}}
are the same for the text of the conversation's last user message (not its tool results), so a test can ask for an
exact reply ("Reply with exactly PONG-7") and get it back: {{prompt~exactly (PONG-\\S+)}}. {{context}} and
{{context~REGEX}} read the whole request's instructions: its system prompt and every user message's text, in order
(Claude Code carries a user CLAUDE.md in one of those), so a stub turn can answer from what the agent was told
without a real model. In a tool step's input every
string is filled in on its own. Without --script the stub replies "Stub reply {{nonce}}.". A request that offers no
tools (Claude Code's title and topic side requests) always gets a short text reply and is logged with "side": true,
so it never takes a script step.

A script may also carry "turns": [{"match": REGEX, "steps": [...]}, ...], scripts of their own for one kind of turn
in a longer session. A request whose conversation has a user message matching a turn's REGEX (case-insensitive) takes
that turn's steps, from the latest matching message: its step is the number of tool results after that message, and
{{result.N}} and {{prompt}} read only that turn (its results from 0, its matching message). A turn of 100 numbered
tool calls (the Cloud chaos leg's counting turn) can so run in a session whose earlier turns already called tools.

Attachments: {{attachment}} and {{attachment~REGEX}} read what the conversation's user messages attached: an Anthropic
image or document block, an OpenAI input_image or input_file, a Gemini inlineData part. Text is its text; a PNG is its
tEXt chunks ("keyword: text" lines), so a test image can carry a fact only a reader of the attachment could repeat;
other bytes are "binary N bytes sha256 H". A request's log row counts them ("attachments").

A text step may carry "chunks": N (1 to 5000) and "chunk_ms": M (0 to 2000): its text streams as N deltas, M ms apart,
a long slow stream as a real model's is (the protocols' own delta events; a non-streamed request is answered whole).

Gemini (POST /v1beta/models/MODEL:generateContent, and :streamGenerateContent, with ?alt=sse for SSE), for Gemini CLI
and opencode's Google provider: contents with text, functionCall and functionResponse parts; tools'
functionDeclarations are the offered tools, and a shell step calls run_shell_command (or the first offered tool named
like shell, bash or exec) with {"command": ...}. Errors and faults answer in Google's shape ({"error": {"code", "message",
"status"}}). The credential logged is the x-goog-api-key header.

Every request is one JSON line in --log: the protocol, path, model, whether it streamed, the step it got, the tool
names offered and the SHA-256 of the credential it carried (Authorization bearer or x-api-key, never the value), so
a test can prove a forwarded login reached the harness without the test ever holding a real one. GET /__stub/info
returns the version and the nonce; GET /__stub/log returns the log rows.

  python3 model_stub.py [--host 127.0.0.1] [--port 0] [--script FILE] [--nonce N] [--log FILE] [--ready-file FILE]

It prints one line, {"port": P, "url": "http://HOST:P", "version": V}, once it listens (and writes it to
--ready-file). Scripts the tests share are in this directory (*.json).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import socketserver
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

# Bump on any change a script or a test could notice (wire shapes, template grammar, log fields).
STUB_VERSION = 8  # 8: {{attachment}} templates, a text step's "chunks"/"chunk_ms" long stream, the Gemini wire format; 7: {{context}} templates; 2: {{prompt}} templates; 3: per-turn scripts ("turns"); 4: a step's "pause"; 5: error steps, delay_ms, /__stub/faults; 6: a tool step's "name_match"

DEFAULT_SCRIPT: dict[str, Any] = {"version": 1, "steps": [{"text": "Stub reply {{nonce}}."}]}
# Codex's exec_command result starts with a header (Chunk ID, Wall time, exit code, token count) before "Output:";
# {{result.N}} is the command's own output, as it is for Claude Code's Bash.
_CODEX_EXEC_HEADER = re.compile(r"\A(?:(?:Chunk ID|Wall time|Process exited|Process running|Original token count)[^\n]*\n)+Output:\n")
_TEMPLATE = re.compile(r"\{\{\s*(nonce|(?:prompt|context|attachment|result\.(\d+))(?:~(.*?))?)\s*\}\}", re.S)


class Results(list):
    """A conversation's tool result texts, in order, with the text of its last user message as .prompt."""

    def __init__(self, items: list[str] = (), prompt: str = "", prompts: list[tuple[str, int]] | None = None, context: str = "",
                 attachments: list[str] | None = None) -> None:
        super().__init__(items)
        self.prompt = prompt
        # What the user messages attached, one text per attachment (attachment_text): what {{attachment}} reads.
        self.attachments = attachments if attachments is not None else []
        # The request's system prompt and every user message's text, in order: what {{context}} reads.
        self.context = context
        # Every user message's text, in order, with how many tool results came before it.
        self.prompts = prompts if prompts is not None else []


def check_error(error: Any, where: str) -> None:
    """An error step or fault: an HTTP status 400..599 and optional type, message and retry_after."""
    if not isinstance(error, dict) or not isinstance(error.get("status"), int) or not 400 <= error["status"] <= 599:
        raise ValueError(f"{where}: an error needs a status from 400 to 599")
    if not isinstance(error.get("type", ""), str) or not isinstance(error.get("message", ""), str):
        raise ValueError(f"{where}: an error's type and message are strings")
    if "retry_after" in error and not isinstance(error["retry_after"], (int, float)):
        raise ValueError(f"{where}: retry_after is a number of seconds")


def check_delay(value: Any, where: str) -> None:
    if not isinstance(value, int) or isinstance(value, bool) or not 0 <= value <= 600_000:
        raise ValueError(f"{where}: delay_ms is a whole number of ms from 0 to 600000")


def check_fault(fault: Any, where: str) -> dict[str, Any]:
    """One queued fault: an error (status ...) and/or a delay_ms, a count >= 1 and an optional path prefix."""
    if not isinstance(fault, dict) or not ({"status", "delay_ms"} & fault.keys()):
        raise ValueError(f"{where}: a fault has a status, a delay_ms or both")
    if "status" in fault:
        check_error(fault, where)
    if "delay_ms" in fault:
        check_delay(fault["delay_ms"], where)
    count = fault.get("count", 1)
    if not isinstance(count, int) or isinstance(count, bool) or count < 1:
        raise ValueError(f"{where}: count is a whole number >= 1")
    if not isinstance(fault.get("path", ""), str):
        raise ValueError(f"{where}: path is a string")
    return {**fault, "count": count}


def load_script(path: str | None) -> dict[str, Any]:
    if not path:
        return DEFAULT_SCRIPT
    with open(path, encoding="utf-8") as f:
        script = json.load(f)
    return load_script_value(script, path)


def load_script_value(script: Any, path: str = "script") -> dict[str, Any]:
    if not isinstance(script, dict) or script.get("version") != 1 or not isinstance(script.get("steps"), list) or not script["steps"]:
        raise ValueError(f"{path}: a script is {{\"version\": 1, \"steps\": [...]}} with at least one step")
    check_steps(path, script["steps"])
    turns = script.get("turns", [])
    if not isinstance(turns, list):
        raise ValueError(f"{path}: turns is a list of {{\"match\": REGEX, \"steps\": [...]}}")
    for t, turn in enumerate(turns):
        if not (isinstance(turn, dict) and isinstance(turn.get("match"), str) and isinstance(turn.get("steps"), list) and turn["steps"]):
            raise ValueError(f"{path}: turn {t} is {{\"match\": REGEX, \"steps\": [...]}} with at least one step")
        try:
            re.compile(turn["match"])
        except re.error as e:
            raise ValueError(f"{path}: turn {t}: bad match regex {turn['match']!r}: {e}") from None
        check_steps(f"{path}: turn {t}", turn["steps"])
    return script


def check_steps(path: str, steps: list[Any]) -> None:
    for i, step in enumerate(steps):
        if not isinstance(step, dict) or len({"text", "shell", "tool", "error"} & step.keys()) != 1:
            raise ValueError(f"{path}: step {i} must have exactly one of text, shell, tool or error")
        if "error" in step:
            check_error(step["error"], f"{path}: step {i}")
        if "delay_ms" in step:
            check_delay(step["delay_ms"], f"{path}: step {i}")
        if "tool" in step and not (isinstance(step["tool"], dict) and len({"name", "name_match"} & step["tool"].keys()) == 1
                                   and all(isinstance(step["tool"][k], str) for k in {"name", "name_match"} & step["tool"].keys())):
            raise ValueError(f"{path}: step {i}: a tool step is {{\"tool\": {{\"name\" or \"name_match\": ..., \"input\": {{...}}}}}}")
        if "tool" in step and "name_match" in step["tool"]:
            re.compile(step["tool"]["name_match"])
        if ("text" in step and not isinstance(step["text"], str)) or ("shell" in step and not isinstance(step["shell"], str)):
            raise ValueError(f"{path}: step {i}: text and shell are strings")
        for key, top in (("chunks", 5000), ("chunk_ms", 2000)):
            if key in step and (isinstance(step[key], bool) or not isinstance(step[key], int) or not (1 if key == "chunks" else 0) <= step[key] <= top):
                raise ValueError(f"{path}: step {i}: {key} is a whole number up to {top}")
        if ("chunks" in step or "chunk_ms" in step) and "text" not in step:
            raise ValueError(f"{path}: step {i}: chunks and chunk_ms go on a text step")
        pause = step.get("pause", 0)
        if isinstance(pause, bool) or not isinstance(pause, (int, float)) or not 0 <= pause <= 10:
            raise ValueError(f"{path}: step {i}: pause is a number of seconds from 0 to 10")
        for m in _TEMPLATE.finditer(json.dumps(step)):
            if m.group(3) is not None:
                try:
                    re.compile(json.loads(f'"{m.group(3)}"'))
                except (re.error, ValueError) as e:
                    raise ValueError(f"{path}: step {i}: bad template regex {m.group(3)!r}: {e}") from None


def render(template: str, nonce: str, results: list[str]) -> str:
    def sub(m: re.Match[str]) -> str:
        if m.group(1) == "nonce":
            return nonce
        if m.group(1).startswith("context"):
            text = getattr(results, "context", "").strip()
        elif m.group(1).startswith("attachment"):
            text = "\n".join(getattr(results, "attachments", [])).strip()
        elif m.group(2) is None:
            text = getattr(results, "prompt", "").strip()
        else:
            n = int(m.group(2))
            text = results[n].strip() if n < len(results) else ""
        if m.group(3) is None:
            return text
        found = re.search(m.group(3), text, re.I | re.S)
        return (found.group(1) if found and found.groups() else found.group(0) if found else "").strip()

    return _TEMPLATE.sub(sub, template)


def render_value(value: Any, nonce: str, results: list[str]) -> Any:
    """A tool input with every string filled in on its own (so a result's quotes and newlines stay data)."""
    if isinstance(value, str):
        return render(value, nonce, results)
    if isinstance(value, list):
        return [render_value(v, nonce, results) for v in value]
    if isinstance(value, dict):
        return {k: render_value(v, nonce, results) for k, v in value.items()}
    return value


def _text_of(content: Any) -> str:
    """A tool result's text, whatever shape the client sent it in."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(_text_of(c.get("text", c.get("content", "")) if isinstance(c, dict) else c) for c in content)
    if isinstance(content, dict):
        return _text_of(content.get("text", content.get("output", content.get("content", ""))))
    return "" if content is None else str(content)


def png_text(data: bytes) -> str | None:
    """A PNG's tEXt chunks as "keyword: text" lines, or None when DATA is not a PNG."""
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        return None
    out, at = [], 8
    while at + 8 <= len(data):
        size = int.from_bytes(data[at:at + 4], "big")
        kind, chunk = data[at + 4:at + 8], data[at + 8:at + 8 + size]
        if kind == b"tEXt" and b"\0" in chunk:
            key, _, text = chunk.partition(b"\0")
            out.append(f"{key.decode('latin-1')}: {text.decode('latin-1')}")
        at += 12 + size
    return "\n".join(out)


def attachment_text(data: bytes | str) -> str:
    """One attachment as text: its text, a PNG's tEXt facts, else its size and SHA-256."""
    if isinstance(data, str):
        return data
    facts = png_text(data)
    if facts is not None:
        return facts or f"png {len(data)} bytes"
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return f"binary {len(data)} bytes sha256 {hashlib.sha256(data).hexdigest()}"


def _b64(value: Any) -> bytes:
    import base64
    try:
        return base64.b64decode(value or "", validate=False)
    except (ValueError, TypeError):
        return b""


def _data_url(url: Any) -> bytes:
    if isinstance(url, str) and url.startswith("data:") and "," in url:
        return _b64(url.split(",", 1)[1])
    return b""


def anthropic_attachments(content: Any) -> list[str]:
    out = []
    for c in content if isinstance(content, list) else []:
        if not isinstance(c, dict) or c.get("type") not in ("image", "document"):
            continue
        src = c.get("source") or {}
        if src.get("type") == "text":
            out.append(attachment_text(str(src.get("data", ""))))
        elif src.get("type") == "base64":
            out.append(attachment_text(_b64(src.get("data"))))
        elif src.get("type") == "content":
            out.append(_text_of(src.get("content")))
    return out


def anthropic_results(body: dict[str, Any]) -> Results:
    out, prompt, prompts, attached = [], "", [], []
    system = body.get("system")
    context = [system if isinstance(system, str) else "\n".join(
        c.get("text", "") for c in system or [] if isinstance(c, dict) and c.get("type") == "text")]
    for m in body.get("messages") or []:
        if not isinstance(m, dict):
            continue
        content = m.get("content")
        if isinstance(content, list):
            out += [_text_of(c.get("content")) for c in content if isinstance(c, dict) and c.get("type") == "tool_result"]
        if m.get("role") == "user":
            attached += anthropic_attachments(content)
            text = content if isinstance(content, str) else "\n".join(
                c.get("text", "") for c in content or [] if isinstance(c, dict) and c.get("type") == "text")
            if text.strip():
                prompt = text
                prompts.append((text, len(out)))
                context.append(text)
    return Results(out, prompt, prompts, "\n".join(c for c in context if c.strip()), attached)


def openai_results(body: dict[str, Any]) -> Results:
    items = body.get("input")
    instructions = body.get("instructions") if isinstance(body.get("instructions"), str) else ""
    if isinstance(items, str):
        return Results([], items, None, "\n".join(c for c in (instructions, items) if c.strip()))
    if not isinstance(items, list):
        return Results([], "", None, instructions)
    out, prompt, prompts, context, attached = [], "", [], [instructions], []
    for it in items:
        if isinstance(it, dict) and it.get("role") == "user":
            content = it.get("content")
            for c in content if isinstance(content, list) else []:
                if isinstance(c, dict) and c.get("type") == "input_image":
                    attached.append(attachment_text(_data_url(c.get("image_url"))))
                elif isinstance(c, dict) and c.get("type") == "input_file":
                    attached.append(attachment_text(_data_url(c.get("file_data")) or _b64(c.get("file_data"))))
            text = content if isinstance(content, str) else "\n".join(
                c.get("text", "") for c in content or [] if isinstance(c, dict) and c.get("type") in ("input_text", "text"))
            if text.strip():
                prompt = text
                prompts.append((text, len(out)))
                context.append(text)
        if isinstance(it, dict) and it.get("type") in ("function_call_output", "local_shell_call_output", "custom_tool_call_output"):
            raw = it.get("output")
            # Codex sends some outputs as a JSON string {"output": "...", "metadata": {...}}.
            # Any other JSON (a command that printed JSON) stays the text it is.
            if isinstance(raw, str) and raw.startswith("{"):
                try:
                    parsed = json.loads(raw)
                except ValueError:
                    parsed = None
                if isinstance(parsed, dict) and isinstance(parsed.get("output"), str):
                    raw = parsed["output"]
            out.append(_CODEX_EXEC_HEADER.sub("", _text_of(raw), count=1))
    return Results(out, prompt, prompts, "\n".join(c for c in context if c.strip()), attached)


def gemini_results(body: dict[str, Any]) -> Results:
    """Gemini generateContent: user parts' text and inlineData, and functionResponse parts as tool results."""
    sys_parts = ((body.get("systemInstruction") or body.get("system_instruction") or {}).get("parts")) or []
    context = ["\n".join(p.get("text", "") for p in sys_parts if isinstance(p, dict))]
    out, prompt, prompts, attached = [], "", [], []
    for c in body.get("contents") or []:
        if not isinstance(c, dict):
            continue
        parts = [p for p in c.get("parts") or [] if isinstance(p, dict)]
        for p in parts:
            fr = p.get("functionResponse") or p.get("function_response")
            if isinstance(fr, dict):
                resp = fr.get("response")
                out.append(_text_of(resp.get("output", resp.get("content", resp)) if isinstance(resp, dict) else resp))
        if c.get("role", "user") == "user":
            for p in parts:
                inline = p.get("inlineData") or p.get("inline_data")
                if isinstance(inline, dict):
                    attached.append(attachment_text(_b64(inline.get("data"))))
            text = "\n".join(p.get("text", "") for p in parts if isinstance(p.get("text"), str))
            if text.strip():
                prompt = text
                prompts.append((text, len(out)))
                context.append(text)
    return Results(out, prompt, prompts, "\n".join(c for c in context if c.strip()), attached)


def tool_names(body: dict[str, Any]) -> list[str]:
    names = []
    for t in body.get("tools") or []:
        if not isinstance(t, dict):
            continue
        decls = t.get("functionDeclarations") or t.get("function_declarations")
        if isinstance(decls, list):
            names += [d.get("name", "") for d in decls if isinstance(d, dict)]
            continue
        names.append(t.get("name") or (t.get("function") or {}).get("name") or t.get("type") or "")
    return names


def credential_sha256(headers: Any) -> str:
    auth = headers.get("authorization") or ""
    cred = auth[7:] if auth.lower().startswith("bearer ") else auth
    cred = cred or headers.get("x-api-key") or headers.get("x-goog-api-key") or ""
    return hashlib.sha256(cred.encode()).hexdigest() if cred else ""


def tool_name(t: dict[str, Any], offered: list[str]) -> str:
    """A tool step's tool: its "name", or the first offered tool whose name matches its "name_match"."""
    if "name" in t:
        return t["name"]
    for name in offered:
        if re.search(t["name_match"], name):
            return name
    raise ValueError(f"a tool step for /{t['name_match']}/, but the client offered no such tool "
                     f"(offered: {', '.join(offered) or 'none'})")


def anthropic_tool_call(step: dict[str, Any], offered: list[str], nonce: str, results: list[str]) -> dict[str, Any]:
    if "tool" in step:
        t = step["tool"]
        return {"name": tool_name(t, offered), "input": render_value(t.get("input", t.get("arguments", {})), nonce, results)}
    return {"name": "Bash", "input": {"command": render(step["shell"], nonce, results), "description": "model stub step"}}


def openai_tool_call(step: dict[str, Any], offered: list[str], nonce: str, results: list[str]) -> dict[str, Any]:
    """{"kind": "function_call", "name", "arguments": str} or {"kind": "local_shell_call", "command": [...]}."""
    if "tool" in step:
        t = step["tool"]
        args = render_value(t.get("arguments", t.get("input", {})), nonce, results)
        return {"kind": "function_call", "name": tool_name(t, offered), "arguments": json.dumps(args)}
    cmd = render(step["shell"], nonce, results)
    if "exec_command" in offered:
        return {"kind": "function_call", "name": "exec_command", "arguments": json.dumps({"cmd": cmd})}
    if "shell_command" in offered:
        return {"kind": "function_call", "name": "shell_command", "arguments": json.dumps({"command": cmd})}
    if "shell" in offered:
        return {"kind": "function_call", "name": "shell", "arguments": json.dumps({"command": ["bash", "-lc", cmd]})}
    if "local_shell" in offered:
        return {"kind": "local_shell_call", "command": ["bash", "-lc", cmd]}
    raise ValueError(f"a shell step, but the client offered no shell tool (offered: {', '.join(offered) or 'none'})")


def gemini_tool_call(step: dict[str, Any], offered: list[str], nonce: str, results: list[str]) -> dict[str, Any]:
    if "tool" in step:
        t = step["tool"]
        return {"name": tool_name(t, offered), "args": render_value(t.get("input", t.get("arguments", {})), nonce, results)}
    cmd = render(step["shell"], nonce, results)
    name = "run_shell_command" if "run_shell_command" in offered else next(
        (n for n in offered if re.search(r"shell|bash|exec", n, re.I)), None)
    if not name:
        raise ValueError(f"a shell step, but the client offered no shell tool (offered: {', '.join(offered) or 'none'})")
    return {"name": name, "args": {"command": cmd}}


def text_chunks(text: str, step: dict[str, Any]) -> list[str]:
    """A text step's deltas: one, or "chunks" pieces of about equal size (never an empty one)."""
    n = max(1, min(int(step.get("chunks", 1)), len(text) or 1))
    size = -(-len(text) // n) if text else 0
    return [text[i:i + size] for i in range(0, len(text), size)] if size else [text]


def is_gemini(path: str) -> bool:
    return path.startswith("/v1beta/models/") or path.startswith("/v1/models/") and ":" in path


class Stub:
    def __init__(self, script: dict[str, Any], nonce: str, log_path: str | None):
        self.script, self.nonce, self.log_path = script, nonce, log_path
        self.rows: list[dict[str, Any]] = []
        self.faults: list[dict[str, Any]] = []
        self.lock = threading.Lock()

    def take_fault(self, path: str) -> dict[str, Any] | None:
        """The first queued fault for this path, its count taken down by one (gone at zero)."""
        with self.lock:
            for i, fault in enumerate(self.faults):
                if path.startswith(fault.get("path") or ""):
                    fault["count"] -= 1
                    if fault["count"] <= 0:
                        del self.faults[i]
                    return {k: v for k, v in fault.items() if k != "count"}
        return None

    def step(self, results: Results, offered: list[str]) -> tuple[int, dict[str, Any], Results, int | None]:
        """The request's step, the step itself, the tool results its templates read, and which turn script (if any)."""
        if not offered:
            return -1, {"text": "Stub side reply."}, results, None
        steps, turn = self.script["steps"], None
        # The latest user message any turn script matches picks that script; the turn starts at that message.
        best = None
        for at, (text, before) in enumerate(results.prompts):
            for t, spec in enumerate(self.script.get("turns") or []):
                if re.search(spec["match"], text, re.I):
                    best = (at, t, text, before)
                    break
        if best is not None:
            _, turn, text, before = best
            steps = self.script["turns"][turn]["steps"]
            results = Results(list(results[before:]), text, [], results.context)
        i = min(len(results), len(steps) - 1)
        return i, steps[i], results, turn

    def log(self, row: dict[str, Any]) -> None:
        row = {"t": round(time.time(), 3), **row}
        with self.lock:
            self.rows.append(row)
            if self.log_path:
                with open(self.log_path, "a", encoding="utf-8") as f:
                    f.write(json.dumps(row) + "\n")


def make_handler(stub: Stub) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args: Any) -> None:  # the JSON log is the record
            pass

        def _json(self, code: int, body: Any) -> None:
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _sse_start(self) -> None:
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.send_header("connection", "close")
            self.end_headers()
            self.close_connection = True

        def _sse(self, event: str, data: dict[str, Any]) -> None:
            self.wfile.write(f"event: {event}\ndata: {json.dumps(data)}\n\n".encode())
            self.wfile.flush()

        def _error(self, path: str, error: dict[str, Any]) -> None:
            kind = error.get("type") or ("rate_limit_error" if error["status"] == 429 else "api_error")
            message = error.get("message") or f"model stub: injected {error['status']}"
            status = {400: "INVALID_ARGUMENT", 401: "UNAUTHENTICATED", 403: "PERMISSION_DENIED", 404: "NOT_FOUND",
                      429: "RESOURCE_EXHAUSTED", 500: "INTERNAL", 503: "UNAVAILABLE", 529: "UNAVAILABLE"}.get(error["status"], "UNKNOWN")
            body = {"type": "error", "error": {"type": kind, "message": message}} if path.endswith("/messages") else \
                {"error": {"code": error["status"], "message": message, "status": status}} if is_gemini(path) else \
                {"error": {"type": kind, "code": kind, "message": message}}
            data = json.dumps(body).encode()
            self.send_response(error["status"])
            self.send_header("content-type", "application/json")
            if "retry_after" in error:
                self.send_header("retry-after", str(error["retry_after"]))
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_DELETE(self) -> None:
            if self.path.split("?")[0] != "/__stub/faults":
                return self._json(404, {"error": {"type": "not_found_error", "message": "only /__stub/faults takes DELETE"}})
            with stub.lock:
                cleared, stub.faults = len(stub.faults), []
            return self._json(200, {"cleared": cleared})

        def do_HEAD(self) -> None:
            self.send_response(200)
            self.send_header("content-length", "0")
            self.end_headers()

        def do_GET(self) -> None:
            path = self.path.split("?")[0]
            if path == "/__stub/info":
                return self._json(200, {"version": STUB_VERSION, "nonce": stub.nonce, "steps": len(stub.script["steps"])})
            if path == "/__stub/log":
                with stub.lock:
                    return self._json(200, {"rows": list(stub.rows)})
            if path == "/__stub/faults":
                with stub.lock:
                    return self._json(200, {"faults": [dict(f) for f in stub.faults]})
            stub.log({"protocol": "-", "method": "GET", "path": path, "cred_sha256": credential_sha256(self.headers)})
            if path.endswith("/models"):
                model = {"id": "stub-model", "object": "model", "type": "model", "display_name": "Model stub", "created": 0, "owned_by": "stub"}
                # "data" is the Anthropic and OpenAI list; "models" is Codex's (empty: it keeps its fallback model metadata).
                return self._json(200, {"object": "list", "data": [model], "has_more": False, "first_id": "stub-model", "last_id": "stub-model",
                                        "models": []})
            return self._json(200, {})

        def do_POST(self) -> None:
            if self.headers.get("transfer-encoding") and not self.headers.get("content-length"):
                self.close_connection = True
                return self._json(411, {"error": {"type": "invalid_request_error", "message": "the model stub needs a content-length"}})
            n = int(self.headers.get("content-length") or 0)
            raw = self.rfile.read(n) if n else b""
            try:
                body = json.loads(raw or b"{}")
            except ValueError:
                body = {}
            # A body that is not a JSON object (compressed, cut short) reads as {}: it offers no tools and gets the
            # side reply, so the row says so, with the bytes that came and their content-encoding.
            unread = bool(raw) and not (isinstance(body, dict) and body)
            if not isinstance(body, dict):
                body = {}
            path = self.path.split("?")[0]
            if path == "/__stub/faults":
                try:
                    given = body.get("faults")
                    if not isinstance(given, list) or not given:
                        raise ValueError("a body is {\"faults\": [...]} with at least one fault")
                    faults = [check_fault(f, f"fault {i}") for i, f in enumerate(given)]
                except ValueError as e:
                    return self._json(400, {"error": {"type": "invalid_request_error", "message": str(e)}})
                with stub.lock:
                    stub.faults.extend(faults)
                    pending = len(stub.faults)
                return self._json(200, {"pending": pending})
            row = {"method": "POST", "path": path, "model": body.get("model"), "stream": bool(body.get("stream")),
                   "cred_sha256": credential_sha256(self.headers), "tools": tool_names(body),
                   **({"unread_body": len(raw), "encoding": self.headers.get("content-encoding") or ""} if unread else {})}
            if path.endswith("/messages/count_tokens"):
                stub.log({"protocol": "anthropic", **row})
                return self._json(200, {"input_tokens": 10})
            if (path.endswith("/messages") or path.endswith("/responses") or is_gemini(path)) and row["tools"]:
                fault = stub.take_fault(path)
                if fault:
                    if fault.get("delay_ms"):
                        time.sleep(fault["delay_ms"] / 1000)  # sleep-ok: the fault's scripted slow answer, a slow peer
                    if "status" in fault:
                        stub.log({"protocol": "anthropic" if path.endswith("/messages") else "gemini" if is_gemini(path) else "openai", **row, "fault": fault})
                        return self._error(path, fault)
                    row["fault"] = fault
            try:
                if path.endswith("/messages"):
                    return self.anthropic(body, row)
                if path.endswith("/responses"):
                    return self.openai(body, row)
                if is_gemini(path):
                    return self.gemini(path, body, row)
            except (BrokenPipeError, ConnectionResetError):  # the client hung up: nothing to answer
                return
            except Exception as e:  # a script that does not fit the request: a 400 (no retry loop), never a dropped connection
                stub.log({"protocol": "anthropic" if path.endswith("/messages") else "openai", **row, "error": str(e)})
                kind = {"type": "error", "error": {"type": "invalid_request_error", "message": f"model stub: {e}"}} if path.endswith("/messages") else {"error": {"type": "invalid_request_error", "message": f"model stub: {e}"}}
                return self._json(400, kind)
            stub.log({"protocol": "-", **row})
            return self._json(404, {"error": {"type": "not_found_error", "message": f"the model stub does not serve {path}"}})

        def scripted(self, path: str, i: int, step: dict[str, Any], row: dict[str, Any], results: list[str]) -> bool:
            """A step's delay_ms, then its error if it is an error step (answered here: True)."""
            if step.get("delay_ms"):
                time.sleep(step["delay_ms"] / 1000)  # sleep-ok: the step's scripted delay, a slow peer
            if "error" not in step:
                return False
            stub.log({"protocol": "anthropic" if path.endswith("/messages") else "openai", **row, "tool_results": len(results), "step": i, "fault": step["error"]})
            self._error(path, step["error"])
            return True

        def anthropic(self, body: dict[str, Any], row: dict[str, Any]) -> None:
            i, step, results, turn = stub.step(anthropic_results(body), row["tools"])
            if step.get("pause"):
                time.sleep(step["pause"])  # sleep-ok: the step's scripted pause before answering
            if self.scripted("/v1/messages", i, step, row, results):
                return
            content, stop = self.anthropic_content(i, step, row["tools"], results)
            stub.log({"protocol": "anthropic", **row, "tool_results": len(results), "step": i, "attachments": len(results.attachments), **({"side": True} if i < 0 else {}), **({"turn": turn} if turn is not None else {})})
            model = body.get("model") or "stub-model"
            usage = {"input_tokens": 10, "output_tokens": 5, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
            msg = {"id": f"msg_stub_{uuid.uuid4().hex[:12]}", "type": "message", "role": "assistant", "model": model}
            if not body.get("stream"):
                return self._json(200, {**msg, "content": content, "stop_reason": stop, "stop_sequence": None, "usage": usage})
            self._sse_start()
            self._sse("message_start", {"type": "message_start", "message": {**msg, "content": [], "stop_reason": None, "stop_sequence": None, "usage": {**usage, "output_tokens": 1}}})
            for idx, c in enumerate(content):
                if c["type"] == "text":
                    self._sse("content_block_start", {"type": "content_block_start", "index": idx, "content_block": {"type": "text", "text": ""}})
                    for k, piece in enumerate(text_chunks(c["text"], step)):
                        if k and step.get("chunk_ms"):
                            time.sleep(step["chunk_ms"] / 1000)  # sleep-ok: the step's scripted stream cadence
                        self._sse("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "text_delta", "text": piece}})
                else:
                    self._sse("content_block_start", {"type": "content_block_start", "index": idx, "content_block": {"type": "tool_use", "id": c["id"], "name": c["name"], "input": {}}})
                    self._sse("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "input_json_delta", "partial_json": json.dumps(c["input"])}})
                self._sse("content_block_stop", {"type": "content_block_stop", "index": idx})
            self._sse("message_delta", {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None}, "usage": {"output_tokens": 5}})
            self._sse("message_stop", {"type": "message_stop"})

        def anthropic_content(self, i: int, step: dict[str, Any], offered: list[str], results: list[str]) -> tuple[list[dict[str, Any]], str]:
            if "text" in step:
                return [{"type": "text", "text": render(step["text"], stub.nonce, results)}], "end_turn"
            call = anthropic_tool_call(step, offered, stub.nonce, results)
            return [{"type": "tool_use", "id": f"toolu_stub{i:02d}{uuid.uuid4().hex[:8]}", **call}], "tool_use"

        def openai_item(self, i: int, step: dict[str, Any], offered: list[str], results: list[str]) -> dict[str, Any]:
            if "text" in step:
                text = render(step["text"], stub.nonce, results)
                return {"type": "message", "id": f"msg_stub_{uuid.uuid4().hex[:8]}", "role": "assistant", "status": "completed",
                        "content": [{"type": "output_text", "text": text, "annotations": []}]}
            call = openai_tool_call(step, offered, stub.nonce, results)
            call_id = f"call_stub{i:02d}{uuid.uuid4().hex[:8]}"
            if call["kind"] == "function_call":
                return {"type": "function_call", "id": f"fc_stub_{uuid.uuid4().hex[:8]}", "call_id": call_id, "name": call["name"],
                        "arguments": call["arguments"], "status": "completed"}
            return {"type": "local_shell_call", "id": f"lsh_stub_{uuid.uuid4().hex[:8]}", "call_id": call_id, "status": "completed",
                    "action": {"type": "exec", "command": call["command"], "env": {}}}

        def openai(self, body: dict[str, Any], row: dict[str, Any]) -> None:
            i, step, results, turn = stub.step(openai_results(body), row["tools"])
            if step.get("pause"):
                time.sleep(step["pause"])  # sleep-ok: the step's scripted pause before answering
            if self.scripted("/v1/responses", i, step, row, results):
                return
            item = self.openai_item(i, step, row["tools"], results)
            stub.log({"protocol": "openai", **row, "tool_results": len(results), "step": i, "attachments": len(results.attachments), **({"side": True} if i < 0 else {}), **({"turn": turn} if turn is not None else {})})
            rid = f"resp_stub_{uuid.uuid4().hex[:12]}"
            usage = {"input_tokens": 10, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 5,
                     "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 15}
            response = {"id": rid, "object": "response", "created_at": int(time.time()), "model": body.get("model") or "stub-model",
                        "status": "completed", "output": [item], "usage": usage, "error": None, "incomplete_details": None}
            if not body.get("stream"):
                return self._json(200, response)
            self._sse_start()
            seq = iter(range(1_000_000))

            def ev(kind: str, data: dict[str, Any]) -> None:
                self._sse(kind, {"type": kind, "sequence_number": next(seq), **data})

            ev("response.created", {"response": {**response, "status": "in_progress", "output": [], "usage": None}})
            ev("response.in_progress", {"response": {**response, "status": "in_progress", "output": [], "usage": None}})
            if item["type"] == "message":
                text = item["content"][0]["text"]
                ev("response.output_item.added", {"output_index": 0, "item": {**item, "status": "in_progress", "content": []}})
                part = {"type": "output_text", "text": "", "annotations": []}
                ev("response.content_part.added", {"item_id": item["id"], "output_index": 0, "content_index": 0, "part": part})
                for k, piece in enumerate(text_chunks(text, step)):
                    if k and step.get("chunk_ms"):
                        time.sleep(step["chunk_ms"] / 1000)  # sleep-ok: the step's scripted stream cadence
                    ev("response.output_text.delta", {"item_id": item["id"], "output_index": 0, "content_index": 0, "delta": piece})
                ev("response.output_text.done", {"item_id": item["id"], "output_index": 0, "content_index": 0, "text": text})
                ev("response.content_part.done", {"item_id": item["id"], "output_index": 0, "content_index": 0, "part": {**part, "text": text}})
            elif item["type"] == "function_call":
                ev("response.output_item.added", {"output_index": 0, "item": {**item, "arguments": "", "status": "in_progress"}})
                ev("response.function_call_arguments.delta", {"item_id": item["id"], "output_index": 0, "delta": item["arguments"]})
                ev("response.function_call_arguments.done", {"item_id": item["id"], "output_index": 0, "arguments": item["arguments"]})
            else:
                ev("response.output_item.added", {"output_index": 0, "item": {**item, "status": "in_progress"}})
            ev("response.output_item.done", {"output_index": 0, "item": item})
            ev("response.completed", {"response": response})

        def gemini(self, path: str, body: dict[str, Any], row: dict[str, Any]) -> None:
            results0 = gemini_results(body)
            i, step, results, turn = stub.step(results0, row["tools"])
            if step.get("pause"):
                time.sleep(step["pause"])  # sleep-ok: the step's scripted pause before answering
            if self.scripted(path, i, step, row, results):
                return
            stub.log({"protocol": "gemini", **row, "tool_results": len(results), "step": i, "attachments": len(results.attachments), **({"side": True} if i < 0 else {}), **({"turn": turn} if turn is not None else {})})
            model = path.split("/models/", 1)[1].split(":", 1)[0] or "stub-model"
            usage = {"promptTokenCount": 10, "candidatesTokenCount": 5, "totalTokenCount": 15}
            def answer(parts: list[dict[str, Any]], finish: str | None) -> dict[str, Any]:
                cand: dict[str, Any] = {"content": {"role": "model", "parts": parts}, "index": 0}
                if finish:
                    cand["finishReason"] = finish
                return {"candidates": [cand], "usageMetadata": usage, "modelVersion": model, "responseId": f"stub{uuid.uuid4().hex[:12]}"}
            if "text" in step:
                text = render(step["text"], stub.nonce, results)
                pieces = text_chunks(text, step)
                if ":streamGenerateContent" not in path:
                    return self._json(200, answer([{"text": text}], "STOP"))
                frames = [answer([{"text": p}], "STOP" if k == len(pieces) - 1 else None) for k, p in enumerate(pieces)]
            else:
                call = gemini_tool_call(step, row["tools"], stub.nonce, results)
                one = answer([{"functionCall": call}], "STOP")
                if ":streamGenerateContent" not in path:
                    return self._json(200, one)
                frames = [one]
            sse = "alt=sse" in self.path
            if not sse:
                return self._json(200, frames)
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.send_header("connection", "close")
            self.end_headers()
            self.close_connection = True
            for k, f in enumerate(frames):
                if k and step.get("chunk_ms"):
                    time.sleep(step["chunk_ms"] / 1000)  # sleep-ok: the step's scripted stream cadence
                self.wfile.write(f"data: {json.dumps(f)}\n\n".encode())
                self.wfile.flush()

    return Handler


class StubServer(ThreadingHTTPServer):
    """HTTPServer.server_bind asks socket.getfqdn(host), a reverse DNS lookup that can stall for many seconds on a CI
    Mac (run 46564607183 staging: "the check stub wrote no port in 15 s"); the stub never needs the name."""

    def server_bind(self) -> None:
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = str(host)
        self.server_port = port


def serve(script: dict[str, Any], nonce: str, host: str = "127.0.0.1", port: int = 0, log_path: str | None = None) -> tuple[ThreadingHTTPServer, Stub]:
    """Start the stub on a thread (for tests in Python); returns the server (server_address has the port) and the stub."""
    stub = Stub(script, nonce, log_path)
    server = StubServer((host, port), make_handler(stub))
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, stub


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description="A stand-in Anthropic Messages and OpenAI Responses endpoint for tests.")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=0)
    p.add_argument("--script")
    p.add_argument("--nonce", default="")
    p.add_argument("--log")
    p.add_argument("--ready-file")
    a = p.parse_args(argv)
    nonce = a.nonce or uuid.uuid4().hex[:12]
    stub = Stub(load_script(a.script), nonce, a.log)
    server = StubServer((a.host, a.port), make_handler(stub))
    server.daemon_threads = True
    ready = json.dumps({"port": server.server_address[1], "url": f"http://{a.host}:{server.server_address[1]}", "version": STUB_VERSION, "nonce": nonce})
    if a.ready_file:  # whole or absent: a poller never reads half a line
        tmp = f"{a.ready_file}.{os.getpid()}.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(ready + "\n")
        os.replace(tmp, a.ready_file)
    print(ready, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
