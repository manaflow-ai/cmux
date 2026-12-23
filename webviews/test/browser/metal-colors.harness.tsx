// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// The page's transcript with the app's row source beside it, as App.tsx mounts them, for the theme's colours the page
// tells the app (metalRows/colors.ts, metal-colors.browser.test.ts): `theme` applies a theme as the host does (the shared
// web theme, then the pane's), `show` draws a chat of two turns up to the first, `more` lets the second come, and `batches`
// is every batch the app was sent; `display` is the host's display event, for the chat's look (metalRows/look.ts).
import { useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";
import { VirtualTranscript } from "../../src/agent-session/acpmux/App";
import { setChatDisplay } from "../../src/agent-session/acpmux/chatDisplay";
import { turnViewFrom } from "../../src/agent-session/acpmux/conversation/turns";
import { AcpmuxDirectClient } from "../../src/agent-session/acpmux/direct";
import { METAL_ROWS_EVENT } from "../../src/agent-session/acpmux/metalRows/asked";
import { MetalRowSource } from "../../src/agent-session/acpmux/metalRows/MetalRowSource";
import type { MetalBatch } from "../../src/agent-session/acpmux/metalRows/schema";
import type { AcpmuxSnapshot } from "../../src/agent-session/acpmux/model";
import { setNativeHost } from "../../src/agent-session/acpmux/native";
import { applyPaneTheme } from "../../src/agent-session/acpmux/paneTheme";
import { defaultRegistry } from "../../src/agent-session/acpmux/rows/registry";
import { SimBuilder } from "../../src/agent-session/acpmux/sim/script";
import "../../src/pages/shared/desktop.css";
import "../../src/ui/glass/glass.css";
import "../../src/agent-session/shared/styles.css";
import "../../src/agent-session/acpmux/styles.css";
import "../../src/agent-session/acpmux/conversation/conversation.css";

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

const batches: MetalBatch[] = [];
setNativeHost((method, params) => {
  if (method !== "pane.metalRows" || typeof params.batch !== "string") return Promise.resolve(undefined);
  batches.push(JSON.parse(params.batch) as MetalBatch);
  say();
  return Promise.resolve({});
});

let snapshot: AcpmuxSnapshot | undefined;
let client: AcpmuxDirectClient | undefined;
let last = 0;
const folds = new Set<string>();

function Pane() {
  const chat = useSyncExternalStore(
    (listener) => (listeners.add(listener), () => listeners.delete(listener)),
    () => snapshot,
  );
  const { rows } = turnViewFrom(chat?.rows ?? [], folds, { now: Date.now(), working: false });
  return (
    <div className="acpmux-shell">
      <div className="acpmux-main">
        <div className="acpmux-stage">
          <VirtualTranscript
            rows={rows}
            sessionId="metal-colors"
            working={false}
            onToggleActivity={() => {}}
            expanded={folds}
          />
          <MetalRowSource
            rows={rows}
            expanded={folds}
            sessionId="metal-colors"
            registry={defaultRegistry}
            onToggleActivity={() => {}}
          />
        </div>
      </div>
    </div>
  );
}

type Host = { cmuxTheme?: { apply(payload: unknown): void } };

/// A theme as the host applies one (AgentPaneTheme.swift `script`): the shared web theme, then the pane's.
function theme(web: unknown, agent: Record<string, unknown>): void {
  (window as Host).cmuxTheme?.apply(web);
  applyPaneTheme(agent);
}

/// Draws a chat of two turns, up to the end of the first, and has the app ask for its rows.
async function show(): Promise<void> {
  const b = new SimBuilder("colors", "a chat in the theme's colours")
    .prompt("Sort the seed packets by the month they go in.")
    .say("Twelve piles, **March** the tallest; see `packets.txt`.", { chunks: 1 })
    .turnEnd();
  const first = b.events.at(-1)!.seq;
  b.prompt("And the ones with no month?").say("They go in the drawer, by colour.", { chunks: 1 }).turnEnd();
  const { sessionId, events } = b.build();
  last = events.at(-1)!.seq;
  client = AcpmuxDirectClient.replay(sessionId, events, (next) => (snapshot = next));
  client.seekReplay(first);
  say();
  document.documentElement.dataset.metalRows = "page md";
  window.dispatchEvent(new CustomEvent(METAL_ROWS_EVENT));
  await until(() => batches.some((batch) => !batch.part && batch.count > 1));
}

/// The second turn comes; resolves with the batches that carry it, through the one that ends its change (no `part`).
async function more(): Promise<MetalBatch[]> {
  const before = batches.length;
  client!.seekReplay(last);
  say();
  const since = () => batches.slice(before);
  await until(() => since().some((batch) => batch.ops.length > 0) && !since().at(-1)!.part);
  return since();
}

/// Resolves once `count` batches carried colours.
const colored = (count: number) => until(() => batches.filter((batch) => batch.colors).length >= count);

/// The host's `display` event (chatDisplay.ts): the person's chat display keys.
const display = (values: Record<string, unknown>) => setChatDisplay(values);
/// Every look the app was told, and a wait until it was told `count`.
const looks = () => batches.flatMap((batch) => (batch.look ? [batch.look] : []));
const looked = (count: number) => until(() => looks().length >= count);

const root = document.getElementById("root")!;
document.documentElement.style.height = document.body.style.height = "100%";
document.body.style.margin = "0";
Object.assign(root.style, { height: "100%", display: "flex", flexDirection: "column" });
createRoot(root).render(<Pane />);

const page = { theme, show, more, colored, display, looks, looked, batches: () => batches };
export type MetalColorsPage = typeof page;
(window as unknown as { __metalColors: MetalColorsPage }).__metalColors = page;
