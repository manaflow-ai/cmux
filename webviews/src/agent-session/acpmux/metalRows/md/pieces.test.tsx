// l10n-allow-file: test fixtures.
import { act } from "react";
import { afterEach, expect, test } from "bun:test";
import {
  bubbleWords,
  link,
  markdownPane,
  PICKED,
  png,
  PROMPTS,
  promptsChat,
  putFile,
  SOWING,
  withPaste,
  words,
  type MarkdownPane,
} from "../../../../../test/support/metalMarkdown";
import { attachmentRetry } from "../../../../pages/shared/attachmentRetry";
import { setComposerSettings } from "../../composerSettings";
import { posterRetry } from "../../conversation/videoReads";
import { translate } from "../../i18n";
import type { MetalBlock, MetalPiece } from "./schema";

let open: MarkdownPane | undefined;
const waits = [attachmentRetry.delaysMs, posterRetry.delaysMs] as const;
afterEach(async () => {
  [attachmentRetry.delaysMs, posterRetry.delaysMs] = waits;
  await open?.close();
  open = undefined;
  setComposerSettings({ attachmentView: "inline" });
});

async function chat(...sent: Parameters<typeof promptsChat>[0]): Promise<MarkdownPane> {
  const scenario = promptsChat(sent);
  open = await markdownPane(scenario);
  await open.at(scenario.steps.length - 1);
  return open;
}

const prompts = (pane: MarkdownPane) => pane.app.rows.filter((row) => row.k === "prompt");
const drawn = (pane: MarkdownPane) => prompts(pane).map(({ text, md, over }) => ({ text, md, over }));
const at = (piece: MetalPiece) => ({ t: "", piece });
const sameWords = async (pane: MarkdownPane) => {
  const { app, page } = await bubbleWords(pane);
  expect(app).toEqual(page);
};

const from = translate("attachment.source", { name: "Notebook" });
const notes: MetalPiece = {
  p: "file",
  icon: "doc",
  head: "planting-",
  tail: "notes.md",
  after: "2.3 kB",
  title: "/garden/planting-notes.md",
};
const badged: MetalPiece = {
  ...notes,
  title: `${notes.title}\n${from}`,
  badge: { id: "icon:com.example.notebook", title: from },
};
const plan: MetalPiece = { p: "file", icon: "doc", head: "plan.pdf", after: "117.2 kB", title: "/garden/plan.pdf" };
const beds: MetalPiece = { p: "file", icon: "folder", head: "beds/", title: "/garden/beds/" };
const pem: MetalPiece = { p: "file", icon: "key", head: "gate.pem", after: "94 byte", title: "/garden/gate.pem" };
const zip: MetalPiece = {
  p: "file",
  icon: "archive",
  head: "seed-catal",
  tail: "ogue.zip",
  after: "3.8 kB",
  title: "/garden/seed-catalogue.zip",
};
const sowing = { p: "file", icon: "doc", head: "sowing.txt", after: "27 byte", title: "sowing.txt" } as const;
const clip: MetalPiece = {
  p: "clip",
  id: "shed-frame",
  w: 284,
  h: 160,
  label: translate("composer.playVideo", { name: "shed.mov", length: "0:12" }),
  title: "shed.mov",
  time: "0:12",
  press: "clip:/garden/shed.mov",
};

test("the files and the clips sent with a prompt stand where its bubble draws them", async () => {
  const pane = await chat(
    PROMPTS["files in its words"]!,
    PROMPTS["files beside its words"]!,
    PROMPTS["a file and no words"]!,
    PROMPTS["a clip in its words"]!,
  );
  const none = { text: undefined, md: undefined, over: undefined };
  expect(drawn(pane)).toEqual([
    {
      ...none,
      md: [{ b: "w", i: ["Read ", at(badged), at(beds), " and then ", at(pem), at(zip), "."] }],
    },
    {
      ...none,
      md: [
        { b: "w", i: "Read both." },
        { b: "strip", look: "files", pieces: [plan, notes] },
      ],
    },
    { ...none, over: [{ look: "placed", pieces: [plan] }] },
    { ...none, md: [{ b: "w", i: ["Look at ", at(clip), " now."] }] },
  ]);
  await sameWords(pane);

  // The strip view has them all over the bubble.
  await act(async () => setComposerSettings({ attachmentView: "strip" }));
  await pane.settle();
  expect(drawn(pane).map(({ over }) => over)).toEqual([
    [{ look: "placed", pieces: [badged, beds, pem, zip] }],
    [{ look: "files", pieces: [plan, notes] }],
    [{ look: "placed", pieces: [plan] }],
    [{ look: "placed", pieces: [clip] }],
  ]);
  await sameWords(pane);
});

const picked = { p: "pick", icon: "pick", head: "span", tail: " · “The south bed, by the wall”" } as const;
const pick = (piece: MetalPiece): MetalBlock => ({ b: "strip", look: "picks", pieces: [piece] });

test("a pick, another agent's paste and the annotations sent with a prompt are parts of it", async () => {
  const pane = await chat(
    PROMPTS["a pick on a page"]!,
    PROMPTS["a pick in the browser"]!,
    PROMPTS["another agent's paste"]!,
    PROMPTS["annotations with it"]!,
  );
  const shut = { after: "UI element · .bed-title", press: "part:typed:0:pick:1" };
  expect(drawn(pane)).toEqual([
    {
      text: undefined,
      over: undefined,
      md: [{ b: "w", i: "Why?" }, pick({ ...picked, ...shut }), { b: "w", i: "Move it." }],
    },
    {
      text: undefined,
      over: undefined,
      md: [
        pick({
          p: "pick",
          n: "2",
          head: "Make this green",
          after: "Page element · button · example.com",
          press: "part:typed:0:pick:0",
        }),
      ],
    },
    {
      text: undefined,
      over: undefined,
      md: [
        { b: "w", i: "Read this:" },
        {
          b: "paste",
          label: translate("transcript.pastedFrom", { name: "Codex" }),
          t: "From Codex: the beds are dry.\nWater the north one first.",
        },
        { b: "w", i: "Is it right?" },
      ],
    },
    {
      text: "Water both.",
      md: undefined,
      over: [{ look: "files", pieces: [{ p: "notes", label: translate("annotation.labels", { numbers: "4–5" }) }] }],
    },
  ]);
  await sameWords(pane);

  const [first] = prompts(pane);
  await pane.press(first!.id, shut.press);
  const report = { open: true, report: PICKED, less: translate("composer.chip.collapse") } as const;
  expect(prompts(pane)[0]!.md![1]).toEqual(pick({ ...picked, ...shut, ...report }));
  await sameWords(pane);
  await pane.press(first!.id, shut.press);
  expect(prompts(pane)[0]!.md![1]).toEqual(pick({ ...picked, ...shut }));
});

test("a text file opened from the app shows its words, and never behind its prompt's fold", async () => {
  const long = Array.from({ length: 30 }, (_, bed) => `Bed ${bed + 1} needs water.`).join("\n");
  const file = putFile({ name: "sowing.txt", size: SOWING.length, mimeType: "text/plain", text: SOWING });
  const pane = await chat(PROMPTS["a text file with no file behind it"]!, {
    text: `${long}\n`,
    inlineParts: [words(`${long}\n`), file],
  });
  const shut = { ...sowing, press: "part:paste:1" } as const;
  expect(prompts(pane).map((row) => row.md)).toEqual([
    [{ b: "w", i: ["Follow ", at(shut), " today."] }],
    [{ b: "w", i: [`${long}\n`, at(shut)] }],
  ]);
  const folds = () => prompts(pane).map((row) => row.fold && (row.open ?? false));
  expect(folds()).toEqual([undefined, false]);
  for (const { id } of prompts(pane)) await pane.press(id, shut.press);
  const opened = at({ ...shut, open: true });
  expect(prompts(pane).map((row) => row.md)).toEqual([
    [
      { b: "w", i: ["Follow ", opened] },
      { b: "paste", t: SOWING },
      { b: "w", i: " today." },
    ],
    [
      { b: "w", i: [`${long}\n`, opened] },
      { b: "paste", t: SOWING },
    ],
  ]);
  expect(folds()).toEqual([undefined, true]);
  await sameWords(pane);
  for (const { id } of prompts(pane)) await pane.press(id, shut.press);
  expect(prompts(pane)[0]!.md).toEqual([{ b: "w", i: ["Follow ", at(shut), " today."] }]);
  expect(folds()).toEqual([undefined, true]);
});

test("a long paste of another agent is its start until its prompt is opened", async () => {
  const handoff = `From Codex: the beds are dry.\n${"Water the north one again. ".repeat(300)}`;
  const pane = await chat(withPaste(handoff));
  const row = () => prompts(pane)[0]!;
  const pasted = () => row().md!.flatMap((block) => (block.b === "paste" ? [block.t] : []));
  expect(row()).toMatchObject({ fold: { head: true } });
  expect(pasted()).toEqual([handoff.slice(0, 4_000)]);
  await sameWords(pane);
  await pane.press(row().id);
  expect(row()).toMatchObject({ fold: { head: true }, open: true });
  expect(pasted()).toEqual([handoff]);
  await sameWords(pane);
});

test("an image sent by its file's link is its picture, and its file when it cannot be read", async () => {
  const pane = await chat(PROMPTS["an image by its file's link"]!);
  const id = "file:/garden/wall.png";
  const said = () => prompts(pane)[0]!.md;
  const picture: MetalPiece = { p: "pic", id, w: 160, h: 160, label: "wall.png", press: `pic:${id}` };
  expect(said()).toEqual([{ b: "w", i: ["Look at ", at(picture), "."] }]);
  await pane.pictures([id]);
  const file: MetalPiece = { p: "file", icon: "doc", head: "wall.png", title: "/garden/wall.png" };
  expect(said()).toEqual([{ b: "w", i: ["Look at ", at(file), "."] }]);
  pane.answers.bytes.of = png(640, 480);
  const [answer] = await pane.pictures([id]);
  expect(answer!.pic).toEqual({ id, w: 640, h: 480, data: png(640, 480) });
  expect(said()).toMatchObject([{ i: ["Look at ", { piece: { p: "pic", w: 213, h: 160 } }, "."] }]);
});

const jpeg = png(640, 480).replace("image/png", "image/jpeg");

test("a clip sent with no frame has the one the host reads of it, once the reader is near", async () => {
  // A video of its own: what the host said of one is kept as long as the page.
  const pane = await chat({
    text: "And this?",
    inlineParts: [words("And this?"), link({ name: "pond.mov", size: 90_000, mimeType: "video/quicktime" })],
  });
  const path = "/garden/pond.mov";
  const { videos } = pane.answers;
  videos.set(path, { info: { durationMs: 12_400, width: 640, height: 480, poster: jpeg } });
  const row = () => prompts(pane)[0]!;
  const tile = () => row().md!.flatMap((block) => (block.b === "strip" ? block.pieces : []));
  expect(row().asks).toBe(true);
  expect(tile()).toEqual([
    { p: "clip", w: 160, h: 160, label: translate("media.play"), title: "pond.mov", press: `clip:${path}` },
  ]);
  await pane.press(row().id, "near");
  const id = `${path}:poster`;
  while (row().asks) await pane.settle(1);
  expect(tile()).toMatchObject([{ id, w: 213, h: 160, time: "0:12" }]);
  const [answer] = await pane.pictures([id]);
  expect(answer!.pic.data).toBe(jpeg);
});

test("a press on a clip opens the page's player; one nothing can play says so", async () => {
  const pane = await chat(PROMPTS["a clip in its words"]!);
  const [row] = prompts(pane);
  const path = "/garden/shed.mov";
  await pane.press(row!.id, `clip:${path}`);
  expect(pane.answers.opened).toEqual([{ src: path }]);
  const word = () => (prompts(pane)[0]!.md![0] as { i: { piece?: { word?: string } }[] }).i[1]!.piece!.word;
  expect(word()).toBe(translate("media.cantPlayHere"));
  pane.answers.videos.set(path, { plays: "data:video/mp4;base64,AAAA" });
  await pane.press(row!.id, `clip:${path}`);
  expect(word()).toBeUndefined();
  const { document } = pane.dom.window;
  expect(document.querySelector(".acpmux-image-viewer-title")?.textContent).toBe("shed.mov");
  expect(document.querySelector("video")?.getAttribute("src")).toBe("data:video/mp4;base64,AAAA");
});

test("a clip's frame that cannot be read is read again by itself", async () => {
  attachmentRetry.delaysMs = [];
  posterRetry.delaysMs = [0];
  const pane = await chat(PROMPTS["a clip in its words"]!);
  const [none] = await pane.pictures(["shed-frame"]);
  expect(none!.pic).toEqual({ id: "shed-frame", w: 0, h: 0 });
  pane.garden.sent.set("shed-frame", jpeg);
  while (!pane.app.pics.at(-1)!.pic.data) await pane.settle(1);
  expect(pane.app.pics.at(-1)!.pic).toEqual({ id: "shed-frame", w: 1280, h: 720, data: jpeg });
  expect(prompts(pane)[0]!.md).toMatchObject([{ i: ["Look at ", { piece: { id: "shed-frame", w: 284 } }, " now."] }]);
});
