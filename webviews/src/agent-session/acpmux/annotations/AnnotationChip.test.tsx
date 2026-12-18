// The annotation chip's words (AnnotationChip.tsx): each sent message's chip names its annotations'
// running numbers, and a reply that cites them starts the count again (Leo, 2026-12-12: "if i hav ea
// bunch of single annotations then they just show up as "one annotation" instead of eventually being
// enumerated and then having that enumeration reset when you respond citing them"). A lone
// annotation's hover card has no number badge ("if it's only one annotation, i dont see the point of
// having this big 1 here inside").
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { AnnotationChip } from "./AnnotationChip";
import { annotationChipLabel, annotationListPlacement } from "./annotationChipLayout";
import { AnnotationRef } from "./AnnotationRef";
import {
  annotationNumberRuns,
  markAnnotationAnswered,
  numberedAnnotations,
  resetAnnotationStore,
  trackSentAnnotations,
  type ResponseAnnotation,
} from "./annotationModel";
import { translatorFor } from "../i18n";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const t = translatorFor("en");
const source = { messageId: "row-1", startOffset: 0, endOffset: 4 };
const note = (id: string): ResponseAnnotation => ({ id, text: id, source });

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "NodeFilter",
    "HTMLElement",
    "Element",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    NodeFilter: dom.window.NodeFilter,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  resetAnnotationStore();
});

/** The chip over each sent message, as UserBubble draws it. */
const bubbleLabel = (chat: string, sent: readonly ResponseAnnotation[]) =>
  annotationChipLabel(t, numberedAnnotations(sent, chat, false));

test("numbers read as runs", () => {
  expect(annotationNumberRuns([3])).toBe("3");
  expect(annotationNumberRuns([2, 3, 4])).toBe("2–4");
  expect(annotationNumberRuns([5, 2])).toBe("2, 5");
  expect(annotationNumberRuns([1, 2, 3, 5])).toBe("1–3, 5");
});

test("single annotations sent one by one read Annotation 1, 2, 3, and the next after a citing reply reads Annotation 1", () => {
  resetAnnotationStore();
  const chat = "chip-chat";
  const [a, b, c, next] = [note("a"), note("b"), note("c"), note("next")];
  trackSentAnnotations(chat, [a]);
  trackSentAnnotations(chat, [b]);
  trackSentAnnotations(chat, [c]);
  expect([a, b, c].map((sent) => bubbleLabel(chat, [sent]))).toEqual(["Annotation 1", "Annotation 2", "Annotation 3"]);
  // The reply cites all three: the sequence resets, the sent messages keep what they read.
  markAnnotationAnswered(1, a.id);
  markAnnotationAnswered(2, b.id);
  markAnnotationAnswered(3, c.id);
  // The composer's chip, before the send, already reads the next number.
  expect(annotationChipLabel(t, numberedAnnotations([next], chat))).toBe("Annotation 1");
  trackSentAnnotations(chat, [next]);
  expect(bubbleLabel(chat, [next])).toBe("Annotation 1");
  expect([a, b, c].map((sent) => bubbleLabel(chat, [sent]))).toEqual(["Annotation 1", "Annotation 2", "Annotation 3"]);
});

test("a draft already on screen updates when a reply cites the pending annotations", async () => {
  const container = installDom();
  const chat = "open-draft";
  trackSentAnnotations(chat, [note("first"), note("second")]);
  root = createRoot(container);
  await act(async () => root!.render(<AnnotationChip annotations={[note("draft")]} sessionId={chat} />));
  const label = () => container.querySelector(".cv-annotation-chip__label")?.textContent;
  expect(label()).toBe("Annotation 3");
  await act(async () => markAnnotationAnswered(1, "first"));
  expect(label()).toBe("Annotation 3");
  await act(async () => markAnnotationAnswered(2, "second"));
  expect(label()).toBe("Annotation 1");
});

test("rendered citations reset the next number and each click finds its own source", async () => {
  const container = installDom();
  const chat = "citation-chat";
  const targets: string[] = [];
  const items = ["first", "second", "third"].map((id) => {
    const row = document.createElement("div");
    row.className = "acpmux-row acpmux-assistant";
    row.dataset.rowId = id;
    row.textContent = id;
    row.scrollIntoView = () => targets.push(id);
    document.body.append(row);
    const item = { ...note(id), source: { ...source, messageId: id } };
    trackSentAnnotations(chat, [item]);
    return item;
  });
  expect(numberedAnnotations([note("next")], chat)[0]?.number).toBe(4);
  root = createRoot(container);
  await act(async () => {
    root!.render(items.map((item, index) => <AnnotationRef key={item.id} index={index + 1} id={item.id} />));
  });
  expect(numberedAnnotations([note("next")], chat)[0]?.number).toBe(1);
  await act(async () => trackSentAnnotations(chat, [note("next")]));
  for (const button of container.querySelectorAll<HTMLElement>(".cv-annotation-ref")) button.click();
  expect(targets).toEqual(["first", "second", "third"]);
});

test("a message with several annotations names their range, or the numbers when they are apart", () => {
  resetAnnotationStore();
  const chat = "chip-range";
  const [a, b, c, d] = [note("ra"), note("rb"), note("rc"), note("rd")];
  trackSentAnnotations(chat, [a]);
  trackSentAnnotations(chat, [b, c, d]);
  expect(bubbleLabel(chat, [b, c, d])).toBe("Annotations 2–4");
  expect(
    annotationChipLabel(t, [
      { ...a, number: 2 },
      { ...b, number: 5 },
    ]),
  ).toBe("Annotations 2, 5");
});

test("the chip shows its label, and a lone annotation's hover card has no number badge", async () => {
  resetAnnotationStore();
  const container = installDom();
  root = createRoot(container);
  await act(async () => root!.render(<AnnotationChip annotations={[{ ...note("solo"), number: 4 }]} readOnly />));
  expect(container.querySelector(".cv-annotation-chip__label")?.textContent).toBe("Annotation 4");
  await act(async () => (container.querySelector(".cv-annotation-chip__main") as HTMLElement).click());
  const card = dom!.window.document.querySelector(".cv-annotation-list");
  expect(card).not.toBeNull();
  expect(card!.querySelector(".cv-annotation-list__number")).toBeNull();

  await act(async () =>
    root!.render(
      <AnnotationChip
        annotations={[
          { ...note("p"), number: 4 },
          { ...note("q"), number: 5 },
        ]}
        readOnly
      />,
    ),
  );
  expect(container.querySelector(".cv-annotation-chip__label")?.textContent).toBe("Annotations 4–5");
  const numbers = [...dom!.window.document.querySelectorAll(".cv-annotation-list__number")].map((n) => n.textContent);
  expect(numbers).toEqual(["4", "5"]);
});

test("the hover card opens below a chip near the window's top, above one with room", () => {
  // A sent message's chip near the top: no room above, so the card opens under it, fully in view.
  const nearTop = annotationListPlacement({ left: 40, top: 30, bottom: 54 }, 1200, 800, false);
  expect(nearTop.top).toBe(60);
  expect(nearTop.bottom).toBeUndefined();
  expect(nearTop.maxHeight).toBe(320);
  // The composer's chip at the bottom: the card stays over it.
  const nearBottom = annotationListPlacement({ left: 40, top: 740, bottom: 764 }, 1200, 800, false);
  expect(nearBottom.bottom).toBe(66);
  expect(nearBottom.top).toBeUndefined();
  // A reply's marker near the bottom: its card flips over it.
  const marker = annotationListPlacement({ left: 40, top: 760, bottom: 780 }, 1200, 800, true);
  expect(marker.bottom).toBe(46);
});

test("a reply distinguishes selections sent as Annotation 1 and keeps their targets", async () => {
  const container = installDom();
  const { MessageRow } = await import("../rows/MessageRow");
  const { createRowsStore, TranscriptRowsContext } = await import("../pane/rowsStore");
  const targets: string[] = [];
  const cite = (id: string) => `:cmux-annotation{index="1" id="${id}"}`;
  for (const id of ["a", "b", "c"]) {
    const row = document.createElement("div");
    row.className = "acpmux-row acpmux-assistant";
    row.dataset.rowId = id;
    row.textContent = id;
    row.scrollIntoView = () => targets.push(id);
    document.body.append(row);
    trackSentAnnotations("collision", [{ ...note(id), source: { ...source, messageId: id, endOffset: id.length } }]);
    markAnnotationAnswered(1, id);
  }
  const answer = {
    kind: "assistant",
    id: "final",
    version: 1,
    at: 4,
    text: `${cite("b")} second\n\n\`${cite("a")}\` first\n\n${cite("c")} third`,
  };
  const store = createRowsStore([
    { kind: "assistant", id: "old", version: 1, at: 0, text: cite("old") },
    { kind: "user", id: "prompt", version: 1, at: 1 },
    { kind: "assistant", id: "progress", version: 1, at: 2, text: cite("a") },
    { kind: "activity", id: "work", version: 1, at: 3 },
    answer,
  ]);
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <TranscriptRowsContext.Provider value={store}>
        <MessageRow row={answer} expanded={false} onToggleActivity={() => {}} />
      </TranscriptRowsContext.Provider>,
    );
  });
  const buttons = [...container.querySelectorAll<HTMLElement>(".cv-annotation-ref")];
  expect(buttons.map((button) => button.textContent)).toEqual(["Annotation 2", "Annotation 1", "Annotation 3"]);
  for (const button of buttons) {
    expect(button.getAttribute("aria-label")).toContain(button.textContent!);
    button.click();
  }
  expect(targets).toEqual(["b", "a", "c"]);
});

test("reply numbering preserves explicit numbers and stays stable when more citations arrive", async () => {
  const { replyNumbers } = await import("./ReplyAnnotations");
  const row = {
    kind: "assistant",
    id: "stream",
    version: 1,
    at: 1,
    text: ':cmux-annotation{index="3" id="third"} :cmux-annotation{index="1" id="first"}',
  };
  const initial = replyNumbers([], row);
  expect([...initial]).toEqual([
    ["third", 3],
    ["first", 1],
  ]);
  const more = row.text + ' :cmux-annotation{index="1" id="new"} :cmux-annotation{index="1" id="third"}';
  const final = { ...row, text: more };
  expect([...replyNumbers([final], final)]).toEqual([...initial, ["new", 2]]);
});
