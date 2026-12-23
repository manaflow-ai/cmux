// l10n-allow-file: test fixtures.
// The cards the page draws itself over the app's transcript (cards.ts, AppCards.tsx): which blocks and rows have one, how long each
// stays the same card, and that it is the transcript's own component. How they look, and a wheel over them:
// test/metal-cards.browser.test.ts.
import type { ReactNode } from "react";
import { afterEach, expect, test } from "bun:test";
import { appAlone, boxed } from "../../../../test/support/metalAlone";
import { call, says } from "../../../../test/support/metalCalls";
import {
  metalRowsHarness,
  type HarnessOptions,
  type MetalRowsHarness,
} from "../../../../test/support/metalRowsHarness";
import { RenderPages, renderPages } from "../conversation/renderCall";
import { installMessageMenuReporter, setMessageMenuSource } from "../conversation/messageMenu";
import { RENDER } from "../conversation/turns";
import { SimBuilder, type SimScenario } from "../sim/script";
import type { MetalBlock } from "./md/schema";

let open: MetalRowsHarness | undefined;
const undo: (() => void)[] = [];
afterEach(async () => {
  await open?.close();
  open = undefined;
  for (const back of undo.splice(0)) back();
});

type Card = Extract<MetalBlock, { b: "c" }>;
/** Every card of the app's rows, those in a quote or a list too. */
const cards = (): Card[] => {
  const found: Card[] = [];
  const read = (value: unknown): void => {
    if (!value || typeof value !== "object") return;
    if ("live" in value) found.push(value as Card);
    for (const under of Object.values(value)) read(under);
  };
  for (const { md } of open!.app.rows) read(md);
  return found;
};
const ids = () => cards().map(({ live }) => live!.id);

async function chat(scenario: SimScenario, options: HarnessOptions = {}): Promise<void> {
  open = await metalRowsHarness(scenario, { markdown: true, ...options });
}
const fence = (lang: string, code: string) => ["```" + lang, code, "```"].join("\n");
const TOUR = JSON.stringify({
  summary: "A small garden.",
  modules: [{ path: "beds/", about: "What grows" }],
  tasks: [{ title: "Rake", prompt: "Rake the paths." }],
});
const PAGE = "<!doctype html><title>Garden</title><h1>Garden</h1>";
const LEAF = '<svg xmlns="http://www.w3.org/2000/svg" width="200" height="120"><circle cx="60" cy="60" r="40"/></svg>';

/** The page is the app's own, which serves the frame of a document. */
function framed(): void {
  const had = Object.getOwnPropertyDescriptor(globalThis, "location");
  Object.defineProperty(globalThis, "location", { configurable: true, value: new URL("cmux-agent://pane/") });
  undo.push(() =>
    had ? Object.defineProperty(globalThis, "location", had) : Reflect.deleteProperty(globalThis, "location"),
  );
}

test("a tour is a card from its pending line on, one more when its fence closes, and stays that as the reply goes on", async () => {
  const reply = `Here is the garden.\n\n${fence("cmux-tour", TOUR)}\n\nStart with the beds, and rake the paths before noon.`;
  const scenario = new SimBuilder("tour", "a tour that streams")
    .prompt("Show me.")
    .say(reply, { chunks: 14 })
    .turnEnd()
    .build();
  await chat(scenario);
  const seen: string[][] = [];
  for (let step = 0; step < scenario.steps.length; step += 1) {
    await open!.at(step);
    const now = ids();
    if (now.length && now.join() !== seen.at(-1)?.join()) seen.push(now);
  }
  expect(seen).toHaveLength(2);
  const [[pending], [closed]] = seen as [[string], [string]];
  expect(pending).toEndWith("|open");
  expect(closed).not.toBe(pending);
  expect(closed.split("|").slice(0, 2)).toEqual(pending.split("|").slice(0, 2));
  expect(cards()).toMatchObject([{ b: "c", as: "tour", code: TOUR, live: { id: closed, h: expect.any(Number) } }]);
});

test("a document is a card only where the page can frame it, and one with a script stays source", async () => {
  const reply = [
    fence("html", PAGE),
    `> ${fence("svg", LEAF).replaceAll("\n", "\n> ")}`,
    fence("html", "<h1>Garden</h1><script>rake()</script>"),
    fence("cmux-render", PAGE),
    "https://example.com/shed.mp4",
  ].join("\n\n");
  const scenario = new SimBuilder("pages", "documents").prompt("Draw them.").say(reply).turnEnd().build();
  await chat(scenario);
  await open!.at(scenario.steps.length - 1);
  // A page of the dev server frames none.
  expect(cards().map(({ as, label }) => [as, label])).toEqual([
    ["render", "Garden"],
    ["video", undefined],
  ]);
  await open!.close();

  framed();
  await chat(scenario);
  await open!.at(scenario.steps.length - 1);
  const all = cards();
  expect(all.map(({ as, code, live }) => [as, code, live!.h])).toEqual([
    ["preview", PAGE, 88],
    // As tall as the image is, in its frame's insets.
    ["preview", LEAF, expect.any(Number)],
    ["render", PAGE, 38],
    ["video", "https://example.com/shed.mp4", expect.any(Number)],
  ]);
  expect(all[1]!.live!.h).toBeGreaterThan(38 + 120);
  expect(new Set(ids()).size).toBe(4);
});

test("a render call's row is its card, with the latest page of it, and a call that changed that page has none", async () => {
  const around = (transcript: ReactNode) => {
    const calls = (open?.rows() ?? []).filter(({ kind }) => kind === RENDER);
    const pages = renderPages(calls.map((row) => ({ ...row, kind: "activity" })));
    return <RenderPages.Provider value={pages}>{transcript}</RenderPages.Provider>;
  };
  const b = new SimBuilder("renders", "pages drawn by calls").prompt("Draw the garden.");
  const draw = (id: string, rawInput: Record<string, unknown>) =>
    call(b, id, { title: "mcp__cmux__render", kind: "other", rawInput }, says('{"rendered":true}'));
  draw("first", { html: PAGE, title: "Garden" });
  draw("other", { html: "<h1>Pond</h1>" });
  const { renderId } = await import("../conversation/renderCall");
  draw("again", { id: renderId(PAGE), html: `${PAGE}<p>Wet.</p>`, title: "Garden, wet" });
  const scenario = b.say("Three pages.").turnEnd().build();
  await chat(scenario, { around });
  await open!.at(scenario.steps.length - 1);
  // The pages are the pane's, which has them once it drew the rows.
  await open!.at(scenario.steps.length - 1);
  const rows = open!.app.rows.filter(({ md }) => md?.some((block) => block.b === "c" && block.live));
  expect(rows.map(({ k, md }) => [k, md])).toEqual([
    ["text", [expect.objectContaining({ b: "c", as: "render", code: "", label: "Garden, wet" })]],
    ["text", [expect.objectContaining({ b: "c", as: "render", code: "", label: expect.any(String) })]],
  ]);
});

test("the page lays its card over the room the app has for it, in Metal only, and takes it down when that is far away", async () => {
  const reply = `Here is the garden.\n\n${fence("cmux-tour", TOUR)}\n\n${fence("cmux-render", PAGE)}`;
  const scenario = new SimBuilder("laid", "a tour").prompt("Show me.").say(reply).turnEnd().build();
  await chat(scenario);
  const shown = () => [...document.querySelectorAll<HTMLElement>(".metal-card")];
  await open!.at(scenario.steps.length - 1);
  const [tour, page] = ids() as [string, string];
  const say = (n: number, at: { id: string; x: number; y: number; w: number }[]) =>
    open!.say({ live: { n, rests: true, at } });
  await say(1, [{ id: tour, x: 60, y: 200, w: 600 }]);
  expect(shown()).toHaveLength(0);

  await appAlone(open!, scenario);
  boxed(document.querySelector<HTMLElement>(".metal-cards")!, () => ({ left: 20, top: 10, width: 800, height: 700 }));
  await say(2, [
    { id: tour, x: 60, y: 200, w: 600 },
    { id: page, x: 60, y: 900, w: 600 },
  ]);
  const [first, second] = shown() as [HTMLElement, HTMLElement];
  // The room is a pixel larger on each side, with the chat's ground in it.
  expect([first.style.left, first.style.top, first.style.width]).toEqual(["39px", "99px", "600px"]);
  expect(first.querySelector(".acpmux-tour-summary")?.textContent).toBe("A small garden.");
  expect(second.querySelector(".acpmux-render-card-title")?.textContent).toBe("Garden");
  // Only what shows of the transcript takes the keyboard.
  expect([first, second].map((card) => card.hasAttribute("inert"))).toEqual([false, true]);

  // A right-click on it is one on its message.
  const reports: unknown[] = [];
  const handler = { postMessage: (body: unknown) => void reports.push(body) };
  undo.push(installMessageMenuReporter(document, () => handler));
  setMessageMenuSource((rowId) => {
    const row = open!.rows().find(({ id, kind }) => id === rowId && kind === "assistant");
    return row && { rowId, text: row.text ?? "" };
  });
  undo.push(() => setMessageMenuSource(undefined));
  first.querySelector(".acpmux-tour-summary")!.dispatchEvent(new window.MouseEvent("contextmenu", { bubbles: true }));
  expect(reports).toMatchObject([{ text: reply }]);

  await open!.say({ live: { n: 3, rests: false, at: [] } });
  expect(shown()).toEqual([first, second]);
  await say(3, [{ id: page, x: 60, y: 300, w: 600 }]);
  expect(shown()).toEqual([second]);
  expect(second.hasAttribute("inert")).toBe(false);
});
