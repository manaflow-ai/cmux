// l10n-allow-file: test fixtures.
import { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, expect, test } from "bun:test";
import {
  allNear,
  BLOCKS,
  markdownPane,
  NESTED,
  REPOSITORY,
  repliesChat,
  SPANS,
  streamedChat,
  type MarkdownPane,
} from "../../../../test/support/metalMarkdown";
import { annotationText } from "../../../annotations/annotationAnchor";
import { flashAnnotation, revealAnnotation } from "../annotations/annotationActions";
import { addAnnotation, annotationDraft, openAnnotationEditor, removeAnnotation } from "../annotations/annotationModel";
import { SKIPPED } from "../annotations/textAnchor";
import type { SimScenario } from "../sim/script";
import type { MetalBlock, MetalInline } from "./md/schema";
import type { MetalRow } from "./schema";

let open: MarkdownPane | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

const last = (scenario: SimScenario) => scenario.steps.length - 1;
const texts = (rows: readonly MetalRow[]) => rows.filter((row) => row.k === "text");

/** `scenario` in the app alone, and its replies' rows. */
async function chat(scenario: SimScenario, to = last(scenario)) {
  open = await markdownPane(scenario);
  document.documentElement.dataset.metalTranscript = "solo";
  await open.at(to);
  return { session: scenario.sessionId, replies: texts(await allNear(open)) };
}

/** The comments as the app was last told them. */
const notes = () => open!.app.batches.filter((batch) => batch.notes).at(-1)?.notes;

type Said = { from: number; to: number; text: string };
/** The words of `md` as the app counts them, by the span they are in. */
function counted(md: readonly MetalBlock[]): Said[] {
  const out: Said[] = [];
  let at = 0;
  const put = (text: string, cell: boolean) => {
    for (const { 0: word, index } of text.matchAll(/\S+/g)) {
      const from = at + (cell ? text.slice(0, index).replace(/[\t\n]/g, "").length : index);
      out.push({ from, to: from + word.length, text: word });
    }
    at += (cell ? text.replace(/[\t\n]/g, "") : text).length;
  };
  const inline = (words: MetalInline, cell = false) => {
    for (const span of typeof words === "string" ? [words] : words)
      if (typeof span === "string") put(span, cell);
      else for (const part of [span.t, span.after ?? ""]) put(part, cell);
  };
  const read = (blocks: readonly MetalBlock[]) => {
    for (const block of blocks)
      if (block.b === "p" || block.b === "h") inline(block.i);
      else if (block.b === "q") read(block.c);
      else if (block.b === "l")
        for (const item of block.items) {
          inline(item.i);
          read(item.c ?? []);
        }
      else if (block.b === "t")
        for (const row of [block.head ?? [], ...block.rows]) for (const cell of row) inline(cell, true);
      else if (block.b === "f") for (const item of block.items) inline(item.i);
  };
  read(md);
  return out;
}

/** The text the page's own transcript counts of each of `sources`, and what is in it that it does not. */
async function pageTexts(sources: readonly string[]): Promise<{ text: string; skipped: string }[]> {
  const { Markdown } = await import("../conversation/Markdown");
  const page = document.createElement("section");
  const root = createRoot(page);
  const drawn = sources.map((source, at) => (
    <article key={at}>
      <Markdown githubRepository={REPOSITORY}>{source}</Markdown>
    </article>
  ));
  await act(async () => root.render(open!.garden.around(drawn)));
  await open!.settle(60);
  const out = [...page.querySelectorAll("article")].map((article) => ({
    text: annotationText(article, SKIPPED),
    skipped: [...article.querySelectorAll(SKIPPED)].map((one) => one.textContent).join(" "),
  }));
  await act(async () => root.unmount());
  return out;
}

const MORE = {
  "a line broken in a cell": "| Bed | Plants |\n| --- | --- |\n| north<br>south | `oak` |",
  "words after code": "Before.\n\n```swift\nlet beds = 1\n```\n\nAfter it.",
  "words after a chart": '```chart\n{"type": "bar", "labels": ["Mon"], "series": [{"values": [1]}]}\n```\n\nAfter it.',
  "words around equations": "Before $a + b$ mid.\n\n$$\na^2\n$$\n\nAfter it.",
  "words after a footnote": "Oaks[^1] stand.\n\n[^1]: Some **reach** far.\n\nAfter it.",
};
/** What the page says of a picture that did not load is not known to the app's rows. */
const PICTURED = /image|clip/;

test("a comment made in the app is on the same words in the page's transcript, and told back where it was made", async () => {
  const corpus = Object.entries({ ...MORE, ...BLOCKS, ...SPANS, ...NESTED }).filter(([name]) => !PICTURED.test(name));
  const sources = corpus.map(([, source]) => source);
  const { session, replies } = await chat(repliesChat(sources));
  const pages = await pageTexts(sources);
  const wrong: string[] = [];
  let checked = 0;
  for (const [at, [name]] of corpus.entries())
    for (const { from, to, text } of counted(replies[at]!.md!)) {
      const { id } = replies[at]!;
      const page = pages[at]!;
      await open!.say({ annotate: { id, from, to, text } });
      const [made] = annotationDraft(session).annotations;
      const { startOffset, endOffset, messageId } = made?.source ?? {};
      const words = page.text.slice(startOffset, endOffset);
      // The page counts no words of its buttons, and more than its source in an equation.
      const right = made
        ? messageId === id && (words === text || words.includes(text.replaceAll("$", "")))
        : page.skipped.includes(text);
      const { list = [] } = notes() ?? {};
      const [back] = list;
      if (!right || (made && (back?.from !== from || back.to !== to) && words === text))
        wrong.push(`${name}: ${text}, ${words}, ${back?.from}-${back?.to} for ${from}-${to}`);
      if (made) await act(async () => removeAnnotation(session, made.id));
      checked += 1;
    }
  expect(wrong).toEqual([]);
  expect(checked).toBeGreaterThan(200);
}, 60_000);

const REPLY = "The north bed is dry. Water it, then look at the south bed.";
const WORDS = "south bed";
const FROM = REPLY.indexOf(WORDS);

const editor = () => document.querySelector<HTMLElement>(".metal-note .cv-annotation-editor");
const field = () => editor()?.querySelector("textarea");
const seen = () => editor() !== null && editor()!.style.visibility !== "hidden";
async function type(text: string) {
  const { set } = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, "value")!;
  await act(async () => {
    set!.call(field(), text);
    field()!.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
}
/** Where it is among the words, and which way it grows. */
const place = () => {
  const { left, top } = editor()!.style;
  return { left, top, from: editor()!.dataset.anchor };
};
const key = async (key: string) => {
  await act(async () => void field()!.dispatchEvent(new window.KeyboardEvent("keydown", { key, bubbles: true })));
  await open!.settle();
};

/** A chat of one reply, `WORDS` of it commented on in the app. */
async function commented() {
  const { session, replies } = await chat(repliesChat([REPLY]));
  const { id: row } = replies[0]!;
  await open!.say({ annotate: { id: row, from: FROM, to: FROM + WORDS.length, text: WORDS } });
  return { session, row, id: notes()!.list[0]!.id };
}
/** Where the app has them: 80 px wide, 200 under the top of what shows. */
const placed = (id: string, y = 300) => ({
  noted: {
    id,
    sel: [120, y, 80, 20],
    mark: [400, y + 10],
    lines: [[120, y, 80, 20]],
    band: [100, 600],
    side: [20, 820],
    origin: y - 340,
  },
});

test("words commented on in the app get the page's editor over them, which moves with them and keeps what was typed", async () => {
  const { session, replies } = await chat(repliesChat([REPLY]));
  const { id: row } = replies[0]!;
  expect(notes()).toEqual({ add: "Add to chat", list: [] });
  await open!.say({ annotate: { id: row, from: FROM, to: FROM + WORDS.length, text: WORDS } });
  const { id } = notes()!.list[0]!;
  const told = { id, n: "1", label: "Response annotation 1", row, from: FROM, to: FROM + WORDS.length };
  expect(notes()!.list).toEqual([{ ...told, open: true }]);
  // It has the keyboard before the app says where the words are, and shows after.
  expect(document.activeElement).toBe(field()!);
  expect(seen()).toBe(false);
  await open!.say(placed(id));
  expect(seen()).toBe(true);
  expect(document.activeElement).toBe(field()!);
  const layer = editor()!.closest<HTMLElement>(".metal-note")!;
  const words = layer.querySelector<HTMLElement>(".metal-note__words")!;
  // As high as what shows of the transcript; the field's words start where the selected ones do, 8 over their line.
  expect(layer.style).toMatchObject({ top: "100px", height: "500px" });
  expect(words.style.top).toBe("-140px");
  expect(place()).toEqual({ left: "104px", top: "329.5px", from: "bottom" });
  editor()!.getBoundingClientRect = () => new window.DOMRect(104, 248, 294, 44);
  expect(await open!.over(1)).toMatchObject([{ left: 104, top: 248, right: 398, bottom: 292 }]);

  // The reader scrolls: it goes with the words, on the side it was, and out of sight with them.
  await type("Is it wet?");
  await open!.say(placed(id, 130));
  expect(words.style.top).toBe("-310px");
  expect(place()).toEqual({ left: "104px", top: "329.5px", from: "bottom" });
  await open!.say({ noted: null });
  expect(seen()).toBe(false);
  expect(await open!.over(0)).toEqual([]);
  expect(field()!.value).toBe("Is it wet?");
  expect(document.activeElement).toBe(field()!);

  await open!.say(placed(id));
  await key("Enter");
  expect(editor()).toBeNull();
  expect(notes()!.list).toEqual([{ ...told, text: "Is it wet?" }]);
  // Its mark opens it again.
  await open!.say({ note: { id, press: true } });
  expect(field()!.value).toBe("Is it wet?");
  expect(notes()!.list).toEqual([{ ...told, text: "Is it wet?", open: true }]);
  await act(async () => removeAnnotation(session, id));
  await open!.settle();
  expect(notes()!.list).toEqual([]);
  expect(editor()).toBeNull();
});

test("a press on the app's transcript beside the editor keeps a comment or drops it, as one on the page's does", async () => {
  const { session, id } = await commented();
  const ids = () => annotationDraft(session).annotations.map((one) => one.id);
  const aside = (on: string, of?: string) => open!.say({ noteAside: { on, id: of } });
  // On its own mark: nothing. On a reply: the comment stays, with no words yet.
  await aside("mark", id);
  expect(editor()).not.toBeNull();
  await aside("reply");
  expect(editor()).toBeNull();
  expect(ids()).toEqual([id]);

  // A new one with nothing typed is dropped by a press elsewhere, one with words is kept.
  const { row } = notes()!.list[0]!;
  const add = async (words: string) => {
    const from = REPLY.indexOf(words);
    await open!.say({ annotate: { id: row, from, to: from + words.length, text: words } });
    return ids().at(-1)!;
  };
  const dropped = await add("north");
  await aside("other");
  expect(ids()).not.toContain(dropped);
  const kept = await add("Water it");
  await type("Twice.");
  await aside("other");
  expect(editor()).toBeNull();
  expect(notes()!.list).toMatchObject([
    { id, n: "1" },
    { id: kept, n: "2", text: "Twice." },
  ]);

  // Another's mark: what was typed is kept, and the other's editor opens as the press ends.
  const third = await add("then");
  await type("When?");
  await aside("mark", kept);
  await open!.say({ note: { id: kept, press: true } });
  expect(field()!.value).toBe("Twice.");
  expect(notes()!.list).toMatchObject([{ id }, { id: kept, open: true }, { id: third, text: "When?" }]);
  await aside("mark", id);
  expect(field()!.value).toBe("Twice.");
  await aside("other");
  expect(editor()).toBeNull();
  expect(ids()).toEqual([id, kept, third]);
});

test("a comment opened from the composer, or an answer to one, brings its words into the app's view", async () => {
  const { session, row, id } = await commented();
  const [annotation] = annotationDraft(session).annotations;
  await act(async () => expect(revealAnnotation(annotation!)).toBe(true));
  await open!.settle();
  await act(async () => flashAnnotation(annotation!));
  await open!.settle();
  const at = { row, from: FROM, to: FROM + WORDS.length };
  expect(open!.app.went.map(({ go }) => go)).toEqual([at, { ...at, flash: true }]);
  const elsewhere = { ...annotation!, id: `${id}-else`, source: { ...annotation!.source, messageId: "not-here" } };
  expect(revealAnnotation(elsewhere)).toBe(false);
});

test("a comment from the page's transcript is told once its reply is there, on its words though a chart was counted", async () => {
  const [before, after] = ["```mermaid\ngraph LR\n  a --> b\n```\n\nThe bed is dry, ", "and the bed is deep."];
  const scenario = streamedChat([before, after]);
  const { session } = await chat(scenario, 0);
  const text = "the bed";
  const whole = "The bed is dry, and the bed is deep.";
  // The page had the chart's own words in it, "ab", and its name.
  const start = "mermaidab".length + whole.indexOf(text);
  const source = { messageId: "", startOffset: start, endOffset: start + text.length };
  await open!.at(last(scenario));
  const { id: row } = texts(open!.app.rows)[0]!;
  const ids = ["not-here", row].map((messageId) => addAnnotation(session, text, { ...source, messageId }));
  await act(async () => openAnnotationEditor(session, undefined));
  await open!.settle();
  const from = whole.indexOf(text);
  expect(notes()!.list).toEqual([
    { id: ids[1]!, n: "2", label: "Response annotation 2", row, from, to: from + text.length },
  ]);
});

test("the app is told of no comments while the page's own transcript shows them", async () => {
  const scenario = repliesChat([REPLY]);
  open = await markdownPane(scenario);
  await open.at(last(scenario));
  const { id: row } = texts(open.app.rows)[0]!;
  await act(
    async () =>
      void addAnnotation(scenario.sessionId, WORDS, { messageId: row, startOffset: FROM, endOffset: FROM + 9 }),
  );
  await open.settle();
  expect(notes()).toBeUndefined();
  expect(editor()).toBeNull();
});
