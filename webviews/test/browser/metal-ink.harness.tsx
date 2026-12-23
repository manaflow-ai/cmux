// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// The page's transcript with the app's row source beside it, as App.tsx mounts them, for the colours of code the app
// asks for (metal-ink.browser.test.ts): `show` draws a chat of some edits and replies, `press` is a press in the app,
// `ink` asks for colours and waits for them, and `drawn` reads the colours the page's own cards have.
import { useState, useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";
import { VirtualTranscript } from "../../src/agent-session/acpmux/App";
import { toggleTurnFold, turnViewFrom } from "../../src/agent-session/acpmux/conversation/turns";
import { AcpmuxDirectClient } from "../../src/agent-session/acpmux/direct";
import { METAL_ROWS_EVENT, type InkAsk } from "../../src/agent-session/acpmux/metalRows/asked";
import { applyOps } from "../../src/agent-session/acpmux/metalRows/diffRows";
import { MetalRowSource } from "../../src/agent-session/acpmux/metalRows/MetalRowSource";
import type { MetalBatch, MetalInk, MetalRow } from "../../src/agent-session/acpmux/metalRows/schema";
import type { AcpmuxSnapshot } from "../../src/agent-session/acpmux/model";
import { setNativeHost } from "../../src/agent-session/acpmux/native";
import { defaultRegistry } from "../../src/agent-session/acpmux/rows/registry";
import { SimBuilder } from "../../src/agent-session/acpmux/sim/script";
import { call, diff } from "../support/metalCalls";
import "../../src/pages/shared/desktop.css";
import "../../src/agent-session/shared/styles.css";
import "../../src/agent-session/acpmux/styles.css";
import "../../src/agent-session/acpmux/conversation/conversation.css";

export type InkEdit = { path: string; from: string | null; to: string };

const listeners = new Set<() => void>();
const say = () => {
  for (const listener of listeners) listener();
};
/// Resolves once `done` is true, looked at again after each change.
const until = (done: () => boolean) =>
  new Promise<void>((resolve) => {
    const look = () => {
      if (!done()) return;
      listeners.delete(look);
      resolve();
    };
    listeners.add(look);
    look();
  });

const app = { rows: [] as MetalRow[], held: [] as MetalBatch["ops"], list: -1, open: true, bytes: 0 };
const answers = new Map<string, MetalInk>();
const placeOf = ({ id, at }: InkAsk) => `${at} ${id}`;
setNativeHost((method, params) => {
  if (method !== "pane.metalRows" || typeof params.batch !== "string") return Promise.resolve(undefined);
  const batch = JSON.parse(params.batch) as MetalBatch;
  if (batch.g !== app.list) Object.assign(app, { rows: [], held: [], list: batch.g });
  app.held.push(...batch.ops);
  if (!batch.part) app.rows = applyOps(app.rows, app.held.splice(0));
  app.open = batch.part === true;
  if (batch.ink) app.bytes += JSON.stringify(batch.ink).length;
  for (const ink of batch.ink ?? []) answers.set(placeOf(ink), ink);
  say();
  return Promise.resolve({});
});

let snapshot: AcpmuxSnapshot | undefined;
let now = 0;

function Pane() {
  const chat = useSyncExternalStore(
    (listener) => (listeners.add(listener), () => listeners.delete(listener)),
    () => snapshot,
  );
  const [folds, setFolds] = useState(() => new Set<string>());
  const { rows } = turnViewFrom(chat?.rows ?? [], folds, { now, working: false });
  const toggle = (id: string) => setFolds(toggleTurnFold(rows, folds, id));
  return (
    <div className="acpmux-shell">
      <div className="acpmux-main">
        <div className="acpmux-stage">
          <VirtualTranscript
            rows={rows}
            sessionId="metal-ink"
            working={false}
            onToggleActivity={toggle}
            expanded={folds}
          />
          <MetalRowSource
            rows={rows}
            expanded={folds}
            sessionId="metal-ink"
            registry={defaultRegistry}
            onToggleActivity={toggle}
          />
        </div>
      </div>
    </div>
  );
}

const tell = (detail?: Record<string, unknown>) =>
  window.dispatchEvent(new CustomEvent(METAL_ROWS_EVENT, detail && { detail }));

/// Draws a chat of a turn for each reply, the edits in the first, and has the app ask for its rows.
async function show(edits: InkEdit[], ...replies: string[]): Promise<void> {
  const b = new SimBuilder("ink", "edits and a reply with code").prompt("Plan the beds.");
  edits.forEach(({ path, from, to }, at) =>
    call(b, `edit-${at}`, { title: `Edit ${path}`, kind: "edit" }, { content: [diff(path, from, to)] }),
  );
  replies.forEach((reply, at) => {
    if (at > 0) b.prompt("And then?");
    b.say(reply, { chunks: 1 }).turnEnd();
  });
  const { sessionId, events } = b.build();
  const client = AcpmuxDirectClient.replay(sessionId, events, (next) => (snapshot = next));
  client.seekReplay(events.at(-1)!.seq);
  now = events.at(-1)!.at;
  say();
  document.documentElement.dataset.metalRows = "page md";
  tell();
  await until(() => app.rows.length > 1 && !app.open);
}

/// A press in the app on row `id`'s disclosure.
async function press(id: string): Promise<void> {
  const row = app.rows.find((one) => one.id === id)!;
  tell({ id, action: row.toggle });
  await until(() => app.rows.find((one) => one.id === id)?.open !== row.open);
}

/// The app's asks, and the answers once each has come.
async function ink(asks: InkAsk[]): Promise<MetalInk[]> {
  for (const ask of asks) answers.delete(placeOf(ask));
  tell({ ink: asks });
  await until(() => asks.every((ask) => answers.has(placeOf(ask))));
  return asks.map((ask) => answers.get(placeOf(ask))!);
}

/// Each code and edit card on the page, in its order: each line's characters, by color, slant and weight.
function drawn(): string[][] {
  const look = (text: Node) => {
    const { color, fontStyle, fontWeight } = getComputedStyle(text.parentElement!);
    return `${color}${fontStyle === "italic" ? " italic" : ""}${Number(fontWeight) >= 600 ? " bold" : ""}`;
  };
  return [...document.querySelectorAll("diffs-container")].map((card) =>
    [...card.shadowRoot!.querySelectorAll("[data-line]")].map((line) => {
      const texts = document.createTreeWalker(line, NodeFilter.SHOW_TEXT);
      const chars: string[] = [];
      while (texts.nextNode()) {
        const style = look(texts.currentNode);
        for (const char of texts.currentNode.textContent!.replace(/\n$/, "")) chars.push(`${char} ${style}`);
      }
      return chars.join("\n");
    }),
  );
}

const root = document.getElementById("root")!;
document.documentElement.style.height = document.body.style.height = "100%";
document.body.style.margin = "0";
Object.assign(root.style, { height: "100%", display: "flex", flexDirection: "column" });
createRoot(root).render(<Pane />);

const page = { show, press, ink, drawn, rows: () => app.rows, bytes: () => app.bytes };
export type MetalInkPage = typeof page;
(window as unknown as { __metalInk: MetalInkPage }).__metalInk = page;
