// The app's side of the Metal transcript's rows (src/agent-session/acpmux/metalRows): a simulated chat
// drawn by the real reducer and turn view, the page's row source mounted on it, and the ordered list the
// app keeps from what it is sent.
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "./domTeardown";
import { applyOps } from "../../src/agent-session/acpmux/metalRows/diffRows";
import type { ChatFind } from "../../src/agent-session/acpmux/conversation/chatFind";
import type { Reveal } from "../../src/agent-session/acpmux/metalRows/go";
import type {
  MetalBatch,
  MetalFind,
  MetalPic,
  MetalRow,
  MetalGo,
} from "../../src/agent-session/acpmux/metalRows/schema";
import type { AcpmuxRow, AcpmuxSnapshot } from "../../src/agent-session/acpmux/model";
import type { OverlayRect } from "../../src/agent-session/acpmux/session-info/native/overlays";
import type { SimScenario } from "../../src/agent-session/acpmux/sim/script";

const scope = globalThis as Record<string, unknown>;
const DOM_GLOBALS = [
  "Node",
  "HTMLElement",
  "HTMLAnchorElement",
  "DOMParser",
  "NodeFilter",
  "Element",
  "SVGElement",
  "Event",
  "CustomEvent",
  "MouseEvent",
  "MutationObserver",
  "customElements",
  "DocumentFragment",
  "Range",
  "DOMRect",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;

export type HarnessOptions = {
  /** The page has time for one row at a time, and does the next in its next turn. */
  busy?: boolean;
  /** The app draws a reply's parsed Markdown. */
  markdown?: boolean;
  /** The transcript's rows, in place of the chat's. */
  rows?: () => readonly AcpmuxRow[];
  /** What the pane provides around its transcript. */
  around?: (transcript: ReactNode) => ReactNode;
  /** The host's answer to any other call. */
  host?: (method: string, params: Record<string, unknown>) => unknown;
  githubRepository?: string;
};

export async function metalRowsHarness(scenario: SimScenario, options: HarnessOptions = {}) {
  const { around = (transcript) => transcript, host, githubRepository } = options;
  const asks = options.markdown ? "page md" : "page";
  const dom = new JSDOM(`<!doctype html><html data-metal-rows="${asks}"><body><main></main></body></html>`, {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const window = dom.window as unknown as Record<string, unknown>;
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    CSS: { escape: (value: string) => value.replace(/["\\]/g, "\\$&") },
    IS_REACT_ACT_ENVIRONMENT: true,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  };
  for (const name of DOM_GLOBALS) globals[name] = window[name];
  // What a busy page put off: a message a turn. The runtime's own channel delivers them all in one.
  const later: (() => void)[] = [];
  if (options.busy)
    globals.MessageChannel = class {
      port1: { onmessage?: () => void } = {};
      port2 = { postMessage: () => void later.push(() => this.port1.onmessage?.()) };
    };
  const saved = Object.keys(globals).map((key): [string, boolean, unknown] => [key, key in scope, scope[key]]);
  Object.assign(scope, globals);
  // The page's clock moves only for a busy page, by more than a slice at each look: what is sent does not
  // depend on how fast this machine is.
  const { now } = performance;
  let looks = 0;
  performance.now = () => (options.busy ? (looks += 100) : 0);

  const { AcpmuxDirectClient } = await import("../../src/agent-session/acpmux/direct");
  const { setNativeHost } = await import("../../src/agent-session/acpmux/native");
  const { defaultRegistry } = await import("../../src/agent-session/acpmux/rows/registry");
  const { turnViewFrom, toggleTurnFold } = await import("../../src/agent-session/acpmux/conversation/turns");
  const { resetAnnotationStore } = await import("../../src/agent-session/acpmux/annotations/annotationModel");
  const { resetPageSpaces } = await import("../../src/agent-session/acpmux/conversation/disclosureStore");
  const { resetTranscriptDisclosure } =
    await import("../../src/agent-session/acpmux/conversation/transcriptDisclosureModel");
  const { TranscriptDisclosureProvider } =
    await import("../../src/agent-session/acpmux/conversation/transcriptDisclosure");
  const { SubagentClockContext } = await import("../../src/agent-session/acpmux/subagents/subagentGroupModel");
  const { PromptMarksSession } = await import("../../src/agent-session/acpmux/threadMinimap/promptMarks");
  const { MetalRowSource } = await import("../../src/agent-session/acpmux/metalRows/MetalRowSource");
  await import("../../src/agent-session/acpmux/metalRows/Source");
  const { translate } = await import("../../src/agent-session/acpmux/i18n");
  const { readRow } = await import("../../src/agent-session/acpmux/metalRows/readRow");
  const { isBubble } = await import("../../src/agent-session/acpmux/metalRows/projectRow");
  const { rowKind } = await import("../../src/agent-session/acpmux/virtualTranscriptModel");
  const { ChatFindScope } = await import("../../src/agent-session/acpmux/conversation/ChatFindScope");
  const { appFindAnchor } = await import("../../src/agent-session/acpmux/metalRows/asked");

  const app = {
    rows: [] as MetalRow[],
    batches: [] as MetalBatch[],
    held: [] as MetalBatch["ops"],
    generation: 0,
    next: 0,
    /** Whether the app reads a post: `lost` asks for the list again, `unread` says nothing. */
    reads: undefined as ((batch: MetalBatch) => "lost" | "unread" | undefined) | undefined,
    /** Times the page said it sends no more. */
    gaveUp: 0,
    /** Whether the chat goes on after its list. */
    goesOn: false,
    /** What the page last said it draws over the transcript. */
    over: undefined as OverlayRect[] | undefined,
    /** Presses of the page's Jump to latest. */
    jumps: 0,
    /** The pictures it was sent, each with the list it had then. */
    pics: [] as { pic: MetalPic; rows: MetalRow[] }[],
    /** What the page's Find looks for, as its list says since it began. */
    find: undefined as MetalFind | undefined,
    /** The presses whose words the clipboard took, and what the button says then. */
    copied: [] as { id: string; action: string; word: string }[],
    /** What the page brought into view, each with the list it had then. */
    went: [] as { go: MetalGo; rows: MetalRow[] }[],
  };
  const findRef: { current: ChatFind | undefined } = { current: undefined };
  const overHeard: (() => void)[] = [];
  setNativeHost((method, params) => {
    if (method === "pane.sessionInfo.overlays") {
      app.over = params.rects as OverlayRect[];
      for (const heard of overHeard.splice(0)) heard();
    }
    if (method !== "pane.metalRows") return Promise.resolve(host?.(method, params));
    if (params.jump) app.jumps += 1;
    if (params.gaveUp) app.gaveUp += 1;
    if (params.copied) app.copied.push(params.copied as (typeof app.copied)[number]);
    if (params.batch === undefined) return Promise.resolve({});
    const batch = JSON.parse(params.batch as string) as MetalBatch;
    app.batches.push(batch);
    const unread = app.reads?.(batch);
    if (unread) return Promise.resolve({ resync: unread === "lost" });
    if (batch.g !== app.generation)
      Object.assign(app, { generation: batch.g, next: 0, rows: [], held: [], find: undefined, goesOn: false });
    if (batch.n !== app.next) return Promise.resolve({ resync: true });
    app.next += 1;
    app.find = batch.find ?? app.find;
    app.goesOn = batch.goesOn ?? app.goesOn;
    app.held.push(...batch.ops);
    if (batch.part) return Promise.resolve({});
    app.rows = applyOps(app.rows, app.held);
    app.held = [];
    if (app.rows.length !== batch.count)
      throw new Error(`the app has ${app.rows.length} rows, the page ${batch.count}`);
    for (const pic of batch.pics ?? []) app.pics.push({ pic, rows: app.rows });
    if (batch.go) app.went.push({ go: batch.go, rows: app.rows });
    return Promise.resolve({});
  });

  let snapshot: AcpmuxSnapshot | undefined;
  const client = AcpmuxDirectClient.replay(scenario.sessionId, [...scenario.events], (next) => (snapshot = next));
  let folds = new Set<string>();
  let sends = 0;
  let goesOn = false;
  let reveal: Reveal | undefined;
  let last: ReturnType<typeof turnViewFrom> | undefined;
  let shape = "";
  let found: string[][] = [];
  let rendered: string[] = [];
  let step = -1;
  let working = false;
  let since: number | undefined;
  let root: Root | undefined;
  const container = dom.window.document.querySelector("main")!;

  const viewed = (): readonly AcpmuxRow[] => {
    if (options.rows) return options.rows();
    if (!snapshot) return [];
    last = turnViewFrom(
      snapshot.rows,
      folds,
      {
        now: scenario.steps[Math.max(0, step)]!.at,
        working: working || snapshot.isWorking,
        clockOffset: snapshot.clockOffsetMs,
        turnStartedAtMs: snapshot.turnStartedAtMs ?? since,
        agentFamily: scenario.family,
        waitingSteers: snapshot.waitingSteers,
      },
      last,
    );
    return last.rows;
  };
  const toggle = (id: string) => {
    folds = toggleTurnFold(last?.rows ?? [], folds, id);
    draw();
  };
  const draw = () => {
    const rows = viewed();
    root!.render(
      <SubagentClockContext.Provider value={snapshot?.clockOffsetMs ?? 0}>
        {around(
          <MetalRowSource
            rows={rows}
            sends={sends}
            goesOn={goesOn}
            reveal={reveal}
            expanded={folds}
            sessionId={scenario.sessionId}
            registry={defaultRegistry}
            onToggleActivity={toggle}
            client={{ current: client }}
            githubRepository={githubRepository}
          />,
        )}
        <ChatFindScope
          rows={snapshot?.rows ?? []}
          shown={rows}
          openFold={(fold) => folds.has(fold) || toggle(fold)}
          readAnchor={appFindAnchor}
          findRef={findRef}
        >
          {() => null}
        </ChatFindScope>
      </SubagentClockContext.Provider>,
    );
  };
  /** Lets the page's own later work (a slice, a message port, an answered call) run. */
  const settle = async (turns = 6) => {
    for (let turn = 0; turn < turns; turn += 1)
      await act(async () => {
        await new Promise((done) => setImmediate(done));
        later.shift()?.();
      });
  };
  const seek = (to: number) => {
    for (; step < to;) {
      step += 1;
      const at = scenario.steps[step]!;
      if (at.type !== "event") continue;
      const event = scenario.events.find((one) => one.seq === at.seq)!;
      const status = event.kind === "status" ? event.msg?.status : undefined;
      if (event.kind === "turn_started" || status === "running") {
        if (!working) since = event.at;
        working = true;
      }
      if (event.kind === "turn_result" || status === "ready") {
        working = false;
        since = undefined;
      }
      client.seekReplay(at.seq);
    }
  };
  root = createRoot(container);

  return {
    app,
    dom,
    /** The transcript's rows after step `to`, and the app's list once it has them, or `turns` turns of the page later. */
    async at(to: number, turns?: number): Promise<MetalRow[]> {
      seek(to);
      await act(async () => draw());
      await settle(turns);
      return app.rows;
    },
    /** The chat's rows as the transcript has them now. */
    rows: () => last?.rows ?? [],
    /** `from`: where the app has the button. */
    async press(id: string, action = "toggle", from?: readonly number[]): Promise<MetalRow[]> {
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.CustomEvent("cmux-metal-rows", { detail: { id, action, from } }));
      });
      await settle();
      return app.rows;
    },
    /** The app says anything else, as `detail`. */
    async say(detail: Record<string, unknown>) {
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.CustomEvent("cmux-metal-rows", { detail }));
      });
      await settle();
    },
    /** The app says whether its transcript is at the chat's end, and which row its reader is on. */
    async following(following: boolean, reader?: string) {
      for (const detail of [{ following }, ...(reader === undefined ? [] : [{ reader }])])
        await act(async () => {
          dom.window.dispatchEvent(new dom.window.CustomEvent("cmux-metal-rows", { detail }));
        });
    },
    /** The reader does `act` in Find's bar. */
    async find(does: (find: ChatFind) => void) {
      await act(async () => does(findRef.current!));
      await settle();
      return app.find;
    },
    /** The app asks for the pictures `ids`, and has an answer for each. */
    async pictures(ids: readonly string[]) {
      const had = app.pics.length;
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.CustomEvent("cmux-metal-rows", { detail: { pics: ids } }));
      });
      const answers = () => app.pics.slice(had).filter(({ pic }) => ids.includes(pic.id));
      while (answers().length < ids.length) await settle(1);
      return answers();
    },
    settle,
    /** What the page draws over the transcript, once its report has `count` of them (it measures each frame). */
    async over(count: number): Promise<OverlayRect[]> {
      while (app.over?.length !== count)
        await act(async () => {
          await new Promise<void>((heard) => overHeard.push(heard));
        });
      return app.over;
    },
    /** The page holds the chat's rows up to those it has, or all of them. */
    async endsEarly(early: boolean) {
      goesOn = early;
      await act(async () => draw());
      await settle();
    },
    /** The reader sends a prompt from the composer; its row is not in the chat yet. */
    async send() {
      sends += 1;
      await act(async () => draw());
      await settle();
    },
    /** The pane brings row `rowId` into view, opening `fold` over it, or no longer does. */
    async reveal(rowId: string | undefined, does: { toolId?: string; land?: true; fold?: string } = {}) {
      const { toolId = "", land, fold } = does;
      reveal = rowId === undefined ? undefined : { rowId, key: (reveal?.key ?? 0) + 1, toolId, ...(land && { land }) };
      await act(async () => (fold ? toggle(fold) : draw()));
      await settle();
      return app.went;
    },
    /** The components last drawn (`drawn`), as `drawnShape` says the app's rows. */
    shape: () => shape,
    /** The cards of what a read or a search found among them, as `foundWords` says the app's. */
    found: () => found,
    /** The words of each output among them that is drawn as Markdown. */
    rendered: () => rendered,
    /** Every row as its own component draws it, read off the page (readRow.ts), in drawnWords' form. */
    async drawn(): Promise<string[]> {
      const page = dom.window.document.createElement("section");
      const shown = createRoot(page);
      const rows = last?.rows ?? [];
      await act(async () =>
        shown.render(
          <SubagentClockContext.Provider value={snapshot?.clockOffsetMs ?? 0}>
            <PromptMarksSession.Provider value={scenario.sessionId}>
              <TranscriptDisclosureProvider sessionId={scenario.sessionId}>
                {rows.map((row) => {
                  const Row = defaultRegistry[rowKind(row)];
                  return (
                    <article key={row.id} data-id={row.id}>
                      {Row && (
                        <Row
                          row={row}
                          sessionId={scenario.sessionId}
                          expanded={row.foldOpen ?? folds.has(row.id)}
                          onToggleActivity={toggle}
                        />
                      )}
                    </article>
                  );
                })}
              </TranscriptDisclosureProvider>
            </PromptMarksSession.Provider>
          </SubagentClockContext.Provider>,
        ),
      );
      const out = rows.flatMap((row, at): MetalRow[] => {
        const node = page.children[at]!;
        if (row.kind === "date")
          return isBubble(rows[at + 1]) ? [] : [{ id: "", v: 0, k: "note", date: node.textContent ?? "" }];
        const read = readRow(node, { row, id: row.id, last: new Map(), now: Date.now(), t: translate }).rows;
        const date = rows[at - 1]?.kind === "date" ? page.children[at - 1]!.textContent : undefined;
        const text = shownWords(node.querySelector(".cv-reply, .cv-user__text"));
        const open = node.querySelector(".cv-user__more")?.getAttribute("aria-expanded") === "true";
        if (isBubble(row))
          return [
            { id: "", v: 0, k: "prompt", ...(date && { date }), text, ...(open && { open }) },
            ...read.filter(({ k }) => k !== "prompt"),
          ];
        if (row.kind === "assistant") return text ? [{ id: "", v: 0, k: "text", text }] : [];
        return read;
      });
      const boxes = [...page.querySelectorAll(".cv-run-scroll")].map((box) => box.querySelectorAll(".cv-tool").length);
      const files = [...page.querySelectorAll(".cv-edit-diff:not([data-flat])")].map((file) => {
        const empty = file.querySelector(".cv-edit-diff__empty")?.textContent;
        const name = file.querySelector(".cv-edit-diff__name")?.textContent;
        const inset = file.closest(".cv-tool-group")?.matches(":not(.is-flat)");
        const wraps = file.getAttribute("data-wrap") === "true";
        return [inset && "inset", name, empty, wraps && "wraps"].filter(Boolean).join(" ");
      });
      // A server's call is read as text, which has no such choice in the app.
      const inCall = (block: Element) =>
        block.closest(".cv-mcp-call") ?? block.closest(".cv-tool-detail")?.querySelector(".cv-mcp-call__name");
      const wraps = [...page.querySelectorAll(".cv-shell__body, .cv-tool-output")]
        .filter((block) => !inCall(block))
        .map((block) => block.getAttribute("data-wrap"));
      shape = `boxes ${boxes.join()}; files ${files.join()}; outputs wrap ${wraps.join()}`;
      found = [...page.querySelectorAll(".cv-filematches, .cv-filepeek")].map(cardWords);
      rendered = [...page.querySelectorAll(".cv-tool-output__markdown")].map((output) => output.textContent);
      await act(async () => shown.unmount());
      return drawnWords(out);
    },
    /** Turns the ask on or off, as the app does. */
    async ask(on: boolean) {
      if (on) dom.window.document.documentElement.dataset.metalRows = asks;
      else delete dom.window.document.documentElement.dataset.metalRows;
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.CustomEvent("cmux-metal-rows"));
      });
      await settle();
    },
    async close() {
      await act(async () => root?.unmount());
      setNativeHost(undefined);
      resetAnnotationStore();
      resetPageSpaces();
      resetTranscriptDisclosure();
      performance.now = now;
      await teardownDom(saved, { window: dom.window });
    },
  };
}

export type MetalRowsHarness = Awaited<ReturnType<typeof metalRowsHarness>>;

/** Opens every line of the app's list, from it. */
export async function openAll(pane: MetalRowsHarness): Promise<void> {
  const shut = () => pane.app.rows.find((row) => (row.k === "head" || row.k === "line") && row.toggle && !row.open);
  for (let row = shut(); row; row = shut()) await pane.press(row.id, row.toggle);
}

/** The words of `node`; those of a chip's shut panel do not show. */
function shownWords(node: Element | null): string {
  const shown = node?.cloneNode(true) as Element | undefined;
  for (const shut of shown?.querySelectorAll("[inert]") ?? []) shut.remove();
  return shown?.textContent ?? "";
}

/** What the page's card of a read or a search says, a line each: `> ` before one that opens its file. */
function cardWords(card: Element): string[] {
  const said = (selector: string) => card.querySelector(selector)?.textContent ?? "";
  const line = (node: Element) =>
    (node.matches("button") ? "> " : "") +
    [...node.children]
      .map((one) => one.textContent)
      .filter(Boolean)
      .join(" ");
  if (card.matches(".cv-filematches"))
    return [
      said(".cv-filematches__summary"),
      ...[...card.querySelectorAll(".cv-filematches__path, .cv-filematches__line")].map(line),
      said(".cv-output-more"),
    ].filter(Boolean);
  // A line drawn on its own has a mark in it when it is empty (StreamingCode.tsx).
  const lines = [...card.querySelectorAll(".cv-code-plain__line")].map((one) => one.textContent.replace("\u200b", ""));
  const code = lines.length ? lines : said(".cv-filepeek__lines").split("\n");
  return [
    `${line(card.querySelector(".cv-filepeek__name")!)} ${said(".cv-filepeek__range")}`,
    ...said(".cv-filepeek__gutter")
      .split("\n")
      .map((number, at) => `${number} ${code[at]}`),
  ];
}

/** What a `found` row draws while its card is cut, in the same form. */
export function foundWords({ label, fold, md = [] }: MetalRow): string[] {
  const line = (opens: true | undefined, ...parts: (string | number | undefined)[]) =>
    (opens ? "> " : "") + parts.filter((part) => part !== undefined && part !== "").join(" ");
  const rows = md.flatMap((block) => {
    if (block.b === "peek")
      return [
        line(block.opens, block.t, block.range),
        ...block.code.split("\n").map((text, at) => `${block.from + at} ${text}`),
      ];
    if (block.b !== "hits") return [];
    return [line(block.opens, block.t, block.count), ...block.lines.map(({ n, t }) => line(block.opens, n, t))];
  });
  return [label, ...rows.slice(0, fold?.rows), fold?.more].flatMap((said) => said ?? []);
}

/** How many lines each opened run's scroll box holds, the cards of an opened edit's files, and which outputs wrap. */
export function drawnShape(rows: readonly MetalRow[]): string {
  const runs = rows.flatMap((row) => (row.k === "line" ? (row.run ?? []) : []));
  const boxes = [...new Set(runs)].map((run) => runs.filter((one) => one === run).length);
  const files = rows
    .filter((row) => row.k === "diff" && !row.joins)
    .map((row) => [row.inset && "inset", row.label, row.none, row.wrap && "wraps"].filter(Boolean).join(" "));
  const wraps = rows.flatMap((row) => (row.k === "line" && row.wrap !== undefined ? [row.wrap] : []));
  return `boxes ${boxes.join()}; files ${files.join()}; outputs wrap ${wraps.join()}`;
}

/** A list as one line a row: what the app draws, words only. */
export const drawnWords = (rows: readonly MetalRow[]): string[] =>
  rows
    .filter((row) => row.k !== "end")
    .map((row) => {
      const clock = row.clock && `${row.clock.before}…${row.clock.after}`;
      const under = row.k === "line" && row.text ? `\n${row.text}` : "";
      const text = under ? undefined : row.text;
      const words = [row.date, row.label ?? clock, row.word, ...(row.counts ?? []), text].filter(Boolean).join(" ");
      // A prompt's, its note's and a quiet footer's show under the pointer.
      const rests = row.k !== "prompt" && row.k !== "note" && !row.quiet;
      const buttons = rests ? row.buttons?.map((button) => button.label).join(", ") : undefined;
      const shell =
        row.cmd !== undefined && `\n${[row.folder, row.took, `$ ${row.cmd}`, row.exit].filter(Boolean).join(" | ")}`;
      const said = [words, buttons && `[${buttons}]`].filter(Boolean).join(" ") + under + (shell || "");
      return `${row.k}${row.open ? " open" : ""}: ${said}`;
    });
