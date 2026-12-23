// The page's half of the Metal transcript's differential check on its own rows (src/agent-session/acpmux/sim/metal/README.md):
// a chat's records through the page's real row source (metalRows, as metalRowsHarness.tsx mounts it, Markdown asked as the
// app asks it), one record a step. Each step keeps what the page posted, which the Swift side replays into the app, and the
// list the app keeps from it. The page's own contract is checked here: the list it posted says what its row components draw
// (`drawnWords` against `drawn()`, in metalRows.test.tsx's `spoken` form). Between records the chat's page actions run: the
// host's display changes, or the app asks for code colours and pictures and then loses the list (equations are asked of a
// browser's page only: see `asks`).
import { act } from "react";
import { drawnWords, metalRowsHarness } from "./metalRowsHarness";
import type { EventRecord } from "../../src/agent-session/acpmux/eventRecord";
import type { InkAsk } from "../../src/agent-session/acpmux/metalRows/asked";
import type { MetalBlock } from "../../src/agent-session/acpmux/metalRows/md/schema";
import type { MetalBatch, MetalRow } from "../../src/agent-session/acpmux/metalRows/schema";
import type { SimScenario } from "../../src/agent-session/acpmux/sim/script";
import { blockWords } from "../../src/agent-session/acpmux/sim/metal/pageCompare";
import type { PageAction } from "../../src/agent-session/acpmux/sim/metal/streams";

/** One record's step: the posts it made (JSON, as the app is sent them) and the app's list after them. */
export type PageStep = { posts: string[]; rows: MetalRow[] };
/** A difference of the page's own: `cls` names it, `detail` shows it. */
export type PageFault = { step: number; cls: string; detail: string };
export type PageRun = { steps: PageStep[]; faults: PageFault[] };

/** Where a list's words stop being checked: at its first equation, which the page typesets (KaTeX's words, then its source)
 *  and the list keeps as its source. */
const CUT = "\uE000";

/** metalRows.test.tsx `spoken`: a live line by its kind alone (its clock ticks), a reply's or bubble's words by their first
 *  letters and digits (the page's paragraphs touch in its text, the list's are a block each), up to an equation. */
const spoken = (line: string) => {
  if (line.startsWith("live")) return "live";
  if (!/^(text|prompt|body)/.test(line)) return line;
  const at = line.indexOf(":");
  const cut = line.indexOf(CUT);
  const words = line.slice(at + 1, cut < 0 ? undefined : cut).replace(/[^\p{L}\p{N}]+/gu, "");
  return `${line.slice(0, at)}:${words.slice(0, 160)}${cut < 0 ? "" : CUT}`;
};

/** Two spoken lines say the same: alike, or the list's, cut at an equation, begins what is drawn. */
const same = (said: string | undefined, drawn: string | undefined) =>
  said === drawn ||
  (said !== undefined && drawn !== undefined && said.endsWith(CUT) && drawn.startsWith(said.slice(0, -CUT.length)));

/** `md` in the words its components draw: every equation, inline or a block of its own, as the cut, and a code card's
 *  language over its lines. */
const marked = (node: unknown): unknown => {
  if (Array.isArray(node)) return node.map(marked);
  if (typeof node !== "object" || node === null) return node;
  const object = node as Record<string, unknown>;
  if (typeof object.tex === "string") return object.b === "m" ? { b: "p", i: CUT } : { ...object, t: CUT };
  if (object.b === "c" && typeof object.label === "string" && typeof object.code === "string")
    return { ...object, code: `${object.label} ${object.code}` };
  return Object.fromEntries(Object.entries(object).map(([key, value]) => [key, marked(value)]));
};

/** The list with a reply's, bubble's or message's Markdown as its words: an app that asks for it is sent no `text`. */
const worded = (rows: readonly MetalRow[]) =>
  rows.map((row) =>
    row.md && (row.k === "text" || row.k === "prompt" || row.k === "body")
      ? { ...row, text: blockWords(marked(row.md) as MetalBlock[]).join(" ") }
      : row,
  );

const kindOf = (line: string | undefined) => (line ?? "").split(/[: ]/)[0] ?? "";
const short = (line: string | undefined) => {
  if (line === undefined) return "(nothing)";
  const points = Array.from(line.replaceAll(CUT, "[equation]"));
  return JSON.stringify(points.length > 120 ? `${points.slice(0, 120).join("")}…` : line);
};

/** The first place two lists of lines part, as a class and a line to show. */
function parted(listed: readonly MetalRow[], drawn: readonly string[]): { cls: string; detail: string } | undefined {
  const said = drawnWords(listed);
  const a = said.map(spoken);
  const b = drawn.map(spoken);
  let at = 0;
  while (at < a.length && at < b.length && same(a[at], b[at])) at += 1;
  if (at === a.length && at === b.length) return undefined;
  const mine = a[at];
  const theirs = b[at];
  const cls =
    mine === undefined
      ? `missing ${kindOf(theirs)}`
      : theirs === undefined
        ? `extra ${kindOf(mine)}`
        : b.slice(at + 1).includes(mine)
          ? `missing ${kindOf(theirs)}`
          : a.slice(at + 1).includes(theirs)
            ? `extra ${kindOf(mine)}`
            : kindOf(mine) === kindOf(theirs)
              ? `text ${kindOf(mine)}`
              : `order ${kindOf(theirs)}`;
  // A reply's or bubble's Markdown blocks too, which its words alone may not show (one that says nothing, say).
  const md = mine?.startsWith("text") || mine?.startsWith("prompt") ? listed[at]?.md : undefined;
  const blocks = md ? ` (its Markdown ${short(JSON.stringify(md))})` : "";
  return {
    cls,
    detail: `row #${at}: posted ${short(said[at])}${blocks} / its component draws ${short(drawn[at])}`,
  };
}

/** Every value under `node` that `take` picks. */
function collect<T>(node: unknown, take: (object: Record<string, unknown>) => T | undefined, out: T[] = []): T[] {
  if (Array.isArray(node)) for (const one of node) collect(one, take, out);
  else if (typeof node === "object" && node !== null) {
    const object = node as Record<string, unknown>;
    const taken = take(object);
    if (taken !== undefined) out.push(taken);
    for (const value of Object.values(object)) collect(value, take, out);
  }
  return out;
}

/** What the app would be asking for when it loses the list: every card's colours and every picture. Not its equations: the
 *  page reads their layout from KaTeX's boxes and a canvas's measures, which jsdom has neither of. */
function asks(rows: readonly MetalRow[]): { ink: InkAsk[]; pics: string[] } {
  const ink = rows.flatMap((row): InkAsk[] => {
    if (row.k === "diff") return [{ id: row.id, at: "" }];
    return (row.md ?? []).flatMap((block, at) =>
      block.b === "c" || block.b === "peek" ? [{ id: row.id, at: `${at}` }] : [],
    );
  });
  const pics = rows.flatMap((row) =>
    collect([row.md, row.over], (one) => (one.p === "pic" && typeof one.id === "string" ? one.id : undefined)),
  );
  return { ink, pics: [...new Set(pics)] };
}

/** `records` (of chat `sessionId`, harness `family`) through the page's row source, with `actions` between them. `checks`:
 *  whether to hold the page's list against its components after record `index` (it draws every row again). */
export async function pageRun(
  records: readonly EventRecord[],
  sessionId: string,
  family: string,
  actions: readonly PageAction[],
  checks: (index: number) => boolean,
): Promise<PageRun> {
  const scenario: SimScenario = {
    name: "metal-diff",
    about: "a chat of the Metal transcript's differential check",
    sessionId,
    family,
    events: [...records],
    steps: records.map((record) => ({ type: "event", seq: record.seq, at: record.at, label: record.kind })),
  };
  const pane = await metalRowsHarness(scenario, { markdown: true });
  const { resetChatDisplayForTests, setChatDisplay } = await import("../../src/agent-session/acpmux/chatDisplay");
  // What the page's own later work threw (an answer to an ask), for the step it was thrown in.
  const thrown: string[] = [];
  const heard = (reason: unknown) => void thrown.push(reason instanceof Error ? reason.message : String(reason));
  process.on("unhandledRejection", heard);
  const steps: PageStep[] = [];
  const faults: PageFault[] = [];
  let step = 0;
  // The app's answer to the next post: lost, as when it lost the list. Posts out of order are the page's to answer for.
  let lose = false;
  let generation = -1;
  let next = 0;
  pane.app.reads = (batch: MetalBatch) => {
    if (lose) {
      lose = false;
      return "lost";
    }
    if (batch.g !== generation) [generation, next] = [batch.g, 0];
    if (batch.n !== next)
      faults.push({
        step,
        cls: "post out of order",
        detail: `list ${batch.g} post ${batch.n}, the app has ${next} of it`,
      });
    next = batch.n + 1;
    return undefined;
  };
  const ask = (detail: Record<string, unknown>) =>
    act(async () => {
      pane.dom.window.dispatchEvent(new pane.dom.window.CustomEvent("cmux-metal-rows", { detail }));
    });
  let looked = false;
  try {
    for (; step < records.length; step += 1) {
      const from = pane.app.batches.length;
      const gaveUp = pane.app.gaveUp;
      await pane.at(step);
      for (const action of actions.filter((one) => one.after === records[step]!.seq)) {
        if (action.look) {
          looked = true;
          await act(async () => setChatDisplay(action.look));
          await pane.settle();
        }
        if (action.resync) {
          const open = asks(pane.app.rows);
          if (open.ink.length) await ask({ ink: open.ink });
          if (open.pics.length) await ask({ pics: open.pics });
          lose = true;
          await pane.settle();
        }
      }
      if (pane.app.gaveUp > gaveUp) faults.push({ step, cls: "gave up", detail: "the page stopped sending its rows" });
      for (const message of thrown.splice(0)) faults.push({ step, cls: "threw", detail: message.split("\n")[0] ?? "" });
      steps.push({ posts: pane.app.batches.slice(from).map((batch) => JSON.stringify(batch)), rows: pane.app.rows });
      if (!checks(step) || lose) continue;
      // drawnWords leaves the end rows out, so a line's row is at its own index.
      const listed = worded(pane.app.rows).filter((row) => row.k !== "end");
      const differs = parted(listed, await pane.drawn());
      if (differs) faults.push({ step, ...differs });
    }
  } catch (error) {
    faults.push({ step, cls: "run error", detail: (error as Error).message.split("\n")[0] ?? "" });
  } finally {
    process.off("unhandledRejection", heard);
    if (looked) setChatDisplay({});
    resetChatDisplayForTests();
    await pane.close();
  }
  return { steps, faults };
}
