// l10n-allow-file: bench fixture prompts and replies, not shipped UI.
// A long chat in the real transcript with the app's row source beside it, as App.tsx mounts them
// (src/agent-session/acpmux/metalRows), for bench/metal-rows-page.bench.ts: `open` draws a chat of so
// many turns, `ask` has the app ask for its rows, and `stream` sends a reply into it, a chunk a task.
// `own` is the time the source's own code took in each task it ran in.
import { useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";
import { VirtualTranscript } from "../../src/agent-session/acpmux/App";
import { turnViewFrom } from "../../src/agent-session/acpmux/conversation/turns";
import { AcpmuxDirectClient } from "../../src/agent-session/acpmux/direct";
import { METAL_ROWS_EVENT } from "../../src/agent-session/acpmux/metalRows/asked";
import { MetalRowSource } from "../../src/agent-session/acpmux/metalRows/MetalRowSource";
import { RowSource } from "../../src/agent-session/acpmux/metalRows/RowSource";
import type { MetalBatch } from "../../src/agent-session/acpmux/metalRows/schema";
import type { AcpmuxRow, AcpmuxSnapshot } from "../../src/agent-session/acpmux/model";
import { setNativeHost } from "../../src/agent-session/acpmux/native";
import { defaultRegistry } from "../../src/agent-session/acpmux/rows/registry";
import { gardenChunk, gardenRun } from "../support/metalBenchChat";
import "../../src/pages/shared/desktop.css";
import "../../src/agent-session/shared/styles.css";
import "../../src/agent-session/acpmux/styles.css";
import "../../src/agent-session/acpmux/conversation/conversation.css";

const app = { posts: 0, bytes: 0, rows: 0, open: true, changed: 0 };
setNativeHost((method, params) => {
  if (method !== "pane.metalRows") return Promise.resolve(undefined);
  const text = params.batch as string;
  // The head of it only: the app reads the whole in a process of its own.
  const head = JSON.parse(`${text.slice(0, text.indexOf(',"ops":'))}}`) as MetalBatch;
  app.posts += 1;
  app.bytes += text.length;
  app.rows = head.count;
  app.open = head.part === true;
  app.changed = performance.now();
  return new Promise((done) => setTimeout(() => done({}), 0));
});

/// The source's own code, outermost calls only, by the task they ran in.
const own: number[] = [];
let depth = 0;
let spent = 0;
let running = false;
/// Comes after the task it is posted in and before any the source posts in it.
const taskEnd = new MessageChannel();
taskEnd.port1.onmessage = () => {
  own.push(spent);
  spent = 0;
  running = false;
};
const source = RowSource.prototype as unknown as Record<string, (...args: unknown[]) => unknown>;
for (const name of ["update", "disclosed", "captured", "answered", "step", "work", "flush"]) {
  const run = source[name]!;
  // The name is what the bench's profile knows the source's own time by.
  source[name] = function metalRowsOwn(this: RowSource, ...args: unknown[]) {
    if (depth > 0) return run.apply(this, args);
    if (!running) taskEnd.port2.postMessage(0);
    running = true;
    depth = 1;
    const from = performance.now();
    try {
      return run.apply(this, args);
    } finally {
      depth = 0;
      spent += performance.now() - from;
    }
  };
}

type Shown = { rows: readonly AcpmuxRow[]; expanded: ReadonlySet<string>; working: boolean };
let shown: Shown = { rows: [], expanded: new Set(), working: false };
const listeners = new Set<() => void>();
const show = (next: Shown) => {
  shown = next;
  for (const listener of listeners) listener();
};
let client: AcpmuxDirectClient | undefined;
const clientRef = {
  get current() {
    return client;
  },
};

function Pane() {
  const { rows, expanded, working } = useSyncExternalStore(
    (listener) => (listeners.add(listener), () => listeners.delete(listener)),
    () => shown,
  );
  return (
    <div className="acpmux-shell">
      <div className="acpmux-main">
        <div className="acpmux-stage">
          <VirtualTranscript
            rows={rows as AcpmuxRow[]}
            sessionId="metal-rows"
            working={working}
            jumpButton
            onToggleActivity={() => {}}
            expanded={expanded as Set<string>}
          />
          <MetalRowSource
            rows={rows}
            expanded={expanded}
            sessionId="metal-rows"
            registry={defaultRegistry}
            onToggleActivity={() => {}}
            client={clientRef}
          />
        </div>
      </div>
    </div>
  );
}

const steps: number[] = [];
let draw = () => {};

/// A chat of `turns` turns, every turn open or folded, and a prompt a reply of `chunks` chunks answers.
function open(turns: number, everyTurn: boolean, chunks: number): number {
  const scenario = gardenRun(turns);
  let { seq, at } = scenario.events.at(-1)!;
  const record = (dir: string, kind: string, msg: Record<string, unknown>) => {
    seq += 1;
    at += 50;
    scenario.events.push({ sessionId: scenario.sessionId, seq, at, dir, kind, msg });
    return seq;
  };
  record("mux", "user_message", { text: "One more, at length.", promptId: "p-last", turnId: "t-last", client: "pane" });
  record("mux", "turn_started", { turnId: "t-last", promptId: "p-last" });
  for (let chunk = 0; chunk < chunks; chunk += 1) {
    const update = {
      sessionUpdate: "agent_message_chunk",
      messageId: "m-last",
      content: { type: "text", text: gardenChunk(chunk) },
    };
    const params = { sessionId: "agent-1", update };
    steps.push(record("in", "agent_message_chunk", { jsonrpc: "2.0", method: "session/update", params }));
  }
  let snapshot: AcpmuxSnapshot | undefined;
  client = AcpmuxDirectClient.replay(scenario.sessionId, scenario.events, (next) => (snapshot = next));
  client.seekReplay(steps[0]! - 1);
  const folds = { has: (id: string) => everyTurn && !id.includes("p-last") } as ReadonlySet<string>;
  let last: ReturnType<typeof turnViewFrom> | undefined;
  draw = () => {
    last = turnViewFrom(snapshot!.rows, folds, { now: at, working: true }, last);
    show({ rows: last.rows, expanded: folds, working: true });
  };
  draw();
  return shown.rows.length;
}

/// fixed-wait: a bench's pace, which its numbers are measured at.
const pause = (ms: number) => new Promise((done) => setTimeout(done, ms));

/// Has the app ask for the rows (`page`, or `page md` for a reply's blocks), and waits until it has them all and no
/// more come.
async function ask(rows: string): Promise<void> {
  document.documentElement.dataset.metalRows = rows;
  window.dispatchEvent(new Event(METAL_ROWS_EVENT));
  // fixed-wait: a list has no last post; it is whole once none has come for half a second.
  while (app.open || performance.now() - app.changed < 500) await pause(50);
}

/// Sends the reply, a chunk every `every` ms.
async function stream(every: number): Promise<void> {
  for (const step of steps) {
    client!.seekReplay(step);
    draw();
    // fixed-wait: the pace the reply streams at.
    await pause(every);
  }
}

const take = () => {
  const out = { ...app, own: own.splice(0) };
  app.posts = app.bytes = 0;
  return out;
};

const root = document.getElementById("root")!;
document.documentElement.style.height = document.body.style.height = "100%";
document.body.style.margin = "0";
Object.assign(root.style, { height: "100%", display: "flex", flexDirection: "column" });
createRoot(root).render(<Pane />);

export type MetalRowsPage = { open: typeof open; ask: typeof ask; stream: typeof stream; take: typeof take };
(window as unknown as { __metalRows: MetalRowsPage }).__metalRows = { open, ask, stream, take };
