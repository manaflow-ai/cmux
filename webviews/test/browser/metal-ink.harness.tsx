// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// The page's transcript with the app's row source beside it, as App.tsx mounts them, for what the app asks of a real
// browser (metal-ink.browser.test.ts, metal-charts.browser.test.ts, metal-hover.browser.test.ts, metal-cards.browser.test.ts):
// `show` draws a chat of some edits, replies and messages of the chat `SENDER`, in a page that lists it and `CHAT`, which the open
// one started, `press` is a press in the app, `ink` asks for colours and waits for them, and `drawn` reads the colours the page's
// own cards have; `math` asks for equations, and `sheet` shows one large, the page's own or as the app draws an answer; `pictures`
// asks for charts, and `swap` puts one in the place of the page's own; `card` is the hover card that is up, at rest, and
// `hovering` what the app was told of the page's; `paints` is what the colours of the rows the page laid out are (metal-face.browser.test.ts). At metal-cards/frame.html, where a preview has a frame as in the gallery, there
// is a prompt under the transcript: `solo` leaves the transcript to the app alone, `stand` says where it left room for the page's
// cards, and `moved` is how far the page scrolled it.
import { useState, useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";
import { VirtualTranscript } from "../../src/agent-session/acpmux/App";
import { toggleTurnFold, turnViewFrom } from "../../src/agent-session/acpmux/conversation/turns";
import { AcpmuxDirectClient } from "../../src/agent-session/acpmux/direct";
import strings from "../../src/agent-session/acpmux/generated/strings.json";
import { paneLanguage, setPaneLanguage } from "../../src/agent-session/acpmux/i18n";
import {
  METAL_ROWS_EVENT,
  type EditingAt,
  type InkAsk,
  type MathAsk,
} from "../../src/agent-session/acpmux/metalRows/asked";
import { applyOps } from "../../src/agent-session/acpmux/metalRows/diffRows";
import { MetalRowSource } from "../../src/agent-session/acpmux/metalRows/MetalRowSource";
import type {
  MetalBatch,
  MetalInk,
  MetalMath,
  MetalPaints,
  MetalPic,
  MetalRow,
} from "../../src/agent-session/acpmux/metalRows/schema";
import type { AcpmuxSnapshot } from "../../src/agent-session/acpmux/model";
import { setNativeHost } from "../../src/agent-session/acpmux/native";
import { TourStartContext } from "../../src/agent-session/acpmux/repoTour/tourBlockModel";
import { defaultRegistry } from "../../src/agent-session/acpmux/rows/registry";
import { sessionEntry } from "../../src/agent-session/acpmux/sessionList";
import { SimBuilder } from "../../src/agent-session/acpmux/sim/script";
import { SessionHoverStore } from "../../src/agent-session/acpmux/started/sessionHover";
import { SessionHoverContext } from "../../src/agent-session/acpmux/started/sessionHoverCardModel";
import { StartedMentionsContext } from "../../src/agent-session/acpmux/started/startedSessionCardModel";
import { SubsessionContext, SubsessionStore } from "../../src/agent-session/acpmux/subagents/subsessions";
import { call, diff, says } from "../support/metalCalls";
import { appFont, drawMath } from "../support/drawMath";
import "../../src/pages/shared/desktop.css";
import "../../src/agent-session/shared/styles.css";
import "../../src/agent-session/acpmux/styles.css";
import "../../src/agent-session/acpmux/conversation/conversation.css";

export type InkEdit = { path: string; from: string | null; to: string };
/// A reply, a message of the chat `SENDER`, a file that a call reads, or a call: what it is, then how it ended.
export type InkSaid =
  | string
  | { message: string }
  | { read: string }
  | { call: [Record<string, unknown>, Record<string, unknown>] };

const CHAT = { sessionId: "chat-north-bed", title: "Water the north bed", cwd: "/garden", branch: "north" };
const SENDER = {
  sessionId: "sim-0000-0000-0000-0000000000aa",
  name: "shed-lane",
  title: "Tidy the shed",
  cwd: "/shed",
};
const listed = [CHAT, SENDER].map((one) => sessionEntry(one));
const hover = { store: new SessionHoverStore(), open: () => undefined };
hover.store.set(listed);
const subsessions = { store: new SubsessionStore(), open: () => undefined };
subsessions.store.set(listed);
const started = {
  mentions: [{ text: CHAT.title, sessionId: CHAT.sessionId, title: CHAT.title, state: "idle" as const }],
  open: () => undefined,
};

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

const app = {
  rows: [] as MetalRow[],
  paints: [] as MetalPaints["list"][number][],
  held: [] as MetalBatch["ops"],
  list: -1,
  open: true,
  bytes: 0,
  /// How many posts had rows, and how many had colours of the rows the page laid out.
  posts: { rows: 0, paints: 0 },
};
const answers = new Map<string, MetalInk>();
const placeOf = ({ id, at }: InkAsk) => `${at} ${id}`;
const equations = new Map<string, MetalMath>();
const equationOf = ({ tex, block }: MathAsk) => `${block ? "block " : ""}${tex}`;
const pictures = new Map<string, MetalPic>();
/// The files the page had the host save.
const files: Record<string, unknown>[] = [];
/// The card the page says is up, each time it says so: its link's key, or that none is.
const hovering: unknown[] = [];
/// What the page said of its own cards, by the word of the app it was of, and how far it scrolled the app's transcript.
const painted = new Map<number, Map<string, number>>();
let moved = 0;
let word = 0;
/// The fonts the app was sent, once each can draw.
const fonts = new Map<string, Promise<FontFace>>();
setNativeHost((method, params) => {
  if (method === "pane.saveFile") return Promise.resolve(files.push(params) > 0);
  if (method === "pane.metalRows" && "hovering" in params) {
    hovering.push(params.hovering);
    say();
  }
  if (method === "pane.metalRows" && params.live) {
    const { n, drawn } = params.live as { n: number; drawn: { id: string; h: number }[] };
    const heights = painted.get(n) ?? new Map<string, number>();
    for (const { id, h } of drawn) heights.set(id, h);
    painted.set(n, heights);
    say();
  }
  if (method !== "pane.metalRows" || typeof params.batch !== "string") return Promise.resolve(undefined);
  const batch = JSON.parse(params.batch) as MetalBatch;
  if (batch.g !== app.list) Object.assign(app, { rows: [], held: [], paints: [], list: batch.g });
  if (batch.paints) app.paints = [...app.paints.slice(0, batch.paints.from), ...batch.paints.list];
  if (batch.paints) app.posts.paints += 1;
  if (batch.ops.length) app.posts.rows += 1;
  app.held.push(...batch.ops);
  if (!batch.part) app.rows = applyOps(app.rows, app.held.splice(0));
  app.open = batch.part === true;
  if (batch.ink) app.bytes += JSON.stringify(batch.ink).length;
  for (const ink of batch.ink ?? []) answers.set(placeOf(ink), ink);
  for (const math of batch.math ?? []) equations.set(equationOf(math), math);
  for (const pic of batch.pics ?? []) pictures.set(pic.id, pic);
  if (batch.go && "by" in batch.go) moved += batch.go.by;
  for (const { name, data } of batch.fonts ?? []) {
    const font = new FontFace(appFont(name), `url(data:font/woff2;base64,${data})`);
    document.fonts.add(font);
    fonts.set(name, font.load());
  }
  say();
  return Promise.resolve({});
});

let snapshot: AcpmuxSnapshot | undefined;
let now = 0;
const prompts = location.pathname.endsWith("/frame.html");
const startTour = () => Promise.resolve();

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
          <TourStartContext.Provider value={startTour}>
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
          </TourStartContext.Provider>
        </div>
        {prompts && (
          <div className="acpmux-dock">
            <textarea id="prompt" style={{ height: 60, margin: 0 }} />
          </div>
        )}
      </div>
    </div>
  );
}

const tell = (detail?: Record<string, unknown>) =>
  window.dispatchEvent(new CustomEvent(METAL_ROWS_EVENT, detail && { detail }));

/// Draws a chat of a turn for each reply, the edits in the first, and has the app ask for its rows. Shown again, it has
/// the replies it had and more: a row that is new to the page is what draws.
const show = (edits: InkEdit[], ...replies: InkSaid[]) => turns(edits, undefined, replies);
/// The same of a chat that another agent began with `message`.
const answer = (message: string, ...replies: InkSaid[]) => turns([], message, replies);

async function turns(edits: InkEdit[], message: string | undefined, replies: InkSaid[]): Promise<void> {
  const b = new SimBuilder("ink", "edits and a reply with code");
  if (message === undefined) b.prompt("Plan the beds.");
  else b.incoming(message, { kind: "agent_message", fromName: "shed" });
  edits.forEach(({ path, from, to }, at) =>
    call(b, `edit-${at}`, { title: `Edit ${path}`, kind: "edit" }, { content: [diff(path, from, to)] }),
  );
  replies.forEach((reply, at) => {
    if (typeof reply !== "string" && "message" in reply)
      b.incoming(reply.message, { kind: "agent_message", fromName: SENDER.name });
    else if (at > 0) b.prompt("And then?");
    if (typeof reply !== "string" && "read" in reply)
      call(b, `read-${at}`, { title: "Read", kind: "read", rawInput: { file_path: reply.read } }, says("Oaks."));
    if (typeof reply !== "string" && "call" in reply) call(b, `call-${at}`, ...reply.call);
    b.say(typeof reply === "string" ? reply : "Heard.", { chunks: 1 }).turnEnd();
  });
  const { sessionId, events } = b.build();
  const client = AcpmuxDirectClient.replay(sessionId, events, (next) => (snapshot = next));
  client.seekReplay(events.at(-1)!.seq);
  now = events.at(-1)!.at;
  say();
  document.documentElement.dataset.metalRows = "page md";
  tell();
  const begun = () => app.rows.filter((row) => row.k === "prompt" || row.k === "received").length;
  await until(() => begun() === Math.max(1, replies.length) && app.rows.at(-1)!.k === "end" && !app.open);
}

/// Whether the app alone draws the transcript.
function solo(on: boolean): void {
  if (on) document.documentElement.dataset.metalTranscript = "solo";
  else delete document.documentElement.dataset.metalTranscript;
}

/// The app's transcript came to rest with room for the page's cards `at`; how tall each is, once each is painted there.
async function stand(at: EditingAt[]): Promise<{ id: string; h: number }[]> {
  word += 1;
  const n = word;
  tell({ live: { n, rests: false, at: [] } });
  tell({ live: { n, rests: true, at } });
  await until(() => at.every(({ id }) => painted.get(n)?.has(id)));
  return at.map(({ id }) => ({ id, h: painted.get(n)!.get(id)! }));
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

/// The app's asks for equations, and the answers once each has come.
async function math(asks: MathAsk[]): Promise<MetalMath[]> {
  for (const ask of asks) equations.delete(equationOf(ask));
  tell({ math: asks });
  await until(() => asks.every((ask) => equations.has(equationOf(ask))));
  return asks.map((ask) => equations.get(equationOf(ask))!);
}

/// The app's asks for charts, and the answers once each has come.
async function chartsOf(pics: string[]): Promise<MetalPic[]> {
  for (const pic of pics) pictures.delete(pic);
  tell({ pics });
  await until(() => pics.every((pic) => pictures.has(pic)));
  return pics.map((pic) => pictures.get(pic)!);
}

/// Puts the app's picture of a chart where the page's own card `at` has its drawing, as large; again, puts that back.
async function swap(at: number, pic?: MetalPic): Promise<void> {
  const chart = document.querySelectorAll<HTMLElement>(".cv-diagram__chart[data-zoomable]")[at]!;
  chart.querySelector("img")?.remove();
  const own = chart.querySelector("svg")!;
  own.style.display = "";
  // A picture is drawn from a whole pixel on, and the page's own drawing from wherever it stands.
  chart.style.translate = "";
  const { x, y } = own.getBoundingClientRect();
  chart.style.translate = `${Math.round(x) - x}px ${Math.round(y) - y}px`;
  if (!pic) return;
  own.style.display = "none";
  const image = new Image();
  image.src = pic.data!;
  image.style.cssText = `width:${pic.w}px;height:${pic.h}px`;
  chart.append(image);
  await image.decode();
}

/// Shows one equation alone, in text of `size` px in a column of `width`: the page's own, or `answer` as the app draws it.
async function sheet(ask: MathAsk, size: number, width: number, answer?: MetalMath): Promise<void> {
  document.getElementById("sheet")?.remove();
  const sheet = document.createElement("div");
  sheet.id = "sheet";
  sheet.style.cssText = `position:fixed;inset:0;z-index:2147483647;background:white;color:black;font:${size}px/0 serif`;
  const own = [...document.querySelectorAll<HTMLElement>("[data-tex]")].find(
    (one) => one.dataset.tex === ask.tex && !one.querySelector(".katex-display") === !ask.block,
  )!;
  const column = document.createElement("div");
  column.style.cssText = `position:absolute;left:40px;top:40px;width:${width}px;white-space:nowrap`;
  if (answer) {
    await Promise.all(answer.fonts!.map((name) => fonts.get(name)));
    column.append(drawMath(answer, size, width));
  } else column.append(own.querySelector(".katex-display, .katex")!.cloneNode(true));
  column.querySelector<HTMLElement>(".katex-display")?.style.setProperty("margin", "0");
  sheet.append(column);
  document.body.append(sheet);
  await document.fonts.ready;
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

/// The hover card that is up, once it stands still: its box and its words.
async function card(): Promise<{ box: number[]; words: string }> {
  await until(() => hoverCard() !== null);
  const up = hoverCard()!;
  // A wait that never ends (a card that is still loading) is no part of how it comes in.
  const coming = up
    .getAnimations({ subtree: true })
    .filter((one) => one.effect?.getComputedTiming().endTime !== Infinity);
  await Promise.all(coming.map((one) => one.finished.catch(() => undefined)));
  await new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn)));
  const { x, y, width, height } = up.getBoundingClientRect();
  return { box: [x, y, width, height], words: up.innerText };
}

/// Resolves once no hover card is up.
const noCard = () => until(() => hoverCard() === null);
const hoverCard = () => document.querySelector<HTMLElement>(".ui-tooltip");
new MutationObserver(say).observe(document.body, { childList: true, subtree: true });

// The words of the pane, as its page has them before it draws: a line is found by what it says.
globalThis.__cmuxPaneStrings = strings as never;
setPaneLanguage(paneLanguage());
const root = document.getElementById("root")!;
document.documentElement.style.height = document.body.style.height = "100%";
document.body.style.margin = "0";
Object.assign(root.style, { height: "100%", display: "flex", flexDirection: "column" });
createRoot(root).render(
  <SubsessionContext.Provider value={subsessions}>
    <SessionHoverContext.Provider value={hover}>
      <StartedMentionsContext.Provider value={started}>
        <Pane />
      </StartedMentionsContext.Provider>
    </SessionHoverContext.Provider>
  </SubsessionContext.Provider>,
);

const page = {
  show,
  answer,
  solo,
  stand,
  /// How tall the page said its cards are where they stand now.
  painted: () => [...(painted.get(word) ?? [])],
  moved: () => moved,
  press,
  ink,
  drawn,
  math,
  sheet,
  tell,
  pictures: chartsOf,
  swap,
  files: () => files,
  card,
  noCard,
  hovering: () => hovering,
  /// The equations the app was sent, asked for or not.
  equations: () => [...equations.values()],
  rows: () => app.rows,
  paints: () => app.paints,
  posts: () => ({ ...app.posts }),
  bytes: () => app.bytes,
};
export type MetalInkPage = typeof page;
(window as unknown as { __metalInk: MetalInkPage }).__metalInk = page;
