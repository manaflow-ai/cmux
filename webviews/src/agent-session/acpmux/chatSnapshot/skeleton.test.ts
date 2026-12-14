// The copy's prompt takes clicks and typing before the live composer is up, and hands what it holds to the
// live prompt (Leo, 2026-11-22: "a composer that's TECHNICALLY not wholly interactive as in it'd send data but
// you can click around on it and type in it, that's enough").
import { expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { JSDOM } from "jsdom";
import { COMPOSER_READY_EVENT } from "../composerFocus";
import { handOverSkeleton } from "./live";
import { SNAPSHOT_SKELETON_ATTRIBUTE, SNAPSHOT_TYPED_ATTRIBUTE } from "./shared";
import { copyPrompt, drawSkeleton, skeletonField } from "./skeleton";

const PROMPT = (inner: string, cls = "acpmux-composer-prompt") =>
  `<div class="${cls}"><div class="acpmux-md-field"><span class="acpmux-md-placeholder">Ask anything</span>` +
  `<div class="acpmux-md-root">${inner}</div></div></div>`;

function page(copyMarkup: string, liveMarkup = "") {
  const win = new JSDOM(
    `<!doctype html><body><div id="root">${liveMarkup}</div><cmux-chat-snapshot></cmux-chat-snapshot></body>`,
    { url: "http://localhost/" },
  ).window as unknown as Window & typeof globalThis;
  const doc = win.document;
  // The copy lives in the snapshot host's shadow root, as paint.ts draws it: the page's selectors never find it.
  const shadow = doc.querySelector("cmux-chat-snapshot")!.attachShadow({ mode: "open" });
  shadow.innerHTML = `<div id="copy">${copyMarkup}</div>`;
  // JSDOM lays nothing out: the copy's prompt gets a box.
  win.HTMLElement.prototype.getBoundingClientRect = function () {
    return { left: 10, top: 500, width: 600, height: 48, right: 610, bottom: 548, x: 10, y: 500 } as DOMRect;
  };
  const typed: string[] = [];
  doc.execCommand = ((command: string, _ui: boolean, value?: string) => {
    if (command !== "insertText" || !value) return false;
    typed.push(value);
    (doc.activeElement as HTMLElement).textContent += value;
    return true;
  }) as typeof doc.execCommand;
  return { win, doc, copy: shadow.getElementById("copy")!, typed };
}

const EDITABLE = '<div contenteditable="true" class="ProseMirror"><p><br></p></div>';

test("an empty prompt in the copy gets a field that takes focus and holds Enter", () => {
  const { doc, copy } = page(PROMPT(EDITABLE));
  const prompt = copyPrompt(copy);
  expect(prompt?.getAttribute("contenteditable")).toBe("true");
  const field = drawSkeleton(doc, copy, prompt!)!;
  expect(field.hasAttribute(SNAPSHOT_SKELETON_ATTRIBUTE)).toBe(true);
  expect(field.parentElement).toBe(doc.body);
  expect(doc.getElementById("root")!.contains(field)).toBe(false);
  expect(doc.activeElement).toBe(field);
  expect(field.style.left).toBe("10px");
  expect(field.style.top).toBe("500px");
  const enter = new doc.defaultView!.KeyboardEvent("keydown", { key: "Enter", cancelable: true });
  field.dispatchEvent(enter);
  expect(enter.defaultPrevented).toBe(true);
  const line = new doc.defaultView!.KeyboardEvent("keydown", { key: "Enter", shiftKey: true, cancelable: true });
  field.dispatchEvent(line);
  expect(line.defaultPrevented).toBe(false);
});

// The copy's composer box is a picture of the page: it never grows. The field over its prompt grew down from
// the prompt's line as the typed text wrapped (up to a third of the window), and its second line drew under
// the box, over the footer's controls, until the live composer came (seconds in a busy app). It keeps the
// prompt's size and scrolls inside it, as the live prompt does at its cap.
test("the field keeps the copy's prompt size as its text wraps", () => {
  const { doc, copy } = page(PROMPT(EDITABLE));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  expect(field.style.height).toBe("48px");
  expect(field.style.maxHeight).toBe("48px");
  expect(field.style.overflow).toBe("auto");
});

test("typing hides the copy's placeholder", () => {
  const { doc, copy } = page(PROMPT(EDITABLE));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  field.textContent = "hi";
  field.dispatchEvent(new doc.defaultView!.Event("input"));
  expect(copy.querySelector<HTMLElement>(".acpmux-md-placeholder")!.style.visibility).toBe("hidden");
});

test("no field over a draft, a hidden prompt or a copy with no prompt", () => {
  expect(copyPrompt(page(PROMPT('<div contenteditable="true"><p>draft</p></div>')).copy)).toBeUndefined();
  expect(copyPrompt(page(PROMPT(EDITABLE, "acpmux-composer-prompt is-hidden")).copy)).toBeUndefined();
  expect(copyPrompt(page("<p>no composer</p>").copy)).toBeUndefined();
});

test("focus does not move off an element that already has it", () => {
  const { doc, copy } = page(PROMPT(EDITABLE), '<input id="other">');
  doc.getElementById("other")!.focus();
  drawSkeleton(doc, copy, copyPrompt(copy)!);
  expect(doc.activeElement?.id).toBe("other");
});

test("the text goes into the live prompt at once when its editor is up", () => {
  const { doc, copy, typed } = page(PROMPT(EDITABLE), PROMPT(EDITABLE));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  field.textContent = "fix the build";
  handOverSkeleton(doc);
  expect(skeletonField(doc)).toBeNull();
  expect(typed).toEqual(["fix the build"]);
  expect(doc.activeElement).toBe(doc.querySelector("#root [contenteditable='true']"));
});

test("the field waits over the live prompt until its editor is up, then hands over", () => {
  const { win, doc, copy, typed } = page(PROMPT(EDITABLE), PROMPT(""));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  field.textContent = "hello";
  handOverSkeleton(doc);
  expect(skeletonField(doc)).toBe(field);
  expect(doc.documentElement.hasAttribute(SNAPSHOT_TYPED_ATTRIBUTE)).toBe(true);
  // The editor comes up.
  doc.querySelector("#root .acpmux-md-root")!.innerHTML = EDITABLE;
  win.dispatchEvent(new win.Event(COMPOSER_READY_EVENT));
  expect(skeletonField(doc)).toBeNull();
  expect(doc.documentElement.hasAttribute(SNAPSHOT_TYPED_ATTRIBUTE)).toBe(false);
  expect(typed).toEqual(["hello"]);
});

test("a second handover while the first waits hands the text over once", () => {
  // The live composer's hole (#50067) and the copy's removal both hand over.
  const { win, doc, copy, typed } = page(PROMPT(EDITABLE), PROMPT(""));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  field.textContent = "hello";
  handOverSkeleton(doc);
  handOverSkeleton(doc);
  doc.querySelector("#root .acpmux-md-root")!.innerHTML = EDITABLE;
  win.dispatchEvent(new win.Event(COMPOSER_READY_EVENT));
  expect(skeletonField(doc)).toBeNull();
  expect(typed).toEqual(["hello"]);
});

test("an empty, unfocused field goes without taking focus", () => {
  const { doc, copy, typed } = page(PROMPT(EDITABLE), '<input id="other">' + PROMPT(EDITABLE));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  doc.getElementById("other")!.focus();
  expect(doc.activeElement).not.toBe(field);
  handOverSkeleton(doc);
  expect(skeletonField(doc)).toBeNull();
  expect(typed).toEqual([]);
  expect(doc.activeElement?.id).toBe("other");
});

// https://github.com/manaflow-ai/cmux/issues/66496: in a Cloud chat the live editor comes seconds after the
// copy goes. The field, empty at the handover, then took the person's typing over the live placeholder, and
// both drew at once (the placeholder's words through the typed ones). The live placeholder hides with each
// word typed while the field waits, through the page's own stylesheet rule, and shows again when it empties.
test("typing while the field waits over the live prompt hides the live placeholder under it", () => {
  const { win, doc, copy, typed } = page(PROMPT(EDITABLE), PROMPT(""));
  const sheet = doc.createElement("style");
  sheet.textContent = fs.readFileSync(path.resolve(import.meta.dir, "../markdownField.css"), "utf8");
  doc.head.appendChild(sheet);
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  handOverSkeleton(doc);
  expect(skeletonField(doc)).toBe(field);
  const livePlaceholder = () => doc.querySelector<HTMLElement>("#root .acpmux-md-placeholder")!;
  const shown = () => win.getComputedStyle(livePlaceholder()).visibility;
  expect(shown()).toBe("visible");
  field.textContent = "hello";
  field.dispatchEvent(new win.Event("input"));
  expect(shown()).toBe("hidden");
  // The live composer drawn again (a remount) is hidden as well: nothing is held on the old element.
  doc.getElementById("root")!.innerHTML = PROMPT("");
  expect(shown()).toBe("hidden");
  field.textContent = "";
  field.dispatchEvent(new win.Event("input"));
  expect(shown()).toBe("visible");
  field.textContent = "hello";
  field.dispatchEvent(new win.Event("input"));
  doc.querySelector("#root .acpmux-md-root")!.innerHTML = EDITABLE;
  win.dispatchEvent(new win.Event(COMPOSER_READY_EVENT));
  expect(skeletonField(doc)).toBeNull();
  expect(shown()).toBe("visible");
  expect(typed).toEqual(["hello"]);
});

test("handOverSkeleton defers handover while IME composition is active until compositionend", async () => {
  const { win, doc, copy, typed } = page(PROMPT(EDITABLE), PROMPT(EDITABLE));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  field.dispatchEvent(new win.Event("compositionstart"));
  field.textContent = "nihon";
  field.dispatchEvent(new win.Event("compositionupdate"));
  handOverSkeleton(doc);
  // Skeleton field must stay mounted while IME is composing.
  expect(skeletonField(doc)).toBe(field);
  expect(typed).toEqual([]);
  // Commit IME text.
  field.textContent = "日本";
  field.dispatchEvent(new win.Event("compositionend"));
  await Promise.resolve();
  expect(skeletonField(doc)).toBeNull();
  expect(typed).toEqual(["日本"]);
});

test("handOverSkeleton preserves exact caret and selection direction into MarkdownField and plain editable", () => {
  const { win, doc, copy } = page(PROMPT(EDITABLE), PROMPT(EDITABLE));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  field.textContent = "abcdef";
  const textNode = field.firstChild!;
  const sel = doc.getSelection()!;
  // Backward selection from offset 5 to offset 2.
  if (typeof sel.setBaseAndExtent === "function") {
    sel.setBaseAndExtent(textNode, 5, textNode, 2);
  } else {
    const range = doc.createRange();
    range.setStart(textNode, 2);
    range.setEnd(textNode, 5);
    sel.removeAllRanges();
    sel.addRange(range);
  }

  const writeCalls: Array<{ value: string; start: number; end: number; direction?: string }> = [];
  const liveField = doc.querySelector<HTMLElement>("#root .acpmux-md-field")!;
  Object.defineProperty(liveField, "acpmuxMarkdownField", {
    value: {
      writeText(value: string, start: number, end: number, direction?: string) {
        writeCalls.push({ value, start, end, direction });
      },
    },
    configurable: true,
  });

  handOverSkeleton(doc);
  expect(skeletonField(doc)).toBeNull();
  expect(writeCalls.length).toBe(1);
  expect(writeCalls[0]!.value).toBe("abcdef");
  expect(writeCalls[0]!.start).toBe(2);
  expect(writeCalls[0]!.end).toBe(5);
  if (typeof sel.setBaseAndExtent === "function") {
    expect(writeCalls[0]!.direction).toBe("backward");
  }
  expect(win.document.activeElement).toBe(doc.querySelector("#root [contenteditable='true']"));
});

test("handOverSkeleton preserves multiline <br> caret offsets into MarkdownField", () => {
  const { win, doc, copy } = page(PROMPT(EDITABLE), PROMPT(EDITABLE));
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  field.innerHTML = "line1<br>line2";
  field.focus();

  const secondLineText = field.lastChild as Text;
  const sel = doc.getSelection()!;
  const range = doc.createRange();
  range.setStart(secondLineText, 3);
  range.setEnd(secondLineText, 3);
  sel.removeAllRanges();
  sel.addRange(range);

  const writes: Array<{ value: string; start: number; end: number; direction?: string }> = [];
  const liveField = doc.querySelector<HTMLElement>("#root .acpmux-md-field")!;
  Object.defineProperty(liveField, "acpmuxMarkdownField", {
    value: {
      writeText(value: string, start: number, end: number, direction?: string) {
        writes.push({ value, start, end, direction });
      },
    },
    configurable: true,
  });

  handOverSkeleton(doc);

  // "line1\nlin|e2" -> offset 5 + 1 ('\n') + 3 = 9.
  expect(writes).toEqual([{ value: "line1\nline2", start: 9, end: 9, direction: "none" }]);
  expect(win.document.activeElement).toBe(doc.querySelector("#root [contenteditable='true']"));
});

// Leo, 2026-12-13: "there's still this blinking placeholder caret when i switch to different chats because the
// text box is in some other position". The field was placed once, from the copy's prompt as it painted; when the
// live composer laid out elsewhere (another height, a strip above it, the pane's own size) the focused field kept
// blinking where the copy's prompt had been until the live editor came.
type Box = { left: number; top: number; width: number; height: number };
function layOut(win: Window & typeof globalThis, doc: Document, copyBox: Box, liveBox: Box) {
  win.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
    const b = doc.getElementById("root")!.contains(this) ? liveBox : copyBox;
    return { ...b, right: b.left + b.width, bottom: b.top + b.height, x: b.left, y: b.top } as DOMRect;
  };
}
const COPY_BOX = { left: 10, top: 500, width: 600, height: 48 };

test("switching chats: the field moves onto the live prompt when the copy goes, wherever it lays out", () => {
  const { win, doc, copy } = page(PROMPT(EDITABLE), PROMPT(""));
  layOut(win, doc, COPY_BOX, { left: 40, top: 320, width: 520, height: 72 });
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  expect(doc.activeElement).toBe(field);
  expect(field.style.top).toBe("500px");
  doc.querySelector("cmux-chat-snapshot")!.remove();
  handOverSkeleton(doc);
  expect(skeletonField(doc)).toBe(field);
  expect([field.style.left, field.style.top, field.style.width, field.style.height]).toEqual([
    "40px",
    "320px",
    "520px",
    "72px",
  ]);
  expect(field.style.caretColor).not.toBe("transparent");
});

test("with no live prompt laid out the caret is hidden, never drawn where the copy's prompt was", () => {
  const { win, doc, copy } = page(PROMPT(EDITABLE), PROMPT(""));
  layOut(win, doc, COPY_BOX, { left: 0, top: 0, width: 0, height: 0 });
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  doc.querySelector("cmux-chat-snapshot")!.remove();
  handOverSkeleton(doc);
  expect(field.style.caretColor).toBe("transparent");
  // The live composer lays out: the caret shows again, on it.
  layOut(win, doc, COPY_BOX, { left: 40, top: 320, width: 520, height: 72 });
  win.dispatchEvent(new win.Event("resize"));
  expect(field.style.top).toBe("320px");
  expect(field.style.caretColor).not.toBe("transparent");
});

test("the field follows the copy's prompt when the pane resizes, and the live prompt after the handover", () => {
  const { win, doc, copy, typed } = page(PROMPT(EDITABLE), PROMPT(""));
  layOut(win, doc, COPY_BOX, { left: 40, top: 320, width: 520, height: 72 });
  const field = drawSkeleton(doc, copy, copyPrompt(copy)!)!;
  layOut(win, doc, { left: 20, top: 120, width: 400, height: 48 }, { left: 40, top: 320, width: 520, height: 72 });
  win.dispatchEvent(new win.Event("resize"));
  expect([field.style.left, field.style.top, field.style.width]).toEqual(["20px", "120px", "400px"]);
  // The composer hole (#50067) hands over with the copy still up: the live composer is what shows.
  handOverSkeleton(doc);
  expect(field.style.top).toBe("320px");
  layOut(win, doc, COPY_BOX, { left: 40, top: 280, width: 520, height: 112 });
  win.dispatchEvent(new win.Event("resize"));
  expect([field.style.top, field.style.height]).toEqual(["280px", "112px"]);
  field.textContent = "hi";
  doc.querySelector("#root .acpmux-md-root")!.innerHTML = EDITABLE;
  win.dispatchEvent(new win.Event(COMPOSER_READY_EVENT));
  expect(skeletonField(doc)).toBeNull();
  expect(typed).toEqual(["hi"]);
  // Gone, it follows nothing.
  layOut(win, doc, COPY_BOX, { left: 1, top: 2, width: 3, height: 4 });
  win.dispatchEvent(new win.Event("resize"));
  expect(field.style.top).toBe("280px");
});
