// A fake ACP agent for the cmux bridge tests: one turn thinks, asks permission for a tool call,
// runs it when allowed, then answers with the option picked.
const out = (o: unknown) => process.stdout.write(`${JSON.stringify(o)}\n`);
const waiting = new Map<number, (result: { outcome?: { outcome?: string; optionId?: string } }) => void>();
let n = 0;
let nextId = 1000;
let buf = "";

async function turn(id: unknown, sid: string) {
  const update = (u: object) => out({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: u } });
  update({ sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "considering" } });
  update({ sessionUpdate: "tool_call", toolCallId: "t1", title: "Write notes.txt", status: "pending" });
  const ask = nextId++;
  const answer = new Promise<{ outcome?: { outcome?: string; optionId?: string } }>((res) => waiting.set(ask, res));
  out({
    jsonrpc: "2.0",
    id: ask,
    method: "session/request_permission",
    params: {
      sessionId: sid,
      toolCall: { toolCallId: "t1", title: "Write notes.txt" },
      options: [
        { optionId: "allow", name: "Allow", kind: "allow_once" },
        { optionId: "reject", name: "Reject", kind: "reject_once" },
      ],
    },
  });
  const r = await answer;
  const picked = r.outcome?.outcome === "selected" ? r.outcome.optionId : "cancelled";
  update({ sessionUpdate: "tool_call_update", toolCallId: "t1", status: picked === "allow" ? "completed" : "failed" });
  update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: `picked ${picked}` } });
  out({ jsonrpc: "2.0", id, result: { stopReason: picked === "cancelled" ? "cancelled" : "end_turn" } });
}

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
    if (m.method === "initialize") out({ jsonrpc: "2.0", id: m.id, result: { protocolVersion: 1, agentCapabilities: {} } });
    else if (m.method === "session/new") out({ jsonrpc: "2.0", id: m.id, result: { sessionId: `cards-${++n}` } });
    else if (m.method === "session/prompt") void turn(m.id, m.params.sessionId);
    else if (m.method === undefined && waiting.has(m.id)) {
      waiting.get(m.id)!(m.result ?? {});
      waiting.delete(m.id);
    } else if (m.id !== undefined) out({ jsonrpc: "2.0", id: m.id, result: {} });
  }
}

export {};
