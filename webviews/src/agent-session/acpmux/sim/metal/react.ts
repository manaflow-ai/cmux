// React's half of the Metal transcript's differential check (sim/metal/README.md): a chat's records through the
// page's own reducer (AcpmuxDirectClient replay), turn view and row components, one record a step, and what each
// row draws, read from the rendered DOM and named in the words both halves share (compare.ts `Entry`).
//
// The DOM is the caller's: `installDom` puts a jsdom document on globalThis for the driver; bun tests may bring
// their own. Pane strings come from the generated catalog, so labels read as the page shows them.
import { readFileSync } from "node:fs";
import type { EventRecord } from "../../eventRecord";
import type { Entry } from "./compare";
import { digitsOut, norm } from "./compare";

const scope = globalThis as Record<string, unknown>;

/** A jsdom document as the page's globals, unless the process has one. */
export async function installDom(): Promise<void> {
  const { writeDesignScale } = await import("../../../../../scripts/pages/gen-design-scale.mjs");
  const { writeStrings } = await import("../../../../../scripts/pages/gen-strings.mjs");
  writeDesignScale({ log: () => {} });
  writeStrings({ only: ["agentPane"], ifUnchanged: true, bestEffort: true, log: () => {} });
  scope.__cmuxPaneStrings = JSON.parse(readFileSync(new URL("../../generated/strings.json", import.meta.url), "utf8"));
  if (typeof (scope.document as Document | undefined)?.createElement === "function") return;
  const { JSDOM } = await import("jsdom");
  const dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const window = dom.window as unknown as Record<string, unknown>;
  for (const key of ["window", "document", "navigator", "HTMLElement", "Element", "Node", "ShadowRoot", "MouseEvent",
    "KeyboardEvent", "Event", "CustomEvent", "customElements", "MutationObserver", "DocumentFragment", "SVGElement",
    "HTMLTemplateElement", "localStorage", "getComputedStyle", "requestAnimationFrame", "cancelAnimationFrame"]) {
    const value = key === "window" ? dom.window : window[key];
    scope[key] = typeof value === "function" && /^[a-z]/.test(key) ? (value as (...a: unknown[]) => unknown).bind(dom.window) : value;
  }
  scope.ResizeObserver ??= class { observe() {} unobserve() {} disconnect() {} };
  scope.IntersectionObserver ??= class { observe() {} unobserve() {} disconnect() {} takeRecords() { return []; } };
}

type Row = Record<string, unknown> & { id: string; kind: string };
type Tool = { id?: string; title?: string; status?: string; kind?: string };
type Item = { kind: string; text?: string; tool?: Tool; id?: string };

/** What React draws after each of `records`: one list of entries a record, and any row that failed to render. */
export type ReactRun = { steps: Entry[][]; errors: string[] };

export async function reactRun(records: readonly EventRecord[], sessionId: string, family: string): Promise<ReactRun> {
  const React = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { flushSync } = await import("react-dom");
  const { AcpmuxDirectClient } = await import("../../direct");
  const { turnViewFrom } = await import("../../conversation/turns");
  const { withSubagentLines } = await import("../../subagents/runningTray");
  const { shapeThoughts } = await import("../../conversation/thoughts");
  const { oneRecap } = await import("../../conversation/oneRecap");
  const { withHookRuns } = await import("../../conversation/hookRun");
  const { defaultRegistry } = await import("../../rows/registry");
  const { NoticeRow } = await import("../../rows/NoticeRow");
  const { rowKind } = await import("../../virtualTranscriptModel");
  const document = scope.document as Document;
  const host = document.createElement("div");
  document.body.appendChild(host);
  const root = createRoot(host);
  const errors: string[] = [];
  // A row draws the same for the same fields: rows the turn view rebuilt unchanged are not rendered again.
  const drawn = new Map<string, Entry[]>();
  const draw = (row: Row, expanded: boolean): Entry[] => {
    let id: string;
    try {
      id = `${expanded}|${JSON.stringify(row)}`;
    } catch {
      id = `${expanded}|${row.id}|${Math.random()}`;
    }
    const known = drawn.get(id);
    if (known) return known;
    const Component = (defaultRegistry as Record<string, unknown>)[rowKind(row as never)] ?? NoticeRow;
    let entries: Entry[];
    try {
      flushSync(() =>
        root.render(React.createElement(Component as never, { row, expanded, onToggleActivity: () => {}, sessionId } as never)),
      );
      entries = entriesOf(row, host);
    } catch (error) {
      errors.push(`${row.kind} ${row.id}: ${(error as Error).message}`);
      entries = [{ k: "render-error", text: row.kind, id: row.id }];
    }
    drawn.set(id, entries);
    return entries;
  };

  // biome-ignore lint/suspicious/noExplicitAny: the snapshot's shape is the reducer's
  let snapshot: any;
  const client = AcpmuxDirectClient.replay(sessionId, [...records], (next: unknown) => (snapshot = next));
  const lines = new Map();
  let working = false;
  let since: number | undefined;
  const folds = new Set<string>();
  // biome-ignore lint/suspicious/noExplicitAny: turnViewFrom's last view
  let last: any;
  const steps: Entry[][] = [];
  // The page's clock is the record's: a running call's timer reads the same on every run.
  const wall = Date.now;
  try {
    for (const record of records) {
      Date.now = () => record.at;
      const status = record.kind === "status" ? (record.msg as { status?: string } | undefined)?.status : undefined;
      if (record.kind === "turn_started" || status === "running") {
        if (!working) since = record.at;
        working = true;
      }
      if (record.kind === "turn_result" || status === "ready" || status === "idle") {
        working = false;
        since = undefined;
      }
      client.seekReplay(record.seq);
      if (!snapshot) {
        steps.push([]);
        continue;
      }
      const options = {
        now: record.at, working: working || snapshot.isWorking, clockOffset: snapshot.clockOffsetMs,
        turnStartedAtMs: snapshot.turnStartedAtMs ?? since, agentFamily: family, waitingSteers: snapshot.waitingSteers,
      };
      // The rows App.tsx `allSourceRows` hands the turn view at the default level (Normal: no hook runs, thoughts
      // only while one streams, one recap card).
      const live = working || snapshot.isWorking || snapshot.tailMidTurn === true;
      const shaped = shapeThoughts(oneRecap(withHookRuns(snapshot.rows, false), () => []), live, false);
      const rows = () => withSubagentLines(shaped, lines) as never;
      // No fold the reader opened: the running turn's header stays as the page draws it (its finished calls folded
      // under "Working for", the live one shown), as both halves draw a chat nobody clicked.
      const view = turnViewFrom(rows(), folds, options as never, last);
      last = view;
      steps.push((view.rows as Row[]).flatMap((row) => draw(row, (row.foldOpen as boolean | undefined) ?? folds.has(row.id))));
    }
  } finally {
    Date.now = wall;
  }
  root.unmount();
  host.remove();
  return { steps, errors };
}

const textOf = (node: Element | null | undefined) => (node?.textContent ?? "").trim();
const opened = (node: Element | null | undefined) => node?.getAttribute("aria-expanded") === "true";

/** One row's entries, from its rendered DOM and its model. */
function entriesOf(row: Row, host: Element): Entry[] {
  const id = row.id;
  switch (row.kind) {
    // The running turn's rows are compared as drawn: its "Working for" header, the model's thinking line and the
    // typing dots (their clocks as "#").
    case "thinking-live":
    case "thinking":
    case "typing":
      return [{ k: row.kind, text: digitsOut(textOf(host)), id }];
    case "worked": {
      const header = host.querySelector(".cv-worked");
      const label = digitsOut(textOf(header?.querySelector(".cv-worked__label") ?? header));
      if (row.turnPhase === "running") return [{ k: "working", text: label, open: opened(header), id }];
      return [{ k: "fold", text: label, open: opened(header), id }];
    }
    case "user": {
      const images = Array.isArray(row.images) ? row.images.length : 0;
      if (row.incoming) {
        const from = textOf(host.querySelector(".cv-received__from"));
        const preview = textOf(host.querySelector(".cv-received__preview, .cv-agentmsg__preview") ?? host);
        return [{ k: "received", text: `${from} ${preview}`, id }];
      }
      const text = textOf(host.querySelector(".cv-user__text") ?? host);
      return [{ k: "prompt", text, id }, ...Array.from({ length: images }, (): Entry => ({ k: "image", text: "", id }))];
    }
    case "assistant":
      // `lead`: the reply's words start with a space (a steer's continuation " way is"): CommonMark drops it.
      return [{ k: "reply", text: replyText(host), lead: /^[ \t\u00a0]/.test(host.textContent ?? ""), id }];
    case "turnSummary": {
      const cause = host.querySelector(".cv-turn-error__cause");
      return [...(cause ? [{ k: "failure", text: textOf(cause), id }] : []), { k: "footer", text: "", id }];
    }
    case "activity": {
      const out: Entry[] = [];
      // A thought or note in the stretch counts when the row draws it (Normal draws only a streaming thought).
      const drawnText = norm(host.textContent ?? "");
      for (const header of host.querySelectorAll(".cv-tool.is-toggle:not([data-tool-id])")) {
        out.push({ k: "group", text: digitsOut(textOf(header)), open: opened(header), id });
      }
      for (const item of (row.items as Item[] | undefined) ?? []) {
        if (item.kind === "tool" && item.tool) {
          const node = item.tool.id ? host.querySelector(`[data-tool-id="${CSS.escape(item.tool.id)}"]`) : null;
          if (!node) continue;
          const words = toolWords(textOf(node.querySelector(".cv-tool__text") ?? node));
          out.push({ k: "tool", text: words, failed: item.tool.status === "failed", open: opened(node), id: item.tool.id });
        } else if (item.text && drawnText.includes(norm(item.text).slice(0, 24))) out.push({ k: item.kind, text: item.text, id });
      }
      return out;
    }
    default:
      return [{ k: row.kind, text: textOf(host), id }];
  }
}

/** A reply's words as compared: without its code blocks' headers (the language label, Copy, Wrap), which are
 *  controls the Metal half draws as icons. */
function replyText(host: Element): string {
  const copy = host.cloneNode(true) as Element;
  for (const node of copy.querySelectorAll(".cv-codeblock__header, .cv-codeblock__actions, .cv-table-tools")) node.remove();
  return (copy.textContent ?? "").trim();
}

/** A call's words as compared: its first line, without a running call's timer and the shimmer's second copy. */
function toolWords(text: string): string {
  let line = (text.split("\n")[0] ?? "").replace(/(\d+h )?(\d+m )?\d+s$/, "").replace(/Failed$/, "").trim();
  const half = line.length / 2;
  if (line.length % 2 === 0 && line.slice(0, half) === line.slice(half)) line = line.slice(0, half);
  return line;
}

const CSS = { escape: (value: string) => value.replace(/["\\]/g, "\\$&") };
