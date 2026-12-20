import { AcpmuxDirectClient, type EventRecord } from "./src/agent-session/acpmux/direct";
import { rowFrameKey, type AcpmuxRow } from "./src/agent-session/acpmux/model";
import { prng } from "./bench/godFixture";
import { FakeDaemon, logFor, VirtualClock } from "./bench/stateGrowth";

const SESSION = "frames-chat";
function chunked(): EventRecord[] {
  const base = logFor(SESSION, "small", { turns: 8, checkpoints: [3, 6], depth: 3, chainEvery: 4, imageEvery: 5 });
  const out: EventRecord[] = [];
  for (const event of base.events) {
    const update = event.msg?.params?.update;
    const text = update?.content?.text;
    if (event.kind !== "agent_message_chunk" || typeof text !== "string") { out.push(event); continue; }
    const words = text.match(/\S+\s*/g) ?? [text];
    for (let at = 0; at < words.length; at += 3) {
      const content = { type: "text", text: words.slice(at, at + 3).join("") };
      out.push({ ...event, msg: { ...event.msg, params: { ...event.msg.params, update: { ...update, content } } } });
    }
  }
  return out.map((event, index) => ({ ...event, seq: index + 1 }));
}
const events = chunked();
const firstTurn = events.findIndex((e) => e.kind === "turn_result") + 1;
const live = events.slice(firstTurn);
const isMessage = (row: AcpmuxRow) => row.kind === "user" || row.kind === "assistant";
(globalThis as Record<string, unknown>).window ??= globalThis;

async function play(seed: number, lose: number, reconnect: boolean) {
  const clock = new VirtualClock().install();
  try {
    const daemon = new FakeDaemon();
    daemon.add({ sessionId: SESSION, cwd: "/home/dev/x", title: "x", harness: "claude", status: "running", updatedAt: clock.now }, events.slice(0, firstTurn));
    const snapshots: unknown[] = [];
    let client: AcpmuxDirectClient | undefined;
    void AcpmuxDirectClient.connect(
      { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1:1/", token: "t", sessionId: SESSION },
      (snapshot: { rows: readonly AcpmuxRow[] }) => snapshots.push(snapshot.rows.filter(isMessage).map((row) => [rowFrameKey(row), row.text ?? ""])),
      undefined,
      daemon.open,
    ).then((v) => (client = v));
    for (let step = 0; step < 200 && !client; step++) await clock.advance(10);
    await clock.advance(50);
    const random = prng(seed);
    for (const event of live) daemon.sessions.get(SESSION)!.history.push(event);
    for (let index = 0; index < live.length; index++) {
      if (reconnect && index === Math.floor(live.length / 2)) { daemon.drop(); await clock.advance(5_000); }
      const event = live[index]!;
      if (event.kind !== "turn_result" && random() < lose) continue;
      daemon.deliver(event);
      await clock.advance(16);
    }
    await clock.advance(120_000);
    client!.close();
    return snapshots.length;
  } finally {
    clock.uninstall();
  }
}

const t0 = performance.now();
let snaps = 0;
for (const reconnect of [false, true])
  for (const lose of [0, 0.05, 0.15])
    for (const seed of [1, 2, 3])
      snaps += await play(seed, lose, reconnect);
console.log("Total play ms:", (performance.now() - t0).toFixed(1), "snaps:", snaps, "live events:", live.length);
