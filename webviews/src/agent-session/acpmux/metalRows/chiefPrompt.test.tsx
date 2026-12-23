// l10n-allow-file: test fixtures.
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, expect, test } from "bun:test";
import {
  metalRowsHarness,
  type HarnessOptions,
  type MetalRowsHarness,
} from "../../../../test/support/metalRowsHarness";
import { TranscriptReadOnly } from "../conversation/readOnly";
import { SimBuilder } from "../sim/script";
import { setBookmarkTransport } from "../threadMinimap/bookmarks";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { rowKind } from "../virtualTranscriptModel";
import type { MetalRow } from "./schema";

let open: MetalRowsHarness | undefined;
let page: Root | undefined;
afterEach(async () => {
  await act(async () => page?.unmount());
  page = undefined;
  await open?.close();
  open = undefined;
  setBookmarkTransport(undefined);
});

const FACE = { name: "Scout", src: "data:image/png;base64,iVBORw0KGgo=" };
const VIEW = "<chat>\nfern: the shed is dry\nmoss: the pond is low\n</chat>";
const LONG = Array.from({ length: 9 }, (_, at) => `${at + 1}. Turn bed ${at + 1}.`).join("\n");
const byChief = { promptId: "optchat-task:1" };
const DAY = 24 * 60 * 60_000;

/** The person asks, then the Chief: with what it saw, the next day, at length, and in a word. */
function chiefs() {
  const b = new SimBuilder("chiefs", "prompts the Chief sent").prompt("Water the ferns.").say("Done.").turnEnd();
  b.prompt(`${VIEW}\n\nYour task:\n\nFill the pond.\n`, DAY, byChief).say("Full.").turnEnd();
  b.prompt(LONG, 1_000, { promptId: "optchat-task:2" }).say("All turned.").turnEnd();
  b.prompt("Now rest.", 1_000, { promptId: "optchat-tell:3" }).say("Resting.").turnEnd();
  return b.build();
}

async function chat(options: HarnessOptions) {
  setBookmarkTransport({ get: async () => ({ bookmarks: [] }), set: async () => ({ bookmarks: [] }) });
  const scenario = chiefs();
  open = await metalRowsHarness(scenario, { markdown: true, ...options });
  await open.at(scenario.steps.length - 1);
  return open;
}

const prompts = () => open!.app.rows.filter(({ k }) => k === "prompt");
const contextOf = ({ id }: MetalRow) => open!.app.rows.find((row) => row.id === `${id}:context`);
const pictures = new Map<string, string | undefined>();
/** What the app has over, in and under each prompt's bubble. */
const inApp = () =>
  prompts().map((row) => {
    const { from, text, fold, open: opened, buttons, at } = row;
    const context = contextOf(row);
    return {
      from: from && [from.pic ? pictures.get(from.pic) : from.text, from.label],
      context: context && [context.label, context.text, context.buttons![0]!.label],
      text,
      fold: fold && (opened ? fold.less : fold.more),
      buttons: buttons!.map(({ label }) => label),
      at,
    };
  });

/** The page's own rows, drawn as the transcript draws them, and what they say of the same. */
async function onPage() {
  const { defaultRegistry } = await import("../rows/registry");
  const host = document.createElement("section");
  page = createRoot(host);
  const rows = open!.rows().filter(({ kind }) => kind === "user");
  await act(async () =>
    page!.render(
      <PromptMarksSession.Provider value="chiefs">
        {rows.map((row) => {
          const Row = defaultRegistry[rowKind(row)]!;
          return (
            <article key={row.id}>
              <Row row={row} sessionId="chiefs" expanded={false} onToggleActivity={() => {}} />
            </article>
          );
        })}
      </PromptMarksSession.Provider>,
    ),
  );
  await open!.settle();
  const said = (node: ParentNode, selector: string) => node.querySelector(selector)?.textContent ?? undefined;
  const names = (node: Element | null) =>
    [...(node?.querySelectorAll("button") ?? [])].map((button) => button.getAttribute("aria-label")!);
  const read = () =>
    [...host.children].map((node, at) => {
      const from = node.querySelector(".cv-user__from");
      const face = from?.querySelector(".cv-user__from-avatar");
      const context = node.querySelector(".cv-user__context");
      const shown = context?.querySelector("details")!.open ? said(context, "pre") : undefined;
      const bubble = node.querySelector(".cv-user__bubble")!;
      const own = [...bubble.childNodes].filter((child) => child.nodeType === 3).map((child) => child.textContent);
      return {
        from: from && [face?.getAttribute("src") ?? face?.textContent, said(from, ".cv-user__from-label")],
        context: context && [said(context, ".cv-user__context-label"), shown, names(context)[0]],
        text: said(bubble, ".cv-user__clamp, .cv-user__text") ?? own.join(""),
        fold: said(bubble, ".cv-user__more"),
        buttons: names(node.querySelector(".cv-message-footer-row")),
        at: node.querySelector("time") ? rows[at]!.at : undefined,
      };
    });
  const click = async (at: number, selector: string) => {
    await act(async () => host.children[at]!.querySelector<HTMLElement>(selector)!.click());
    await open!.settle();
  };
  return { read, click };
}
/** `undefined` and `null` say the same: it is not there. */
const plain = (value: unknown) => JSON.parse(JSON.stringify(value, (_, one: unknown) => one ?? undefined)) as unknown;

test("a prompt the Chief sent has over, in and under its bubble in the app what React draws there", async () => {
  let answer = (_: unknown) => {};
  const asked: unknown[] = [];
  await chat({
    host: (method, params) => {
      if (method !== "chief.face") return undefined;
      asked.push(params);
      return new Promise((done) => (answer = done));
    },
  });
  expect(prompts().map(({ from }) => from)).toEqual([
    undefined,
    { label: "Sent from Chief" },
    { label: "Sent from Chief" },
    { label: "Sent from Chief" },
  ]);
  expect(asked).toHaveLength(1);

  // Its face comes later: those rows alone are sent again.
  const [person] = prompts();
  await act(async () => answer(FACE));
  await open!.settle();
  expect(prompts()[0]).toBe(person!);
  const [id] = new Set(prompts().flatMap(({ from }) => from?.pic ?? []));
  for (const { pic } of await open!.pictures([id!])) pictures.set(pic.id, pic.data);
  const react = await onPage();
  expect(plain(inApp())).toEqual(plain(react.read()));
  expect(inApp()[1]).toMatchObject({
    from: [FACE.src, "Sent from Scout"],
    context: ["Context from the Chief (2 lines)", undefined, "Copy"],
    text: "Fill the pond.",
    buttons: ["Copy", "Bookmark this turn"],
  });
  expect(prompts()[2]!.fold).toEqual({ more: "Show more", less: "Show less", head: true, rows: 6 });

  // What opens in one opens in the other.
  const [, saw, long] = prompts();
  await open!.press(contextOf(saw!)!.id);
  await open!.press(long!.id);
  expect(inApp()[1]!.context![1]).toBe(VIEW);
  expect(inApp()[2]!.fold).toBe("Show less");
  expect(plain(inApp())).toEqual(plain(react.read()));
  await react.click(1, "summary");
  await react.click(2, ".cv-user__more");
  expect(inApp()[1]!.context![1]).toBeUndefined();
  expect(inApp()[2]!.fold).toBe("Show more");
  expect(plain(inApp())).toEqual(plain(react.read()));
});

test("the Copy over the Chief's prompt takes what its agent saw, the one under it the prompt's words", async () => {
  await chat({});
  const took: string[] = [];
  const clipboard = { writeText: async (text: string) => void took.push(text) };
  Object.defineProperty(open!.dom.window.navigator, "clipboard", { value: clipboard });
  const own = prompts()[1]!;
  const ids = [contextOf(own)!.id, own.id];
  for (const id of ids) await open!.press(id, "copy");
  expect(took).toEqual([VIEW, "Fill the pond."]);
  expect(open!.app.copied.map(({ id }) => id)).toEqual(ids);
});

test("a message the Chief sends into a turn waits as the person's does, and still says who sent it", async () => {
  const b = new SimBuilder("chiefs", "a message of the Chief's that waits").prompt("Name the trees.");
  b.say("The oak.", { chunks: 1 }).steer("And the pond's.", { readMs: false, extra: { promptId: "optchat-tell:4" } });
  const scenario = b.build();
  open = await metalRowsHarness(scenario, { markdown: true });
  const rows = await open.at(scenario.steps.length - 1);
  const waits = prompts().at(-1)!;
  expect(waits).toMatchObject({ from: { label: "Sent from Chief" }, text: "And the pond's." });
  expect(waits).not.toHaveProperty("at");
  expect(waits.buttons!.map(({ label }) => label)).toEqual(["Copy"]);
  expect(rows[rows.indexOf(waits) + 1]).toMatchObject({ k: "note", label: "Send now", look: "send" });
});

test("what the Chief's agent was shown stands over the prompt as one message with it", async () => {
  await chat({});
  const { rows } = open!.app;
  const [first, own] = prompts();
  const at = rows.indexOf(own!);
  const over = rows[at - 1]!;
  // The date is over all of it, and the room under the message before.
  expect(first).not.toHaveProperty("above");
  expect(over).toMatchObject({ k: "note", look: "context", row: own!.id, date: expect.any(String) });
  expect([over.above! > 4, own!.above, own!.date]).toEqual([true, 4, undefined]);
  expect(prompts()[2]).toMatchObject({ above: expect.any(Number) });
  // A link to it goes to all of it, whose top is that line's.
  const went = await open!.reveal(own!.id);
  expect(went.at(-1)!.go).toEqual({ row: own!.id });
});

test("letters stand in for the Chief's picture, and a guest's transcript asks for neither", async () => {
  const asked: string[] = [];
  const host = (method: string) => {
    asked.push(method);
    return method === "chief.face" ? { name: "Scout", text: "SC" } : undefined;
  };
  await chat({ host });
  expect(prompts()[3]!.from).toEqual({ label: "Sent from Scout", text: "SC" });
  await open!.close();
  asked.length = 0;
  await chat({
    host,
    around: (transcript) => <TranscriptReadOnly.Provider value>{transcript}</TranscriptReadOnly.Provider>,
  });
  expect(prompts()[3]!.from).toEqual({ label: "Sent from Chief" });
  expect(asked).not.toContain("chief.face");
});
