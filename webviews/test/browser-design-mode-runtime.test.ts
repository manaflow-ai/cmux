// The browser's element picker (design mode, Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/
// Resources/BrowserDesignModeRuntime.js), run on a real DOM. David Beyer, 2026-11-20: "I like the way
// Codex does it ... if I wanna do a lot of them, this would be visually messy". A click opens a small
// comment bubble under the element with no buttons; Return adds the pick with its comment and a
// numbered pin, Escape drops it, and only added picks reach the chat. Picking several in a row never
// asks for anything else.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { JSDOM } from "jsdom";

const RUNTIME = join(
  import.meta.dir,
  "../../Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/BrowserDesignModeRuntime.js",
);

type Selection = { selector: string; comment?: string; number?: number; tag_name?: string };
type Snapshot = { selections: Selection[] };
type Api = {
  enable(): Snapshot;
  snapshot(): Snapshot;
  draft(text: string): Snapshot;
  commit(): Snapshot;
  removeSelection(selector: string): Snapshot;
  restoreThread(selector: string, comment: string, value: { state: string; reply?: string } | null): boolean;
};

let dom: JSDOM;
let api: Api;
let posted: Array<{ type: string; snapshot?: Snapshot }>;
let roots: ShadowRoot[];
let under: Element | null;

beforeEach(() => {
  dom = new JSDOM(
    `<!doctype html><body><h1 id="title">Example Domain</h1><p class="lede">Some words</p><a href="#more">More</a></body>`,
    { runScripts: "outside-only", pretendToBeVisual: true },
  );
  // The jsdom window as the runtime sees it: the DOM, WebKit's message handler, and its own API.
  const window = dom.window as unknown as {
    eval(source: string): unknown;
    webkit: unknown;
    __cmuxDesignMode: Api;
    Element: typeof Element;
    document: Document;
  };
  posted = [];
  roots = [];
  under = null;
  window.webkit = { messageHandlers: { cmuxDesignMode: { postMessage: (message: never) => posted.push(message) } } };
  // The runtime's root is closed; the test opens it to reach the bubble the way a person's pointer does.
  const attach = window.Element.prototype.attachShadow;
  window.Element.prototype.attachShadow = function (init: ShadowRootInit) {
    const root = attach.call(this, { ...init, mode: "open" });
    roots.push(root);
    return root;
  };
  window.document.elementFromPoint = () => under;
  window.eval(readFileSync(RUNTIME, "utf8"));
  api = window.__cmuxDesignMode;
  api.enable();
});

afterEach(() => dom.window.close());

const doc = () => dom.window.document;
const root = () => roots[0]!;
const field = () => root().querySelector("textarea") as HTMLTextAreaElement;
const bubble = () => field().closest("[data-cmux-bubble]") as HTMLElement;
const bubbleOpen = () => bubble().hasAttribute("data-open");
const pins = () =>
  Array.from(root().querySelectorAll("[data-cmux-pin]"))
    .filter((pin) => (pin as HTMLElement).style.display !== "none")
    .map((pin) => pin.textContent);
const added = () => api.snapshot().selections.map((selection) => [selection.number, selection.comment]);

function click(selector: string) {
  under = doc().querySelector(selector);
  const init = { bubbles: true, button: 0, clientX: 20, clientY: 20 };
  doc().dispatchEvent(new dom.window.MouseEvent("pointerdown", init));
  doc().dispatchEvent(new dom.window.MouseEvent("pointerup", init));
}

function shiftClick(selector: string) {
  under = doc().querySelector(selector);
  const init = { bubbles: true, button: 0, clientX: 20, clientY: 20, shiftKey: true };
  doc().dispatchEvent(new dom.window.MouseEvent("pointerdown", init));
  doc().dispatchEvent(new dom.window.MouseEvent("pointerup", init));
}

function type(text: string) {
  field().value = text;
  field().dispatchEvent(new dom.window.Event("input", { bubbles: true, composed: true }));
}

function key(name: string, extra: KeyboardEventInit = {}) {
  const event = new dom.window.KeyboardEvent("keydown", {
    key: name,
    bubbles: true,
    composed: true,
    cancelable: true,
    ...extra,
  });
  field().dispatchEvent(event);
  return event;
}

test("a click opens the comment bubble under the element, focused, as a new pick; the chat gets nothing yet", () => {
  click("h1");
  expect(bubbleOpen()).toBe(true);
  expect(root().activeElement).toBe(field());
  // The chat's editor for a new annotation: its round Add button, and no Delete, Cancel or Save.
  expect(bubble().getAttribute("data-mode")).toBe("create");
  expect(bubble().querySelector(".submit")).not.toBeNull();
  expect(api.snapshot().selections).toEqual([]);
  // Nothing the chat was sent holds the new pick either: it joins the chat on Return.
  expect(posted.flatMap((message) => message.snapshot?.selections ?? [])).toEqual([]);
  // The pick's pin already shows the number it will take.
  expect(pins()).toEqual(["1"]);
});

test("Return adds the pick with its comment and number; the chat gets one snapshot with it", () => {
  click("h1");
  type("Make this larger");
  const event = key("Enter");
  expect(event.defaultPrevented).toBe(true);
  expect(bubbleOpen()).toBe(false);
  expect(added()).toEqual([[1, "Make this larger"]]);
  const last = posted.filter((message) => message.type === "snapshot").at(-1);
  expect(last?.snapshot?.selections.map((selection) => selection.comment)).toEqual(["Make this larger"]);
  expect(pins()).toEqual(["1"]);
});

test("several picks in a row: each gets the next number, and none asks for anything else", () => {
  click("h1");
  type("Bigger");
  key("Enter");
  click("p");
  type("Darker text");
  key("Enter");
  click("a");
  type("Make it a button");
  key("Enter");
  expect(added()).toEqual([
    [1, "Bigger"],
    [2, "Darker text"],
    [3, "Make it a button"],
  ]);
  expect(pins()).toEqual(["1", "2", "3"]);
});

test("Shift-Return is a new line, and a composing key never adds", () => {
  click("h1");
  type("Line one");
  expect(key("Enter", { shiftKey: true }).defaultPrevented).toBe(false);
  key("Enter", { isComposing: true });
  expect(bubbleOpen()).toBe(true);
  expect(added()).toEqual([]);
});

test("Escape drops a new pick; clicking away drops an empty one and keeps a typed one", () => {
  click("h1");
  type("Never mind");
  key("Escape");
  expect(bubbleOpen()).toBe(false);
  expect(added()).toEqual([]);
  expect(pins()).toEqual([]);
  click("p");
  click("a");
  expect(added()).toEqual([]);
  type("Typed, then clicked away");
  click("h1");
  expect(added()).toEqual([[1, "Typed, then clicked away"]]);
  expect(bubbleOpen()).toBe(true);
});

test("Return on an empty comment adds the pick without one", () => {
  click("p");
  key("Enter");
  expect(added()).toEqual([[1, ""]]);
});

test("Shift-click selects several elements with no comment; the last one's bubble takes one; Shift-click on a pick takes it out", () => {
  click("h1");
  shiftClick("p");
  // The open bubble's new pick stays with no comment; the Shift-clicked one is added at once.
  expect(added()).toEqual([
    [1, ""],
    [2, ""],
  ]);
  expect(bubbleOpen()).toBe(true);
  expect(bubble().getAttribute("data-mode")).toBe("edit");
  type("Same color as the title");
  key("Enter");
  shiftClick("a");
  expect(added()).toEqual([
    [1, ""],
    [2, "Same color as the title"],
    [3, ""],
  ]);
  // A plain click away keeps the Shift-clicked pick, also with no comment.
  click("h1");
  key("Escape");
  expect(added().length).toBe(3);
  shiftClick("p");
  expect(added()).toEqual([
    [1, ""],
    [2, ""],
  ]);
  expect(pins()).toEqual(["1", "2"]);
  // A Shift-click on the open bubble's own new pick drops it, its typing too: nothing reaches the chat.
  click("p");
  type("Never mind");
  const before = posted.length;
  shiftClick("p");
  expect(added().length).toBe(2);
  expect(bubbleOpen()).toBe(false);
  expect(
    posted.slice(before).some((message) => message.snapshot?.selections.some((item) => item.comment === "Never mind")),
  ).toBe(false);
});

test("the dock stays on the screen through a pinch zoom: its layer covers the visual viewport at its scale undone", () => {
  const window = dom.window as unknown as {
    visualViewport: unknown;
    eval(source: string): unknown;
    __cmuxDesignMode: Api;
  };
  const viewport = Object.assign(new dom.window.EventTarget(), {
    scale: 2,
    offsetLeft: 100,
    offsetTop: 50,
    width: 400,
    height: 300,
  });
  (api as unknown as { destroy(): void }).destroy();
  window.visualViewport = viewport;
  window.eval(readFileSync(RUNTIME, "utf8"));
  window.__cmuxDesignMode.enable();
  const layer = roots.at(-1)!.querySelector(".screen") as HTMLElement;
  expect(layer.querySelector(".dock")).not.toBeNull();
  expect([layer.style.left, layer.style.top, layer.style.width, layer.style.height, layer.style.transform]).toEqual([
    "100px",
    "50px",
    "800px",
    "600px",
    "scale(0.5)",
  ]);
  Object.assign(viewport, { scale: 1, offsetLeft: 0, offsetTop: 0, width: 800, height: 600 });
  viewport.dispatchEvent(new dom.window.Event("resize"));
  expect([layer.style.left, layer.style.top, layer.style.transform]).toEqual(["0px", "0px", "scale(1)"]);
});

test("clicking a pick again edits its comment; emptying it and pressing Delete removes it and renumbers", () => {
  click("h1");
  type("First");
  key("Enter");
  click("p");
  type("Second");
  key("Enter");
  click("h1");
  expect(bubbleOpen()).toBe(true);
  expect(field().value).toBe("First");
  type("First, edited");
  key("Enter");
  expect(added()).toEqual([
    [1, "First, edited"],
    [2, "Second"],
  ]);
  click("h1");
  type("");
  key("Backspace");
  expect(added()).toEqual([[1, "Second"]]);
  expect(pins()).toEqual(["1"]);
});

test("keys typed in the bubble never reach the page", () => {
  let seen = 0;
  doc().body.addEventListener("keydown", () => (seen += 1));
  doc().addEventListener("keydown", () => (seen += 1));
  click("h1");
  key("a");
  key("Enter");
  expect(seen).toBe(0);
});

test("Escape with no bubble open asks to leave design mode and keeps the picks", () => {
  click("h1");
  type("Keep me");
  key("Enter");
  doc().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  expect(posted.some((message) => message.type === "exit_requested")).toBe(true);
  expect(added()).toEqual([[1, "Keep me"]]);
});

test("the chat taking a pick out removes its pin and renumbers the rest", () => {
  click("h1");
  type("One");
  key("Enter");
  click("p");
  type("Two");
  key("Enter");
  const [first] = api.snapshot().selections;
  api.removeSelection(first!.selector);
  expect(added()).toEqual([[1, "Two"]]);
  expect(pins()).toEqual(["1"]);
});

test("automation fills and adds the open bubble through the same path", () => {
  click("a");
  api.draft("From the tour");
  api.commit();
  expect(added()).toEqual([[1, "From the tour"]]);
});

// A kept comment thread comes back on its element when design mode turns on again (the browser
// selector anchor, cmuxterm-hq goals/all-surface-comments-round-trip.md): an added pick with its
// comment and pin, its thread card showing the agent's reply, and the chat's tracker hears it.
test("a kept thread is put back on its element by selector, with its comment, pin and reply", () => {
  click("p");
  type("Tighten this");
  key("Enter");
  const [picked] = api.snapshot().selections;
  api.removeSelection(picked!.selector);
  expect(added()).toEqual([]);
  posted.length = 0;
  expect(api.restoreThread(picked!.selector, "Tighten this", { state: "answered", reply: "Done in 3f2c" })).toBe(true);
  expect(added()).toEqual([[1, "Tighten this"]]);
  expect(pins()).toEqual(["1"]);
  expect(
    posted
      .filter((message) => message.type === "snapshot")
      .at(-1)
      ?.snapshot?.selections.map((s) => s.selector),
  ).toEqual([picked!.selector]);
  const card = root().querySelector("[data-cmux-thread]") as HTMLElement;
  expect(card.getAttribute("data-state")).toBe("answered");
  expect(card.textContent).toContain("Done in 3f2c");
  // Restoring it again changes nothing: still one pick.
  expect(api.restoreThread(picked!.selector, "Tighten this", { state: "answered", reply: "Done in 3f2c" })).toBe(true);
  expect(added()).toEqual([[1, "Tighten this"]]);
});

test("a kept thread whose element is gone is not put back", () => {
  expect(api.restoreThread("#no-such-element", "Gone", { state: "sent" })).toBe(false);
  expect(api.restoreThread("::not a selector", "Bad", { state: "sent" })).toBe(false);
  expect(added()).toEqual([]);
});

// Annotate Page as one tool (Lucas, 2026-12-04: "we should either have design mode or react grab ...
// combine the both", then "absolutely the icon dock one"): a dock with Select, Region, Draw and Erase,
// the hover on the deepest element ("including children elements, not just parent element"), ↑ and
// ↓ to walk it, react-grab's right-click menu, and React component names from the page world's probe.

type Rect = { left: number; top: number; right: number; bottom: number; width: number; height: number };
const rect = (left: number, top: number, width: number, height: number): Rect => ({
  left,
  top,
  width,
  height,
  right: left + width,
  bottom: top + height,
});

/** Lays `element` out at `box` for the runtime's hit tests (jsdom has no layout). */
function layout(element: Element, box: Rect) {
  const list = Object.assign([box], { item: (index: number) => [box][index] ?? null });
  (element as unknown as { getClientRects(): unknown }).getClientRects = () => list;
  (element as unknown as { getBoundingClientRect(): unknown }).getBoundingClientRect = () => ({
    ...box,
    x: box.left,
    y: box.top,
  });
}

/** The page's hit test at any point: `elements`, topmost first (as `document.elementsFromPoint`). */
function stack(...elements: Element[]) {
  (doc() as unknown as { elementsFromPoint(): Element[] }).elementsFromPoint = () => [
    ...elements,
    doc().body,
    doc().documentElement,
  ];
}

const move = (x = 20, y = 20) =>
  doc().dispatchEvent(new dom.window.MouseEvent("pointermove", { bubbles: true, clientX: x, clientY: y }));
const hovered = () =>
  (api as unknown as { composerState(): { hovered_selector: string | null } }).composerState().hovered_selector;
const pageKey = (name: string, extra: KeyboardEventInit = {}) => {
  const event = new dom.window.KeyboardEvent("keydown", { key: name, bubbles: true, cancelable: true, ...extra });
  doc().body.dispatchEvent(event);
  return event;
};
const dock = () => root().querySelector(".dock") as HTMLElement;
const pressedMode = () =>
  Array.from(dock().querySelectorAll("button[aria-pressed]")).findIndex(
    (button) => button.getAttribute("aria-pressed") === "true",
  );
// The count in words ("1 annotation", as the markdown viewer's dock); its number.
const countText = () => dock().querySelector(".count")!.textContent;
const count = () => countText()?.match(/\d+/)?.[0];
const menu = () => root().querySelector(".menu") as HTMLElement;
const menuOpen = () => menu().style.display !== "none" && menu().hasAttribute("data-open");

function setPage(html: string) {
  doc().body.insertAdjacentHTML("beforeend", html);
}

test("the hover reaches a child the page's hit test skips, and passes a transparent layer on", () => {
  setPage(`<button id="go"><span class="label" style="pointer-events: none">Go</span></button><div id="layer"></div>`);
  const button = doc().querySelector("#go")!;
  const label = doc().querySelector(".label")!;
  layout(button, rect(0, 0, 100, 40));
  layout(label, rect(10, 10, 40, 20));
  stack(button);
  move();
  expect(hovered()).toBe("span.label");
  // An empty layer on top draws nothing: the element under it gets the hover.
  stack(doc().querySelector("#layer")!, doc().querySelector("h1")!);
  move(30, 30);
  expect(hovered()).toBe("#title");
});

test("↑ outlines the parent and ↓ comes back; a click then picks the walked-up element", () => {
  setPage(`<section id="card"><p id="price">Billed <b id="amount">$9</b></p></section>`);
  const amount = doc().querySelector("#amount")!;
  layout(amount, rect(0, 0, 30, 20));
  stack(amount);
  move();
  expect(hovered()).toBe("#amount");
  expect(pageKey("ArrowUp").defaultPrevented).toBe(true);
  expect(hovered()).toBe("#price");
  pageKey("ArrowUp");
  expect(hovered()).toBe("#card");
  pageKey("ArrowDown");
  expect(hovered()).toBe("#price");
  // Moving inside the first element keeps the walked-up one.
  move(22, 22);
  expect(hovered()).toBe("#price");
  under = amount;
  const init = { bubbles: true, button: 0, clientX: 22, clientY: 22 };
  doc().dispatchEvent(new dom.window.MouseEvent("pointerdown", init));
  doc().dispatchEvent(new dom.window.MouseEvent("pointerup", init));
  type("Bigger");
  key("Enter");
  expect(api.snapshot().selections.map((selection) => selection.selector)).toEqual(["#price"]);
});

test("the dock: V, R, D and E pick the mode, its buttons too, it counts the chat's picks, and Done leaves", () => {
  // The handle, the four modes, Send and its caret, Done.
  expect(dock().querySelectorAll("button").length).toBe(8);
  expect(pressedMode()).toBe(0);
  pageKey("r");
  expect(pressedMode()).toBe(1);
  pageKey("d");
  expect(pressedMode()).toBe(2);
  pageKey("e");
  expect(pressedMode()).toBe(3);
  // A page field with focus keeps its typing.
  setPage(`<input id="name">`);
  (doc().querySelector("#name") as HTMLInputElement).focus();
  expect(pageKey("v").defaultPrevented).toBe(false);
  expect(pressedMode()).toBe(3);
  (doc().querySelector("#name") as HTMLInputElement).blur();
  pageKey("v");
  expect(pressedMode()).toBe(0);
  // A click on the dock is the dock's (its rect holds the pointer).
  layout(dock(), rect(0, 0, 400, 400));
  const region = dock().querySelectorAll("button[aria-pressed]")[1]!;
  region.dispatchEvent(
    new dom.window.MouseEvent("click", { bubbles: true, composed: true, button: 0, clientX: 10, clientY: 10 }),
  );
  expect(pressedMode()).toBe(1);
  layout(dock(), rect(0, 0, 0, 0));
  pageKey("v");
  expect(count()).toBe("0");
  click("h1");
  type("Bigger");
  key("Enter");
  expect(count()).toBe("1");
  expect(countText()).toBe("1 annotation");
  layout(dock(), rect(0, 0, 400, 400));
  const done = Array.from(dock().querySelectorAll("button")).at(-1)!;
  done.dispatchEvent(
    new dom.window.MouseEvent("click", { bubbles: true, composed: true, button: 0, clientX: 10, clientY: 10 }),
  );
  expect(posted.some((message) => message.type === "exit_requested")).toBe(true);
});

test("right click opens react-grab's menu for the element; Comment opens its bubble, Escape only closes the menu", () => {
  under = doc().querySelector("h1");
  const event = new dom.window.MouseEvent("contextmenu", {
    bubbles: true,
    cancelable: true,
    button: 2,
    clientX: 20,
    clientY: 20,
  });
  doc().dispatchEvent(event);
  expect(event.defaultPrevented).toBe(true);
  expect(menuOpen()).toBe(true);
  expect(Array.from(menu().querySelectorAll("button")).map((button) => button.firstChild!.textContent)).toEqual([
    "Comment",
    "Copy",
    "Copy HTML",
    "Copy Selector",
    "Select Parent",
  ]);
  pageKey("Escape");
  expect(menuOpen()).toBe(false);
  expect(posted.some((message) => message.type === "exit_requested")).toBe(false);
  doc().dispatchEvent(
    new dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, button: 2, clientX: 20, clientY: 20 }),
  );
  layout(menu(), rect(0, 0, 400, 400));
  menu()
    .querySelector("button")!
    .dispatchEvent(
      new dom.window.MouseEvent("click", { bubbles: true, composed: true, button: 0, clientX: 10, clientY: 10 }),
    );
  expect(menuOpen()).toBe(false);
  expect(bubbleOpen()).toBe(true);
});

test("Region drags a box to the chat as a region; Erase takes it away", () => {
  pageKey("r");
  const at = (type: string, x: number, y: number) =>
    doc().dispatchEvent(new dom.window.MouseEvent(type, { bubbles: true, button: 0, clientX: x, clientY: y }));
  at("pointerdown", 10, 10);
  at("pointermove", 60, 50);
  at("pointerup", 120, 90);
  const request = posted.find((message) => message.type === "annotation_capture_requested") as unknown as {
    request: {
      id: string;
      stroke_bounds: { x: number; y: number; width: number; height: number };
      scroll_x: number;
      scroll_y: number;
      viewport: { width: number; height: number };
    };
  };
  expect(request.request.stroke_bounds).toEqual({ x: 10, y: 10, width: 110, height: 80 });
  const { id, stroke_bounds: b, scroll_x, scroll_y, viewport } = request.request;
  (api as unknown as { completeAnnotationCapture(...values: unknown[]): unknown }).completeAnnotationCapture(
    id,
    b.x,
    b.y,
    b.width,
    b.height,
    scroll_x,
    scroll_y,
    viewport.width,
    viewport.height,
  );
  // The region waits for its comment in the same bubble as a pick; the chat gets it on Return.
  expect(bubbleOpen()).toBe(true);
  expect(root().activeElement).toBe(field());
  expect(api.snapshot().selections.length).toBe(0);
  type("Tighten this block");
  key("Enter");
  expect(bubbleOpen()).toBe(false);
  expect(added()).toEqual([[1, "Tighten this block"]]);
  expect(count()).toBe("1");
  // The mode stays Region for the next box.
  expect(pressedMode()).toBe(1);
  pageKey("e");
  at("pointerdown", 50, 50);
  expect(api.snapshot().selections.length).toBe(0);
  expect(count()).toBe("0");
});

test("a Region box holds the elements it shows whole, by their text, and sends their selectors with the region", () => {
  // Full-width rows of short text: the box is drawn around the text, not the rows' boxes.
  setPage(`<ul id="list"><li><b>Vertical tabs</b></li><li><b>Split panes</b></li></ul><p id="away">Away</p>`);
  const list = doc().getElementById("list")!;
  const [first, second] = Array.from(list.children);
  layout(list, rect(0, 100, 800, 60));
  layout(first, rect(0, 100, 800, 30));
  layout(second, rect(0, 130, 800, 30));
  layout(first.firstElementChild!, rect(20, 105, 120, 20));
  layout(second.firstElementChild!, rect(20, 135, 100, 20));
  layout(doc().getElementById("away")!, rect(0, 300, 800, 30));
  pageKey("r");
  const at = (type: string, x: number, y: number) =>
    doc().dispatchEvent(new dom.window.MouseEvent(type, { bubbles: true, button: 0, clientX: x, clientY: y }));
  at("pointerdown", 10, 95);
  at("pointermove", 200, 170);
  at("pointerup", 200, 170);
  const request = posted.find((message) => message.type === "annotation_capture_requested") as unknown as {
    request: {
      id: string;
      stroke_bounds: { x: number; y: number; width: number; height: number };
      scroll_x: number;
      scroll_y: number;
      viewport: { width: number; height: number };
    };
  };
  const { id, stroke_bounds: b, scroll_x, scroll_y, viewport } = request.request;
  (api as unknown as { completeAnnotationCapture(...values: unknown[]): unknown }).completeAnnotationCapture(
    id,
    b.x,
    b.y,
    b.width,
    b.height,
    scroll_x,
    scroll_y,
    viewport.width,
    viewport.height,
  );
  // The bubble names what the box holds.
  expect(bubble().textContent).toContain("ul#list");
  key("Enter");
  const selection = api.snapshot().selections[0] as unknown as { selectors: string[]; text_content?: string };
  expect(selection.selectors[0]).toBe(`@annotation(${id})`);
  // The list is the outermost element held whole; the paragraph outside the box is not.
  expect(selection.selectors.slice(1)).toEqual([expect.stringContaining("list")]);
  expect(selection.text_content).toContain("Split panes");
  expect(selection.text_content).not.toContain("Away");
});

test("Escape on a new region's bubble drops the region; nothing reaches the chat", () => {
  pageKey("r");
  const at = (type: string, x: number, y: number) =>
    doc().dispatchEvent(new dom.window.MouseEvent(type, { bubbles: true, button: 0, clientX: x, clientY: y }));
  at("pointerdown", 10, 10);
  at("pointermove", 60, 50);
  at("pointerup", 120, 90);
  const request = posted.find((message) => message.type === "annotation_capture_requested") as unknown as {
    request: {
      id: string;
      stroke_bounds: { x: number; y: number; width: number; height: number };
      scroll_x: number;
      scroll_y: number;
      viewport: { width: number; height: number };
    };
  };
  const { id, stroke_bounds: b, scroll_x, scroll_y, viewport } = request.request;
  (api as unknown as { completeAnnotationCapture(...values: unknown[]): unknown }).completeAnnotationCapture(
    id,
    b.x,
    b.y,
    b.width,
    b.height,
    scroll_x,
    scroll_y,
    viewport.width,
    viewport.height,
  );
  expect(bubbleOpen()).toBe(true);
  key("Escape");
  expect(bubbleOpen()).toBe(false);
  expect(api.snapshot().selections.length).toBe(0);
  expect(count()).toBe("0");
});

// Lucas, 2026-12-05: "when scrolling down after having a region selected, it brings the region
// selected with your scroll". Red at base: a page that scrolls in an inner pane left the window's
// scroll at 0, so the region kept its viewport place.
test("a region on a page that scrolls in an inner pane moves with that pane", () => {
  setPage(`<main id="pane" style="overflow-y: auto"><p>Open source</p></main>`);
  const pane = doc().getElementById("pane")!;
  let scrollTop = 0;
  Object.defineProperty(pane, "scrollHeight", { value: 2000 });
  Object.defineProperty(pane, "clientHeight", { value: 600 });
  Object.defineProperty(pane, "scrollTop", { get: () => scrollTop });
  stack(pane);
  pageKey("r");
  const at = (type: string, x: number, y: number) =>
    doc().dispatchEvent(new dom.window.MouseEvent(type, { bubbles: true, button: 0, clientX: x, clientY: y }));
  at("pointerdown", 10, 10);
  at("pointermove", 60, 50);
  at("pointerup", 120, 90);
  const request = posted.find((message) => message.type === "annotation_capture_requested") as unknown as {
    request: {
      id: string;
      stroke_bounds: { x: number; y: number; width: number; height: number };
      scroll_x: number;
      scroll_y: number;
      viewport: { width: number; height: number };
    };
  };
  const { id, stroke_bounds: b, scroll_x, scroll_y, viewport } = request.request;
  (api as unknown as { completeAnnotationCapture(...values: unknown[]): unknown }).completeAnnotationCapture(
    id,
    b.x,
    b.y,
    b.width,
    b.height,
    scroll_x,
    scroll_y,
    viewport.width,
    viewport.height,
  );
  key("Enter");
  const bounds = () => (api.snapshot().selections[0] as unknown as { bounds: { x: number; y: number } }).bounds;
  expect(bounds()).toMatchObject({ x: 10, y: 10 });
  scrollTop = 300;
  expect(bounds()).toMatchObject({ x: 10, y: -290 });
});

test("the page world's probe names the element's React components, bounded", () => {
  dom.window.addEventListener(
    "cmux-annotate-probe",
    (event) =>
      (event.target as Element).setAttribute(
        "data-cmux-annotate",
        JSON.stringify({ components: ["PlanCard", "App", 7, "x".repeat(300)], file: "src/PlanCard.tsx", line: 12 }),
      ),
    true,
  );
  click("p");
  type("Shorter");
  key("Enter");
  const selection = api.snapshot().selections[0] as Selection & {
    react_components?: string[];
    source_location?: { file: string; line: number } | null;
  };
  expect(selection.react_components?.slice(0, 2)).toEqual(["PlanCard", "App"]);
  expect(selection.react_components?.[2]?.length).toBe(160);
  expect(selection.source_location).toMatchObject({ file: "src/PlanCard.tsx", line: 12 });
  expect(doc().querySelector("p")!.hasAttribute("data-cmux-annotate")).toBe(false);
});

// Send (Lucas, 2026-12-06: "a send button, which is Cmd Enter as a shortcut to send, and ... a caret
// which allows us to decide where to send it to (which pane)"). Picks wait on the page; Send asks the
// app to deliver them all to one target, and they leave only when the app says they went.
type SendApi = Api & {
  setSendTargets(value: unknown): number;
  sendFinished(ok: boolean, selectors?: string[]): Snapshot;
};
const sendApi = () => api as unknown as SendApi;
const targets = {
  targets: [
    { id: "chat:a", kind: "chat", name: "fix region scroll" },
    { id: "terminal:b", kind: "terminal", name: "zsh", detail: "Terminal" },
    { id: "chief", kind: "chief", name: "Chief" },
  ],
  default: "chat:a",
};
const sendButton = () => dock().querySelector(".send") as HTMLButtonElement;
const caretButton = () => dock().querySelector(".caret") as HTMLButtonElement;
const targetMenu = () => root().querySelector(".targets") as HTMLElement;
const sends = () =>
  posted.filter((message) => message.type === "send_all") as unknown as Array<{ target: string | null }>;
/** A click on cmux's own controls: the dock's and the menu's rects hold the pointer while it lands. */
function press(button: HTMLElement) {
  layout(dock(), rect(0, 0, 400, 400));
  layout(targetMenu(), rect(0, 0, 400, 400));
  button.dispatchEvent(
    new dom.window.MouseEvent("click", { bubbles: true, composed: true, button: 0, clientX: 10, clientY: 10 }),
  );
  layout(dock(), rect(0, 0, 0, 0));
  layout(targetMenu(), rect(0, 0, 0, 0));
}

test("Send with no pane picked leaves the target to the app; the picks stay until the app says they went", () => {
  sendApi().setSendTargets(targets);
  expect(sendButton().getAttribute("aria-label")).toBe("Send to fix region scroll");
  // Nothing to send: Send does nothing.
  press(sendButton());
  expect(sends()).toEqual([]);
  click("h1");
  type("Bigger");
  key("Enter");
  click("p.lede");
  key("Enter");
  press(sendButton());
  // No pane picked: the app's default takes them (a picked pane is named, and refused when gone).
  expect(sends()).toEqual([expect.objectContaining({ target: null })]);
  expect(api.snapshot().selections.length).toBe(2);
  sendApi().sendFinished(false);
  expect(api.snapshot().selections.length).toBe(2);
  sendApi().sendFinished(true);
  expect(api.snapshot().selections.length).toBe(0);
  expect(count()).toBe("0");
});

test("only the picks the app sent leave the page: one added while the send ran stays", () => {
  sendApi().setSendTargets(targets);
  click("h1");
  type("Bigger");
  key("Enter");
  press(sendButton());
  const sent = api.snapshot().selections.map((selection) => selection.selector);
  // A pick added while the app delivers the first.
  click("p.lede");
  key("Enter");
  expect(api.snapshot().selections.length).toBe(2);
  sendApi().sendFinished(true, sent);
  expect(api.snapshot().selections.map((selection) => selection.selector)).not.toEqual(expect.arrayContaining(sent));
  expect(api.snapshot().selections.length).toBe(1);
  expect(count()).toBe("1");
});

test("a page's own Command-Return never sends: only a real key or the button does", () => {
  sendApi().setSendTargets(targets);
  click("h1");
  type("Bigger");
  key("Enter", { metaKey: true });
  // The key event is the test's (untrusted): it keeps the comment, as Return does, and sends nothing.
  expect(api.snapshot().selections.map((selection) => selection.comment)).toEqual(["Bigger"]);
  pageKey("Enter", { metaKey: true });
  expect(sends()).toEqual([]);
  press(sendButton());
  expect(sends().length).toBe(1);
});

test("the caret's menu lists the targets by name, checks the current one at the right, and the pick sticks", () => {
  // The pointer coming to the dock asks for the list; the menu opens on what is there, never refetching
  // under the pointer.
  dock().dispatchEvent(new (dock().ownerDocument.defaultView!.Event)("pointerenter"));
  expect(posted.some((message) => message.type === "send_targets_requested")).toBe(true);
  sendApi().setSendTargets(targets);
  press(caretButton());
  const rows = Array.from(targetMenu().querySelectorAll("button"));
  expect(rows.map((row) => row.querySelector(".name")!.textContent)).toEqual(["fix region scroll", "zsh", "Chief"]);
  // Lucas, 2026-12-06: icon, name, then the check; no subtitle or number on the right.
  expect(Array.from(rows[0]!.children).map((part) => part.className)).toEqual(["ico", "name", "check"]);
  expect(rows[0]!.querySelector(".check svg")).not.toBeNull();
  expect(rows[1]!.querySelector(".check svg")).toBeNull();
  expect(rows[0]!.getAttribute("aria-checked")).toBe("true");
  // One list, as the markdown viewer's menu: no line before Chief.
  expect(targetMenu().querySelectorAll("hr").length).toBe(0);
  // A page's own keys pick nothing; a click on a row does.
  pageKey("2");
  expect(targetMenu().style.display).toBe("block");
  press(rows[1]!);
  expect(targetMenu().style.display).toBe("none");
  expect(sendButton().getAttribute("aria-label")).toBe("Send to zsh");
  click("h1");
  key("Enter");
  press(sendButton());
  expect(sends().at(-1)).toEqual(expect.objectContaining({ target: "terminal:b" }));
  // A list without it falls back to the default.
  sendApi().setSendTargets({ ...targets, targets: [targets.targets[0], targets.targets[2]] });
  expect(sendButton().getAttribute("aria-label")).toBe("Send to fix region scroll");
});
