// l10n-allow-file: test fixtures.
import { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, expect, test } from "bun:test";
import {
  allNear,
  blockWords,
  BLOCKS,
  markdownPane,
  MESSAGE,
  NESTED,
  PROMPT,
  REPOSITORY,
  repliesChat,
  SPANS,
  STREAMED,
  streamedChat,
  type MarkdownPane,
  DOT,
} from "../../../../../test/support/metalMarkdown";
import { newReferenceScopeCache, referenceScopes, setReferenceChat } from "../../conversation/bareReferences";
import { SimBuilder, type SimScenario } from "../../sim/script";
import { keepReferences } from "../../transcript/drawnReferences";
import type { MetalOp, MetalRow } from "../schema";
import type { MetalBlock, MetalSpan } from "./schema";
import { unread } from "./spans";

let open: MarkdownPane | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});
const chat = async (scenario: SimScenario, held?: ReadonlySet<string>) => (open = await markdownPane(scenario, held));

const last = (scenario: SimScenario) => scenario.steps.length - 1;
const texts = (rows: readonly MetalRow[]) => rows.filter((row) => row.k === "text");
const ops = (pane: MarkdownPane, from: number): MetalOp[] => pane.app.batches.slice(from).flatMap((batch) => batch.ops);
const letters = (words: string) => words.replace(/\s+/g, "");

/** Whether every block is words: a card or a picture has words of its own. */
const wordsOnly = (md: readonly MetalBlock[]): boolean =>
  md.every((block) => {
    const inline = (spans: MetalSpan[] | string) =>
      typeof spans === "string" || spans.every((span) => typeof span === "string" || (!span.pic && !span.tex));
    if (block.b === "q") return wordsOnly(block.c);
    if (block.b === "l") return block.items.every((item) => inline(item.i) && wordsOnly(item.c ?? []));
    return block.b === "p" || block.b === "h"
      ? inline(block.i)
      : block.b === "t" || block.b === "f" || block.b === "hr";
  });

/** The words React draws of each of `sources`, in the same pane. */
async function drawnWords(pane: MarkdownPane, sources: readonly string[]): Promise<string[]> {
  const { Markdown } = await import("../../conversation/Markdown");
  const page = pane.dom.window.document.createElement("section");
  const root = createRoot(page);
  await act(async () =>
    root.render(
      pane.garden.around(
        sources.map((source, at) => (
          <article key={at}>
            <Markdown githubRepository={REPOSITORY}>{source}</Markdown>
          </article>
        )),
      ),
    ),
  );
  await pane.settle();
  for (const tool of page.querySelectorAll(".cv-table-tools, svg, [aria-hidden='true'], [hidden]")) tool.remove();
  const words = [...page.querySelectorAll("article")].map((article) => article.textContent ?? "");
  await act(async () => root.unmount());
  return words;
}

const CORPUS = { ...BLOCKS, ...SPANS, ...NESTED };

test("a reply is sent as the words React draws, whatever is in it, and every chip in it is known", async () => {
  unread.clear();
  const sources = Object.values(CORPUS);
  const scenario = repliesChat(sources);
  const pane = await chat(scenario);
  await pane.at(last(scenario));
  const rows = texts(await allNear(pane));
  const drawn = await drawnWords(pane, sources);
  const words = Object.keys(CORPUS).flatMap((name, at) =>
    wordsOnly(rows[at]!.md!) ? [[name, letters(blockWords(rows[at]!.md!).join("")), letters(drawn[at]!)]] : [],
  );
  expect(words.map(([name, sent]) => [name, sent])).toEqual(words.map(([name, , page]) => [name, page]));
  expect(words.length).toBeGreaterThan(50);
  expect([...unread]).toEqual([]);
});

test("a streamed chunk sends the blocks it changed, an open fence only its new lines", async () => {
  const scenario = streamedChat(STREAMED);
  const pane = await chat(scenario);
  const chunks = scenario.steps.flatMap((step, at) => (step.label === "assistant delta" ? [at] : []));
  const sent: MetalOp[][] = [];
  for (const step of chunks) {
    const from = pane.app.batches.length;
    await pane.at(step);
    sent.push(ops(pane, from).filter((op) => op.op !== "splice"));
  }
  const [, list, table, fence, line, closed] = sent.map((of) => of.filter((op) => op.op === "md" || op.op === "code"));
  // The paragraph over the list is not sent again, nor the list once the table grows under it.
  expect(list).toMatchObject([{ op: "md", from: 1, md: [{ b: "l", items: [{}, {}] }] }]);
  expect(table).toMatchObject([{ op: "md", from: 1, md: [{ b: "l" }, { b: "t" }] }]);
  expect(fence).toMatchObject([
    {
      op: "md",
      from: 2,
      md: [
        { b: "t", rows: [{}, {}] },
        { b: "c", open: true },
      ],
    },
  ]);
  expect(line).toEqual([{ op: "code", at: expect.any(Number), id: expect.any(String), add: " = 4\nlet paths = 3" }]);
  expect(closed).toMatchObject([{ op: "md", from: 3 }]);
  // The reply kept up chunk by chunk is the one a list from the start holds.
  const kept = texts(await pane.at(last(scenario)));
  await pane.ask(false);
  await pane.ask(true);
  expect(texts(pane.app.rows).map((row) => row.md)).toEqual(kept.map((row) => row.md));
});

test("an answer that comes late changes the block that waited for it and no other", async () => {
  const scenario = streamedChat(["It is in `/meadow/later.txt`.\n\nThe shed is dry."], false);
  const pane = await chat(scenario, new Set(["/meadow/later.txt"]));
  await pane.at(last(scenario));
  expect(pane.answers.asked).toContain("/meadow/later.txt");
  const from = pane.app.batches.length;
  pane.answers.release();
  await pane.settle();
  expect(ops(pane, from)).toMatchObject([
    { op: "md", from: 0, to: 1, md: [{ b: "p", i: ["It is in ", { t: "later.txt", chip: "outside" }, "."] }] },
  ]);
});

test("a reply far above the reader asks for nothing until the app says it is near", async () => {
  const scenario = repliesChat(["In `/garden/beds/north.md` and `south.md`.", "The shed is dry."]);
  const pane = await chat(scenario);
  const [first, second] = texts(await pane.at(last(scenario)));
  expect(first!.asks).toBe(true);
  expect(second!.asks).toBeUndefined();
  expect(pane.answers.asked).toEqual([]);
  const from = pane.app.batches.length;
  await pane.press(first!.id, "near");
  await pane.settle();
  expect(pane.answers.asked).toContain("/garden/beds/south.md");
  // The bare name reads as code until the host finds the file.
  expect(ops(pane, from).at(-1)).toMatchObject({ op: "md", from: 0 });
  expect(texts(pane.app.rows)[0]!.md).toMatchObject([
    { b: "p", i: ["In ", { t: "north.md", chip: "path" }, " and ", { t: "south.md", chip: "path" }, "."] },
  ]);
});

test("a bare number goes where the chat's rows say, also once they say another repository", async () => {
  const pull = (repository: string) => `https://github.com/example-org/${repository}/pull/12`;
  const scenario = repliesChat([`It is in ${pull("pond")}.`, "See #12.", "The shed is dry.", "Good.", "And wet."]);
  const [third, fourth] = scenario.steps.flatMap(({ label }, at) => (label === "assistant delta" ? [at] : [])).slice(2);
  const pane = await chat(scenario);
  const cache = newReferenceScopeCache();
  setReferenceChat(cache, scenario.sessionId, undefined);
  /** The transcript has read its rows, the first reply naming `repository`. */
  const read = (repository: string) => {
    const rows = pane
      .rows()
      .map((row) => (row.text?.includes("pull/12") ? { ...row, text: `It is in ${pull(repository)}.` } : row));
    return keepReferences(scenario.sessionId, { cache, scopeOf: referenceScopes(rows, cache) });
  };
  await pane.at(third!);
  let gone = read("pond");
  await pane.at(fourth!);
  const [, before, plain] = texts(pane.app.rows);
  expect(JSON.stringify(before!.md)).toContain(pull("pond"));
  gone();
  gone = read("shed");
  await pane.at(last(scenario));
  gone();
  const [, after, same] = texts(pane.app.rows);
  expect(JSON.stringify(after!.md)).toContain(pull("shed"));
  expect(same).toEqual(plain!);
});

test("a press on a chip opens what it names, and one on a table's Open opens it in the panel", async () => {
  const scenario = repliesChat([
    SPANS["a chat by its name"],
    SPANS["a helper"],
    BLOCKS.table,
    SPANS["a path with its line"],
  ]);
  const pane = await chat(scenario);
  await pane.at(last(scenario));
  const [name, helper, table, path] = texts(await allNear(pane));
  const pressOf = (row: MetalRow) => {
    const [block] = row.md!;
    const spans = block?.b === "p" && Array.isArray(block.i) ? block.i : [];
    return spans.flatMap((span) => (typeof span === "string" ? [] : (span.press ?? [])))[0]!;
  };
  await pane.press(name!.id, pressOf(name!));
  await pane.press(helper!.id, pressOf(helper!));
  await pane.press(table!.id, "block:0:panel");
  await pane.press(path!.id, pressOf(path!));
  expect(pane.garden.opened).toEqual(["chat-water", expect.stringMatching(/^3fa85f64/), "panel"]);
  expect(pane.answers.opened).toEqual([{ path: "/garden/beds/north.swift", line: 12 }]);
});

test("a press on a picture opens the page's viewer on it, with its words and its file", async () => {
  const scenario = repliesChat([BLOCKS.image, SPANS["an image in a line"], BLOCKS["an image the reply holds"]]);
  const pane = await chat(scenario);
  await pane.at(last(scenario));
  const [shed, gate, dot] = texts(await allNear(pane));
  pane.answers.bytes.of = DOT;
  await pane.press(shed!.id, "picture:/garden/shed.png");
  await pane.press(gate!.id, "picture:/garden/gate.png");
  await pane.press(dot!.id, `picture:${DOT}`);
  await pane.settle();
  expect(pane.garden.viewed).toEqual([
    { src: DOT, alt: "The shed", path: "/garden/shed.png" },
    { src: DOT, alt: "the gate", path: "/garden/gate.png" },
    { src: DOT, alt: "A dot" },
  ]);
});

test("a prompt written in Markdown and an opened message from another agent are sent as it too", async () => {
  const b = new SimBuilder("others", "a prompt and a message in Markdown").prompt(PROMPT).say("Done.").turnEnd();
  const scenario = b.incoming(MESSAGE).say("Watering.").turnEnd().build();
  const pane = await chat(scenario);
  const rows = await pane.at(last(scenario));
  expect(rows[0]).toMatchObject({
    k: "prompt",
    md: [{ b: "p", i: ["Please do ", { t: "these", f: 1 }, " first:"] }, { b: "l" }],
  });
  const line = rows.find((row) => row.k === "received")!;
  const body = (await pane.press(line.id, line.toggle)).find((row) => row.k === "body")!;
  expect(body.text).toBeUndefined();
  expect(body.md).toMatchObject([{ b: "p" }, { b: "l", n: 1, items: [{}, {}] }]);
  // Its corner Copy writes the message, not the words drawn of it.
  await pane.press(body.id, "copy");
  expect(pane.copied).toEqual([MESSAGE]);
});
