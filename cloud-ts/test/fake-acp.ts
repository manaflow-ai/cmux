// A fake ACP agent for tests: answers initialize, session/new and session/prompt, streaming the
// prompt back as agent_message_chunk updates, with one tool call. FAKE_ACP_INIT_MS delays initialize.
const initMs = Number(process.env.FAKE_ACP_INIT_MS ?? 0);
const out = (o: unknown) => process.stdout.write(`${JSON.stringify(o)}\n`);
let n = 0;
let buf = "";
const reader = Bun.stdin.stream().getReader();
for (;;) {
  const { value: chunk, done } = await reader.read();
  if (done) break;
  buf += new TextDecoder().decode(chunk);
  let i: number;
  while ((i = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, i);
    buf = buf.slice(i + 1);
    if (!line.trim()) continue;
    const m = JSON.parse(line);
    if (m.method === "initialize") {
      if (initMs) await Bun.sleep(initMs);
      out({ jsonrpc: "2.0", id: m.id, result: { protocolVersion: 1, agentCapabilities: {} } });
    } else if (m.method === "session/new") out({ jsonrpc: "2.0", id: m.id, result: { sessionId: `fake-${++n}` } });
    else if (m.method === "session/prompt") {
      const sid = m.params.sessionId;
      const text: string = m.params.prompt[0].text;
      out({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "tool_call", toolCallId: "t1", title: "Think", status: "pending" } } });
      out({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "tool_call_update", toolCallId: "t1", status: "completed" } } });
      for (const w of text.split(/(\s+)/).filter(Boolean))
        out({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: w } } } });
      out({ jsonrpc: "2.0", id: m.id, result: { stopReason: "end_turn" } });
    } else if (m.id !== undefined) out({ jsonrpc: "2.0", id: m.id, result: {} });
  }
}

export {};
