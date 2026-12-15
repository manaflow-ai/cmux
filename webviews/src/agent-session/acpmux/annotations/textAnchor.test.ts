// Regression tests for selectionCandidate (textAnchor.ts): boundary-overshoot selections such as
// triple-clicking the last paragraph of a reply or dragging from the thread margin still resolve
// to that single reply, while multi-reply and excluded selections stay rejected.
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { selectTripleClickTarget, selectionCandidate } from "./textAnchor";

let dom: JSDOM | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installTranscript(): Document {
  dom = new JSDOM(
    `<!doctype html><html><body>
      <div class="acpmux-scroll">
        <div class="acpmux-spacer">
          <div class="acpmux-thread">
            <article class="acpmux-row acpmux-assistant" data-row-id="reply-1">
              <div class="acpmux-markdown"><p>First reply paragraph.</p><p>Second reply paragraph.</p></div>
            </article>
            <article class="acpmux-row acpmux-assistant" data-row-id="reply-2">
              <div class="acpmux-markdown"><p>Next reply paragraph.</p></div>
            </article>
            <article class="acpmux-row acpmux-user" data-row-id="user-1">
              <div class="acpmux-user-bubble">User prompt words</div>
            </article>
          </div>
        </div>
      </div>
      <div class="acpmux-composer-box"><textarea>Composer draft</textarea></div>
    </body></html>`,
    { url: "http://localhost/" },
  );
  for (const key of ["window", "document", "Node", "NodeFilter", "HTMLElement", "Element", "DOMRect"])
    saved.set(key, scope[key]);
  const Rect =
    dom.window.DOMRect ??
    class DOMRect {
      x: number;
      y: number;
      width: number;
      height: number;
      top: number;
      left: number;
      right: number;
      bottom: number;
      constructor(x = 0, y = 0, width = 0, height = 0) {
        this.x = x;
        this.y = y;
        this.width = width;
        this.height = height;
        this.left = x;
        this.top = y;
        this.right = x + width;
        this.bottom = y + height;
      }
      toJSON() {
        return { x: this.x, y: this.y, width: this.width, height: this.height };
      }
    };
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    Node: dom.window.Node,
    NodeFilter: dom.window.NodeFilter,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    DOMRect: Rect,
  });
  dom.window.Range.prototype.getClientRects = function () {
    return (this.collapsed ? [] : [new Rect(40, 100, 120, 20)]) as unknown as DOMRectList;
  };
  return dom.window.document;
}

afterEach(() => {
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("triple-click overshoot onto offset 0 of next reply resolves to the first reply", () => {
  const doc = installTranscript();
  const p2 = doc.querySelectorAll('[data-row-id="reply-1"] p')[1]!;
  const nextP = doc.querySelector('[data-row-id="reply-2"] p')!;
  const range = doc.createRange();
  range.setStart(p2.firstChild!, 0);
  range.setEnd(nextP.firstChild!, 0);
  const sel = doc.getSelection()!;
  sel.removeAllRanges();
  sel.addRange(range);

  const candidate = selectionCandidate(doc);
  expect(candidate).toBeDefined();
  expect(candidate!.source.messageId).toBe("reply-1");
  expect(candidate!.text).toBe("Second reply paragraph.");
});

test("drag starting in thread margin outside article resolves to the selected reply", () => {
  const doc = installTranscript();
  const thread = doc.querySelector(".acpmux-thread")!;
  const p1 = doc.querySelector('[data-row-id="reply-1"] p')!;
  const range = doc.createRange();
  range.setStart(thread, 0);
  range.setEnd(p1.firstChild!, 11);
  const sel = doc.getSelection()!;
  sel.removeAllRanges();
  sel.addRange(range);

  const candidate = selectionCandidate(doc);
  expect(candidate).toBeDefined();
  expect(candidate!.source.messageId).toBe("reply-1");
  expect(candidate!.text).toBe("First reply");
});

test("selection genuinely spanning two replies stays rejected", () => {
  const doc = installTranscript();
  const p2 = doc.querySelectorAll('[data-row-id="reply-1"] p')[1]!;
  const nextP = doc.querySelector('[data-row-id="reply-2"] p')!;
  const range = doc.createRange();
  range.setStart(p2.firstChild!, 0);
  range.setEnd(nextP.firstChild!, 4);
  const sel = doc.getSelection()!;
  sel.removeAllRanges();
  sel.addRange(range);

  expect(selectionCandidate(doc)).toBeUndefined();
});

test("selection spanning an assistant reply and a user bubble stays rejected", () => {
  const doc = installTranscript();
  const reply2 = doc.querySelector('[data-row-id="reply-2"] p')!;
  const user = doc.querySelector('[data-row-id="user-1"] .acpmux-user-bubble')!;
  const range = doc.createRange();
  range.setStart(reply2.firstChild!, 0);
  range.setEnd(user.firstChild!, 4);
  const sel = doc.getSelection()!;
  sel.removeAllRanges();
  sel.addRange(range);

  expect(selectionCandidate(doc)).toBeUndefined();
});

test("accessibility triple-click creates a paragraph selection when WebKit left it collapsed", () => {
  const doc = installTranscript();
  const paragraph = doc.querySelector('[data-row-id="reply-1"] p')!;
  const selection = doc.getSelection()!;
  selection.removeAllRanges();
  expect(selectTripleClickTarget(doc, paragraph)).toBe(true);
  expect(selection.toString()).toBe("First reply paragraph.");
});
