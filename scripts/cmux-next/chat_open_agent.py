#!/usr/bin/env python3
"""The ACP agent of chat-open-bench.py: acpmux's test agent (fake_agent.py) with two more prompts.

  "turn: N"       a realistic answered turn N: a thought, two tool calls with output, and a
                  few paragraphs of Markdown with a code block
  "bloat: C U K"  a turn of C running commands whose output acpmux receives as U tool_call_update
                  records each, every one re-sending the whole output so far (K KiB): the shape of
                  a long Codex exec in acpmux's log (27,564 updates for 223 calls, about 5 KB each)
  "subagents: K"  a turn that starts K subagents (subagent_spawned), each with a thought, eight
                  tool calls with output and a reply of its own, then ends them all (completed)
  "subagents running: K"  the same K subagents, left running (no completed update): their chips stay buttons that
                  open the subagent's pane (a finished subagent's face opens nothing), as subagent-open-proof.py clicks
  "coordinator ticks"  twenty running child sessions, each sending one titled tool update per second for two minutes
  "rows: N"       a turn of N transcript rows (a tool call and a short reply, in turn): seeds a 100k-row chat in
                  ten prompts (tab_switch_frames.py chat-100k)
  "live: S C L"   a reply streaming C text chunks a second and a tool call growing by L output lines a second,
                  for S seconds or until session/cancel (tab_switch_frames.py L1, L3, L5)
  "edit: DIR"     a turn that edits DIR/src/file0.py .. file2.py (completed `edit` tool calls with a
                  diff each), so the chat's header shows Changes (App.tsx lastEditTurn)
  "render: K [DIR]"  a turn with a completed `cmux mcp` render call (mcp__cmux__render, renderCall.ts): a busy
                  page of about 5-20 KB (a requestAnimationFrame canvas animation and a setInterval clock), drawn
                  as a render card (RenderCard.tsx); with DIR, every fifth K is file-backed (render({path}), the
                  page written to DIR), and every seventh K's reply carries ```html and ```svg fences (inline
                  artifact previews, InlinePreview.tsx). render-cards-bench.py seeds its chat with these

Every other prompt is fake_agent.py's. Nothing but live: waits on a timer: each turn answers as fast
as acpmux reads it, so seeding thousands of turns costs only acpmux's own time.
"""
import importlib.util
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
FAKE = os.environ.get("CHAT_OPEN_FAKE_AGENT") or os.path.join(ROOT, "cmux-tui/crates/acpmux/tests/fake_agent.py")
if not os.path.exists(FAKE):
    FAKE = os.path.join(HERE, "fake_agent.py")  # a copy beside this file (a bench folder outside the repo)
spec = importlib.util.spec_from_file_location("fake_agent", FAKE)
fake = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fake)
original = fake.handle_prompt

PARAGRAPH = ("The change keeps the reader's place while older history loads: the anchor row is "
             "measured before the prepend and the scroll offset moves by exactly the height that "
             "arrived above it, so nothing on screen shifts. ")


def text(sid, value, kind="agent_message_chunk"):
    fake.update(sid, {"sessionUpdate": kind, "content": {"type": "text", "text": value}})


def tool(sid, call_id, title, output):
    fake.update(sid, {"sessionUpdate": "tool_call", "toolCallId": call_id, "title": title, "kind": "execute",
                      "status": "in_progress", "rawInput": {"command": title}})
    fake.update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": call_id, "status": "completed",
                      "content": [{"type": "content", "content": {"type": "text", "text": output}}]})


def turn(sid, n):
    text(sid, f"Looking at step {n}: which files the change touches and what the tests cover.", "agent_thought_chunk")
    tool(sid, f"t{n}-a", f"rg -n 'anchor' webviews/src --glob '*.ts' | head -n 20",
         "\n".join(f"webviews/src/file{i}.ts:{40 + i}: const anchor = rows[{i}]" for i in range(12)))
    tool(sid, f"t{n}-b", "bun test test/agent-pane-history-paging.test.ts",
         "bun test v1.3\n\n 14 pass\n 0 fail\n 61 expect() calls\nRan 14 tests across 1 file. [412.00ms]")
    body = (f"## Step {n}\n\n" + PARAGRAPH * 3 + "\n\n" + PARAGRAPH * 2 +
            "\n\n```ts\nconst before = anchor.getBoundingClientRect().top;\nprepend(rows);\n"
            "scroller.scrollTop += anchor.getBoundingClientRect().top - before;\n```\n\n"
            "- the anchor is the first row in view\n- the offset moves once, in the same frame\n")
    text(sid, body)


def subagents(sid, count, end=True):
    text(sid, f"Splitting the audit across {count} subagents.")
    for k in range(count):
        child = f"{sid}-sub-{k}"
        fake.update(sid, {"sessionUpdate": "subagent_spawned", "subagentSessionId": child, "name": f"Auditor {k}",
                          "task": f"Audit area {k}: crashes, edge cases, slow paths", "capabilities": {}})
        text(child, f"Reading area {k} first.", "agent_thought_chunk")
        for c in range(8):
            tool(child, f"{child}-c{c}", f"rg -n 'TODO|FIXME' area{k}/part{c}",
                 "\n".join(f"area{k}/part{c}/f{i}.swift:{10 + i}: // TODO" for i in range(6)))
        text(child, f"Area {k}: " + PARAGRAPH * 2)
    if not end:
        text(sid, "The subagents are still working.")
        return
    for k in range(count):
        fake.update(sid, {"sessionUpdate": "subagent_state_update", "subagentSessionId": f"{sid}-sub-{k}",
                          "state": "completed"})
    text(sid, "Every subagent reported; the findings are above.")


def coordinator_ticks(rid, sid):
    children = [f"{sid}-cpu-{i}" for i in range(20)]
    for i, child in enumerate(children):
        fake.update(sid, {"sessionUpdate": "subagent_spawned", "subagentSessionId": child,
                          "name": f"Worker {i}", "task": f"Check part {i}", "capabilities": {}})
        fake.update(child, {"sessionUpdate": "tool_call", "toolCallId": "check", "title": "Starting check",
                            "kind": "execute", "status": "in_progress"})
    stop = "end_turn"
    started = time.monotonic()
    for tick in range(120):
        if sid in fake.cancelled:
            fake.cancelled.discard(sid)
            stop = "cancelled"
            break
        for child in children:
            fake.update(child, {"sessionUpdate": "tool_call_update", "toolCallId": "check",
                                "title": f"Checking part, tick {tick}", "status": "in_progress"})
        time.sleep(max(0, started + tick + 1 - time.monotonic()))
    for child in children:
        fake.update(sid, {"sessionUpdate": "subagent_state_update", "subagentSessionId": child,
                          "state": "completed"})
    fake.send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": stop}})


def edit(sid, folder):
    text(sid, "Adding the doubled helpers to each file.", "agent_thought_chunk")
    for i in range(3):
        path = os.path.join(folder, "src", f"file{i}.py")
        added = "".join(f"def g{i}_{k}():\n    return {k} * 2\n\n" for k in range(40))
        fake.update(sid, {"sessionUpdate": "tool_call", "toolCallId": f"edit-{i}", "title": f"Edit src/file{i}.py",
                          "kind": "edit", "status": "in_progress", "locations": [{"path": path}],
                          "rawInput": {"file_path": path}})
        fake.update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": f"edit-{i}", "status": "completed",
                          "content": [{"type": "diff", "path": path, "oldText": "", "newText": added}]})
    text(sid, "Each file has its doubled helpers now.")


def bloat(sid, calls, updates, kib):
    output = ("cargo build: compiling crate ... ok\n" * (kib * 32))[: kib * 1024]
    for c in range(calls):
        call_id = f"bloat-{c}"
        fake.update(sid, {"sessionUpdate": "tool_call", "toolCallId": call_id, "title": f"cargo test -p part{c}",
                          "kind": "execute", "status": "in_progress", "rawInput": {"command": f"cargo test -p part{c}"}})
        for _ in range(updates):
            fake.update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": call_id, "status": "in_progress",
                              "content": [{"type": "content", "content": {"type": "text", "text": output}}]})
        fake.update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": call_id, "status": "completed",
                          "content": [{"type": "content", "content": {"type": "text", "text": output}}]})
    text(sid, "Every command finished.")


def rows(sid, count):
    """`count` transcript rows in one turn: a finished tool call and a short reply, in turn, so each is a row of its
    own (tab_switch_frames.py's 100k-row chat, ten turns of 10,000 rows)."""
    batch = []
    for i in range(count // 2):
        call = f"r{i}"
        batch.append({"sessionUpdate": "tool_call", "toolCallId": call, "title": f"rg -n row{i}", "kind": "execute",
                      "status": "completed", "rawInput": {"command": f"rg -n row{i}"}})
        batch.append({"sessionUpdate": "agent_message_chunk",
                      "content": {"type": "text", "text": f"Row {i}: the anchor stays put while history loads.\n\n"}})
        if len(batch) >= 400:
            fake.send_all([{"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": u}}
                           for u in batch])
            batch = []
    for u in batch:
        fake.update(sid, u)


def live(rid, sid, seconds, chunks_per_s, lines_per_s):
    """A reply streaming `chunks_per_s` text chunks a second and, when `lines_per_s`, a running tool call whose output
    grows by `lines_per_s` lines a second (sent 20 times a second, the newest 2,000 lines each time), for `seconds`
    (at most 3600) or until session/cancel: the focused chat of the harness's L1, L3 and L5 loads."""
    seconds = min(seconds, 3600.0)
    tick = 1 / max(chunks_per_s, 1.0)
    deadline, n, lines, next_flood = time.monotonic() + seconds, 0, [], time.monotonic()
    if lines_per_s:
        fake.update(sid, {"sessionUpdate": "tool_call", "toolCallId": "live-flood", "title": "cargo test --workspace",
                          "kind": "execute", "status": "in_progress", "rawInput": {"command": "cargo test --workspace"}})
    stop = "end_turn"
    while time.monotonic() < deadline:
        if sid in fake.cancelled:
            fake.cancelled.discard(sid)
            stop = "cancelled"
            break
        text(sid, f"word{n} ")
        n += 1
        now = time.monotonic()
        if lines_per_s and now >= next_flood:
            lines += [f"test part{len(lines) + k}::case ... ok" for k in range(int(lines_per_s / 20))]
            del lines[:-2000]
            fake.update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "live-flood", "status": "in_progress",
                              "content": [{"type": "content", "content": {"type": "text", "text": "\n".join(lines)}}]})
            next_flood = now + 0.05
        time.sleep(tick)
    fake.send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": stop}})


def render_page(k):
    """A render page of about 5-20 KB that keeps the page busy while it runs: a canvas animated on every animation
    frame and a clock ticking on an interval, the shape of an agent's live chart or dashboard."""
    rows = "".join(f"<tr><td>series {k}.{i}</td><td>{(k * 37 + i * 11) % 997}</td><td>{(i * 7919) % 100}%</td>"
                   f"<td class=muted>sample row {i} of the page's data table, kept as a realistic payload</td></tr>"
                   for i in range(36 + (k * 13) % 90))
    return (f"<!doctype html><title>Live chart {k}</title><style>canvas{{width:100%;height:140px}}"
            f"td{{padding:2px 6px;font:12px var(--cmux-mono)}}</style>"
            f"<p class=muted>Throughput of run {k}, updated live. <span id=clock>0</span> ticks.</p>"
            f"<canvas id=c width=600 height=140></canvas><table>{rows}</table><script>"
            f"const c=document.getElementById('c'),x=c.getContext('2d');let t=0,n=0;"
            f"function draw(){{t+=1;x.clearRect(0,0,600,140);x.beginPath();"
            f"for(let i=0;i<600;i+=4){{const y=70+50*Math.sin((i+t*{1 + k % 5})/40);i?x.lineTo(i,y):x.moveTo(i,y)}}"
            f"x.strokeStyle='currentColor';x.stroke();requestAnimationFrame(draw)}}requestAnimationFrame(draw);"
            f"setInterval(()=>{{n+=1;document.getElementById('clock').textContent=n}},{100 + (k % 4) * 50});"
            f"</script>")


FENCES = ("\n\n```html\n<!doctype html><title>Summary table</title><table><tr><th>step</th><th>ms</th></tr>"
          "<tr><td>open</td><td>212</td></tr><tr><td>scroll</td><td>16</td></tr></table>\n```\n\n"
          "```svg\n<svg xmlns='http://www.w3.org/2000/svg' width='240' height='80'><rect x='4' y='4' width='232' "
          "height='72' rx='8' fill='none' stroke='currentColor'/><text x='20' y='46'>artifact preview</text></svg>\n```\n")


def render(sid, k, folder=None):
    """A turn with one completed render call (`render: K [DIR]`)."""
    k = int(k)
    text(sid, f"Charting run {k} so the trend is visible.", "agent_thought_chunk")
    tool(sid, f"rd{k}-a", f"cargo bench -p chart --bench run{k}", f"run{k}: 1.92 ms/iter (+/- 0.04)\n" * 6)
    html = render_page(k)
    title = f"Live chart {k}"
    if folder and k % 5 == 4:
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, f"render-{k}.html")
        with open(path, "w") as handle:
            handle.write(html)
        args, receipt = {"path": path, "title": title}, {"rendered": True, "path": path, "title": title}
    else:
        args, receipt = {"html": html, "title": title}, {"rendered": True, "title": title}
    call = f"rd{k}-render"
    fake.update(sid, {"sessionUpdate": "tool_call", "toolCallId": call, "title": "mcp__cmux__render", "kind": "other",
                      "status": "in_progress", "rawInput": args})
    fake.update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": call, "status": "completed",
                      "content": [{"type": "content", "content": {"type": "text", "text": json.dumps(receipt)}}]})
    text(sid, f"## Run {k}\n\n" + PARAGRAPH * 2 + (FENCES if k % 7 == 6 else ""))


def handle_prompt(rid, params):
    sid = params["sessionId"]
    # The prompt as fake_agent.py matches its own commands: without the sender line acpmux puts ahead of a program's
    # prompt or the context it adds to a first turn. Joining every block hid "subagents: 5" behind the sender line,
    # so each seeded subagent chat spawned none (2026-11-16).
    said = fake.prompt_text(params).strip()
    if said == "coordinator ticks":
        coordinator_ticks(rid, sid)
        return
    if said.startswith("live:"):
        words = [float(v) for v in said[5:].split()] + [60.0, 60.0, 0.0]
        live(rid, sid, words[0], words[1], words[2])
        return
    if said.startswith("rows:"):
        rows(sid, int(said[5:].strip() or "10000"))
    elif said.startswith("turn:"):
        turn(sid, said[5:].strip())
    elif said.startswith("bloat:"):
        calls, updates, kib = (int(v) for v in said[6:].split())
        bloat(sid, calls, updates, kib)
    elif said.startswith("subagents running:"):
        subagents(sid, int(said[18:].strip() or "3"), end=False)
    elif said.startswith("subagents:"):
        subagents(sid, int(said[10:].strip() or "3"))
    elif said.startswith("edit:"):
        edit(sid, said[5:].strip())
    elif said.startswith("render:"):
        words = said[7:].split(None, 1)
        render(sid, words[0] if words else 0, words[1].strip() if len(words) > 1 else None)
    else:
        original(rid, params)
        return
    fake.send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})


fake.handle_prompt = handle_prompt

if __name__ == "__main__":
    sys.argv[0] = FAKE
    fake.main()
