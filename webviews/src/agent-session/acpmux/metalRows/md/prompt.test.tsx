// l10n-allow-file: test fixtures.
import { act } from "react";
import { afterEach, expect, test } from "bun:test";
import {
  BEDS,
  blockWords,
  GATE,
  markdownPane,
  png,
  PROMPTS,
  promptsChat,
  put,
  SHED,
  type MarkdownPane,
} from "../../../../../test/support/metalMarkdown";
import { attachmentRetry } from "../../../../pages/shared/attachmentRetry";
import { setComposerSettings } from "../../composerSettings";
import { translate } from "../../i18n";
import type { MetalRow } from "../schema";
import type { MetalPiece } from "./schema";

let open: MarkdownPane | undefined;
const { delaysMs } = attachmentRetry;
afterEach(async () => {
  attachmentRetry.delaysMs = delaysMs;
  await open?.close();
  open = undefined;
  setComposerSettings({ attachmentView: "inline" });
});

const drawn = (row: MetalRow | undefined) => row && { text: row.text, md: row.md, over: row.over };
const prompts = (pane: MarkdownPane) => pane.app.rows.filter((row) => row.k === "prompt");

/** The chat of `sent`, at its end. */
async function chat(...sent: Parameters<typeof promptsChat>[0]): Promise<MarkdownPane> {
  const scenario = promptsChat(sent);
  open = await markdownPane(scenario);
  await open.at(scenario.steps.length - 1);
  return open;
}

/** A picture in its box: 160 tall at most, 480 wide at most, its own shape. */
const gate: MetalPiece = { p: "pic", id: "gate", w: 213, h: 160, label: "gate.png", press: "pic:gate" };
const beds: MetalPiece = { p: "pic", id: "beds", w: 480, h: 120, label: "beds.png", press: "pic:beds" };

/** Each bubble's words as the app has them, and as the page draws them. */
const said = ({ text, md }: MetalRow) => text ?? blockWords(md ?? []).join("");
const letters = (words: string) => words.replace(/\s+/g, "");
const sameWords = async (pane: MarkdownPane) => {
  const page = (await pane.drawn()).flatMap((line) => /^prompt: ([^]*)$/.exec(line)?.slice(1) ?? []);
  expect(prompts(pane).map((row) => letters(said(row)))).toEqual(page.map(letters));
};

test("a prompt's pictures stand where its bubble draws them", async () => {
  const pane = await chat(
    { text: "Water the ferns." },
    PROMPTS["a picture in its words"]!,
    PROMPTS["a picture by its Markdown"]!,
    PROMPTS["pictures beside its words"]!,
    PROMPTS["pictures and no words"]!,
  );
  const inline = () => prompts(pane).map(drawn);
  const none = { text: undefined, md: undefined, over: undefined };
  const both = [gate, beds];
  expect(inline()).toEqual([
    { ...none, text: "Water the ferns." },
    { ...none, md: [{ b: "w", i: ["Paint the gate ", { t: "", piece: gate }, " and the shed."] }] },
    {
      ...none,
      md: [
        { b: "p", i: ["Plant ", { t: "these", f: 1 }, " beds:"] },
        { b: "w", i: [{ t: "", piece: beds }, "before June."] },
      ],
    },
    {
      ...none,
      md: [
        { b: "w", i: "Which is better?" },
        { b: "strip", look: "images", pieces: both },
      ],
    },
    { ...none, over: [{ look: "placed", pieces: both }] },
  ]);
  await sameWords(pane);

  // The strip view has them all over the bubble.
  await act(async () => setComposerSettings({ attachmentView: "strip" }));
  await pane.settle();
  expect(inline().map((row) => row?.over)).toEqual([
    undefined,
    [{ look: "placed", pieces: [gate] }],
    [{ look: "placed", pieces: [beds] }],
    [{ look: "images", pieces: both }],
    [{ look: "placed", pieces: both }],
  ]);
  expect(inline()[1]!.text).toBe("Paint the gate  and the shed.");
  expect(inline()[4]).toMatchObject({ text: undefined, md: undefined });
  await sameWords(pane);
});

test("a link in a prompt's words is a link, its other words as they were typed", async () => {
  const pane = await chat(PROMPTS["a link in its words"]!);
  expect(prompts(pane)[0]!.md).toEqual([
    {
      b: "w",
      i: ["Read ", { t: "https://example.com/almanac", chip: "web", href: "https://example.com/almanac" }, " first."],
    },
  ]);
});

test("a prompt's picture is read when the app asks for it, once, and sent when its box is known", async () => {
  const first = { ...SHED, id: "first" };
  const pane = await chat({ text: "What is this?", images: [first] }, { text: "And this?", images: [first] });
  const { sent, read } = pane.garden;
  const boxes = (rows: readonly MetalRow[]) =>
    rows.flatMap(({ md = [] }) => md.flatMap((block) => (block.b === "strip" ? block.pieces : [])));
  // A square until its size is known, as on the page.
  expect(boxes(pane.app.rows)).toMatchObject([
    { id: "first", w: 160, h: 160 },
    { id: "first", w: 160, h: 160 },
  ]);
  expect(read).toEqual([]);
  sent.set("first", png(640, 480));
  const [answer] = await pane.pictures(["first"]);
  expect(answer!.pic).toEqual({ id: "first", w: 640, h: 480, data: png(640, 480) });
  expect(boxes(answer!.rows)).toMatchObject([
    { w: 213, h: 160 },
    { w: 213, h: 160 },
  ]);
  await pane.pictures(["first"]);
  expect(read).toEqual(["first"]);
});

test("a prompt's picture that cannot be read says so, and comes once it is tried again", async () => {
  attachmentRetry.delaysMs = [0];
  const late = { ...GATE, id: "late" };
  const pane = await chat({ text: "Paint it.", images: [late] });
  const slot = () => prompts(pane)[0]!.md![1];
  const [none] = await pane.pictures(["late"]);
  expect(none!.pic).toEqual({ id: "late", w: 0, h: 0 });
  expect(slot()).toMatchObject({
    pieces: [
      {
        as: "failed",
        w: 213,
        h: 160,
        label: translate("image.failed"),
        word: translate("composer.retryAttachment"),
        press: "again:late",
      },
    ],
  });
  pane.garden.sent.set("late", png(640, 480));
  await pane.press(prompts(pane)[0]!.id, "again:late");
  await pane.settle();
  expect(pane.app.pics.at(-1)!.pic).toEqual({ id: "late", w: 640, h: 480, data: png(640, 480) });
  expect(slot()).toMatchObject({ pieces: [{ press: "pic:late" }] });
});

test("a press on a prompt's picture opens the page's viewer on it", async () => {
  const pressed = { ...BEDS, id: "pressed" };
  const pane = await chat({
    text: "Paint it now.",
    images: [pressed],
    inlineParts: [put(pressed), { kind: "text", text: "now" }],
  });
  pane.garden.sent.set("pressed", png(1200, 300));
  await pane.press(prompts(pane)[0]!.id, "pic:pressed");
  await pane.settle();
  expect(pane.garden.viewed).toEqual([{ src: png(1200, 300), alt: expect.stringContaining("beds.png") }]);
});
