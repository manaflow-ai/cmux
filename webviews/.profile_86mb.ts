import { AcpmuxDirectClient } from "./src/agent-session/acpmux/direct";

const events: any[] = [];
let seq = 1;
const payload = "x".repeat(2800);
function push(dir: string, kind: string, msg: any) {
  events.push({ seq: seq++, at: 1797562217000 + seq * 10, dir, kind, msg });
}
for (let t = 0; t < 205; t++) {
  const tid = "t-" + t;
  push("mux", "turn_started", { turnId: tid });
  push("mux", "user_message", { promptId: "p-" + t, turnId: tid, text: "User turn " + t });
  for (let c = 0; c < 4; c++) {
    const cid = "c-" + t + "-" + c;
    push("agent", "tool_call", { params: { update: { sessionUpdate: "tool_call", toolCallId: cid, title: "Run " + c, kind: "execute", status: "in_progress" } } });
    push("agent", "tool_call_update", { params: { update: { sessionUpdate: "tool_call_update", toolCallId: cid, status: "completed", content: [{ type: "content", content: { type: "text", text: payload.slice(0, 1200) } }] } } });
  }
  push("agent", "agent_message_chunk", { params: { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Reply " + t + " " + payload.slice(0, 400) } } } });
  push("mux", "turn_end", { turnId: tid });
  push("mux", "turn_result", { turnId: tid, stopReason: "end_turn" });
}
const giantTurns = [
  { id: "giant-1", tools: 3800, steers: 33 },
  { id: "giant-2", tools: 1500, steers: 13 },
  { id: "giant-3", tools: 1400, steers: 8 },
];
for (const gt of giantTurns) {
  push("mux", "turn_started", { turnId: gt.id });
  push("mux", "user_message", { promptId: "p-" + gt.id, turnId: gt.id, text: "Start " + gt.id });
  const steerEvery = Math.floor(gt.tools / gt.steers);
  for (let i = 0; i < gt.tools; i++) {
    if (i > 0 && i % steerEvery === 0) push("mux", "user_message", { promptId: "s-" + gt.id + "-" + i, turnId: gt.id, steer: true, text: "Steer " + i });
    const cid = "gc-" + gt.id + "-" + i;
    push("agent", "tool_call", { params: { update: { sessionUpdate: "tool_call", toolCallId: cid, title: "Tool " + i, kind: "execute", status: "in_progress" } } });
    push("agent", "tool_call_update", { params: { update: { sessionUpdate: "tool_call_update", toolCallId: cid, status: "completed", content: [{ type: "content", content: { type: "text", text: payload } }] } } });
    if (i % 10 === 0) push("agent", "agent_message_chunk", { params: { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Update " + i + " " + payload.slice(0, 300) } } } });
  }
  if (gt.id !== "giant-3") { push("mux", "turn_end", { turnId: gt.id }); push("mux", "turn_result", { turnId: gt.id, stopReason: "end_turn" }); }
}
const sizes = events.map(e => JSON.stringify(e).length);
console.log("Synthesized:", events.length, "events,", (sizes.reduce((a,b)=>a+b,0)/1e6).toFixed(2), "MB");
function servePage(beforeSeq: number, afterSeq: number, limit: number, maxBytes: number) {
  let end = events.length;
  while (end > 0 && events[end - 1].seq >= beforeSeq) end--;
  let bytes = 0; let start = end;
  while (start > 0 && (end - start) < limit) {
    const ev = events[start - 1];
    if (ev.seq <= afterSeq) break;
    const sz = sizes[start - 1];
    if (start < end && bytes + sz > maxBytes) break;
    bytes += sz; start--;
  }
  return { events: events.slice(start, end), hasMore: start > 0 && events[start - 1].seq > afterSeq, bytes };
}
const client = new AcpmuxDirectClient("ws://127.0.0.1:0/ws", "tok") as any;
let rpcCount = 0, rebuildCount = 0, foldOlderCount = 0, rebuildMs = 0, foldOlderMs = 0;
const origRebuild = client.rebuildKeepingLiveState.bind(client);
client.rebuildKeepingLiveState = (...a: any[]) => { rebuildCount++; const t0 = performance.now(); const r = origRebuild(...a); rebuildMs += performance.now() - t0; return r; };
const origFold = client.foldOlder.bind(client);
client.foldOlder = (...a: any[]) => { foldOlderCount++; const t0 = performance.now(); const r = origFold(...a); foldOlderMs += performance.now() - t0; return r; };
client.socket = { readyState: 1 }; client.closed = false; client.selectedSessionId = "s1"; client.selectionGeneration = 1; client.historyEpoch = 1;
client.capabilities = new Set(["turn-window-v1"]);
client.typed = async (_m: string, params: any) => {
  rpcCount++;
  await new Promise(r => setTimeout(r, 20));
  const before = params.beforeSeq ?? (typeof params.cursor === "string" ? Number(params.cursor.slice(3)) : Number.MAX_SAFE_INTEGER);
  const after = params.afterSeq ?? 0;
  const page = servePage(before, after, params.limit ?? 4000, params.maxBytes ?? 2 * 1024 * 1024);
  return { events: page.events, hasMore: page.hasMore, lastSeq: events[events.length - 1].seq };
};
const init = servePage(Number.MAX_SAFE_INTEGER, 0, 400, 512 * 1024);
const opener = events.find(e => e.kind === "user_message" && e.msg.promptId === "p-giant-3");
client.turnOpener = opener; client.events = init.events; client.firstSeq = init.events[0].seq; client.lastSeq = init.events[init.events.length - 1].seq; client.historyExhausted = false;
client.rebuildKeepingLiveState(); rebuildCount = 0; rebuildMs = 0;
console.log("Init:", { events: client.events.length, firstSeq: client.firstSeq, turnOpenerSeq: opener.seq, rows: client.rows.size });
for (let step = 1; step <= 25; step++) {
  if (client.historyExhausted || (client.firstSeq ?? 1) <= 1) break;
  const r0 = rpcCount, rb0 = rebuildCount, rbm0 = rebuildMs, f0 = foldOlderCount, fm0 = foldOlderMs;
  const t0 = performance.now();
  await client.loadOlder(undefined, false, true, false);
  const dt = performance.now() - t0;
  console.log(`step ${String(step).padStart(2)}: dt=${dt.toFixed(1)}ms rpcs=${rpcCount-r0} held=${client.events.length} rows=${client.rows.size} firstSeq=${client.firstSeq} fold=${foldOlderCount-f0}(${(foldOlderMs-fm0).toFixed(1)}ms) rebuild=${rebuildCount-rb0}(${(rebuildMs-rbm0).toFixed(1)}ms)`);
  await new Promise(r => setTimeout(r, 5));
}
console.log("TOTAL:", { rpcCount, foldOlderCount, foldOlderMs: foldOlderMs.toFixed(1), rebuildCount, rebuildMs: rebuildMs.toFixed(1) });
