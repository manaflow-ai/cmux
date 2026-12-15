import { expect, mock, test } from "bun:test";
import { act } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { renderInDom } from "../../../../test/support/factsCard";
import { ComputerUsePreviewCard } from "./ComputerUsePreviewCard";
import {
  computerUsePreviewControls,
  currentComputerUsePreview,
  setComputerUsePreview,
  setComputerUsePreviewControls,
  type ComputerUsePreview,
} from "./computerUsePreview";

const frame = "data:image/jpeg;base64,AA==";
const icon = "data:image/png;base64,AA==";
const running: ComputerUsePreview = { session: "cua_t1", app: "Calculator", done: false, frame };
const markup = (preview: ComputerUsePreview) =>
  renderToStaticMarkup(<ComputerUsePreviewCard preview={preview} onClose={() => undefined} />);
/// The markup with the card's moving, full size and chip on.
const movableMarkup = (preview: ComputerUsePreview) => {
  const previous = computerUsePreviewControls();
  setComputerUsePreviewControls(true);
  try {
    return markup(preview);
  } finally {
    setComputerUsePreviewControls(previous);
  }
};

test("a running card is only the frame, with no live dot and the app's name in its label", () => {
  const html = markup(running);
  // The window alone: no glass card around it.
  expect(html).toMatch(/^<div class="acpmux-cu-preview" data-movable="">/);
  expect(html).not.toContain("ui-glass");
  expect(html).not.toContain("acpmux-cu-preview__title");
  expect(html).not.toContain(">Calculator<");
  expect(html).toContain('aria-label="Calculator, live" aria-expanded="false"');
  expect(html).toMatch(/class="acpmux-cu-preview__frame"><img [^>]*\/><\/span>/);
  expect(html).not.toContain("acpmux-cu-preview__live");
  expect(html).not.toContain("acpmux-cu-preview__badge");
});

test("the close button is there and labelled, with no glass", () => {
  const html = markup(running);
  expect(html).toContain('<button type="button" class="acpmux-cu-preview__close" aria-label="Hide Preview">');
});

test("with no name the label names no app and never says Unknown app", () => {
  const html = markup({ ...running, app: "" });
  expect(html).not.toContain("Unknown app");
  expect(html).toContain('aria-label="Live app preview"');
});

test("done keeps the app's name in its label and drops the live dot", () => {
  const html = markup({ ...running, done: true });
  expect(html).toContain('aria-label="Calculator, done"');
  expect(html).not.toContain("acpmux-cu-preview__live");
  expect(html).not.toContain(">Calculator<");
});

test("done shows the app's icon with the check on its corner", () => {
  const html = markup({ ...running, done: true, icon });
  expect(html).toMatch(
    /class="acpmux-cu-preview__mark" data-icon=""><img src="data:image\/png;base64,AA=="[^>]*\/><span class="acpmux-cu-preview__check">/,
  );
  expect(html).not.toContain("acpmux-cu-preview__live");
});

test("done with no icon shows the check alone", () => {
  const html = markup({ ...running, done: true });
  expect(html).toContain('<span class="acpmux-cu-preview__mark"><span class="acpmux-cu-preview__check">');
});

test("a running card draws the helper's cursor at the window's scale", () => {
  const html = markup({ ...running, pointer: { x: 0.25, y: 0.75, click: 4, windowWidth: 190 } });
  // 19 points of a 190-point window: 10% of the frame, at least 8px.
  expect(html).toContain(
    'class="acpmux-cu-preview__frame" style="--cu-pointer-x:0.25;--cu-pointer-y:0.75;--cu-pointer-width:max(8px, 10.000%)"',
  );
  expect(html).toContain("acpmux-cu-preview__ripple");
  expect(html).toContain('<stop offset="0" stop-color="#62d8fb"></stop>');
});

test("with no window width the cursor keeps a fixed size", () => {
  const html = markup({ ...running, pointer: { x: 0.5, y: 0.5, click: 1 } });
  expect(html).toContain("--cu-pointer-width:12px");
});

test("a card with no cursor draws none", () => {
  const html = markup(running);
  expect(html).not.toContain("acpmux-cu-preview__arrow");
  expect(html).toMatch(/class="acpmux-cu-preview__frame"><img /);
});

test("multiple preview cards in one shared document use distinct cursor gradient ids", () => {
  const withPointer: ComputerUsePreview = {
    ...running,
    pointer: { x: 0.25, y: 0.75, click: 1, windowWidth: 190 },
  };
  const html = renderToStaticMarkup(
    <>
      <ComputerUsePreviewCard preview={{ ...withPointer, session: "cua_a" }} onClose={() => undefined} />
      <ComputerUsePreviewCard preview={{ ...withPointer, session: "cua_b" }} onClose={() => undefined} />
    </>,
  );
  const gradientIds = Array.from(html.matchAll(/<linearGradient id="([^"]+)"/g), (match) => match[1]);
  const fillRefs = Array.from(html.matchAll(/fill="url\(#([^)]+)\)"/g), (match) => match[1]);
  expect(gradientIds.length).toBe(2);
  expect(new Set(gradientIds).size).toBe(2);
  expect(fillRefs).toEqual(gradientIds);
});

test("the person's pointer is a second telepointer labelled You, under the agent's cursor", () => {
  const html = markup({
    ...running,
    pointer: { x: 0.25, y: 0.75, click: 4, windowWidth: 190 },
    telepointers: { person: { x: 0.5, y: 0.2, visible: true, idle: false } },
  });
  expect(html).toContain("--cu-person-x:0.5;--cu-person-y:0.2");
  expect(html).toContain('class="acpmux-cu-preview__person-label">You</span>');
  expect(html.indexOf("acpmux-cu-preview__person")).toBeLessThan(html.indexOf("acpmux-cu-preview__arrow"));
  expect(html).not.toContain("data-outside");
  expect(html).not.toContain("data-idle");
});

test("the person's pointer outside the window hides, and dims once idle", () => {
  const outside = markup({ ...running, telepointers: { person: { x: 1, y: 0.2, visible: false, idle: false } } });
  expect(outside).toMatch(/class="acpmux-cu-preview__person" data-outside=""/);
  const idle = markup({ ...running, telepointers: { person: { x: 0.3, y: 0.2, visible: true, idle: true } } });
  expect(idle).toMatch(/class="acpmux-cu-preview__person" data-idle=""/);
  expect(idle).not.toContain('class="acpmux-cu-preview__arrow"');
});

test("an agent telepointer with no pointer draws the agent's cursor with no click", () => {
  const html = markup({ ...running, telepointers: { agent: { x: 0.4, y: 0.6, visible: true, idle: false } } });
  expect(html).toContain("--cu-pointer-x:0.4;--cu-pointer-y:0.6;--cu-pointer-width:12px");
  expect(html).toContain("acpmux-cu-preview__arrow");
  expect(html).not.toContain("acpmux-cu-preview__ripple");
  const hidden = markup({ ...running, telepointers: { agent: { x: 0.4, y: 0.6, visible: false, idle: false } } });
  expect(hidden).not.toContain("acpmux-cu-preview__arrow");
});

test("a card at its first place sits at the top right, with resize handles and the expand button on its top right", () => {
  const html = movableMarkup({ ...running, place: { x: 1, y: 0, size: "small" } });
  expect(html).toMatch(/^<div class="acpmux-cu-preview" data-movable="">/);
  expect(html).toContain('class="acpmux-cu-preview__full" aria-label="Full Size" aria-pressed="false"');
  expect(html).toContain('class="acpmux-cu-preview__resize" data-resize="se"');
});

test("a moved card draws at its place, as fractions of the pane's room", () => {
  const html = movableMarkup({ ...running, place: { x: 0.25, y: 0.5, size: "small" } });
  expect(html).toMatch(
    /^<div class="acpmux-cu-preview" data-placed="" data-movable="" style="--cu-x:0.25;--cu-y:0.5">/,
  );
});

test("an enlarged card stays a floating card and never takes over the whole pane", () => {
  expect(movableMarkup({ ...running, place: { x: 1, y: 0, size: "large" } })).toContain("data-expanded");
  const full = movableMarkup({ ...running, place: { x: 0.25, y: 0.5, size: "full" } });
  expect(full).toContain("data-expanded");
  expect(full).not.toContain("data-full");
  expect(full).toContain('aria-label="Exit Full Size" aria-pressed="true"');
  expect(full).toContain('aria-expanded="true"');
});

test("a dismissed card draws nothing: no Show Preview chip stays in its place", () => {
  expect(movableMarkup({ ...running, hidden: true, place: { x: 0, y: 1, size: "small" } })).toBe("");
  expect(movableMarkup({ ...running, hidden: true })).toBe("");
});

test("with the Labs controls off the card stays the top right one: no place, no resize handles, no expand button", () => {
  const previous = computerUsePreviewControls();
  setComputerUsePreviewControls(false);
  try {
    const moved = markup({ ...running, place: { x: 0.25, y: 0.5, size: "full" } });
    expect(moved).toMatch(/^<div class="acpmux-cu-preview">/);
    expect(moved).not.toContain("acpmux-cu-preview__full");
    expect(moved).not.toContain("acpmux-cu-preview__resize");
    expect(markup({ ...running, place: { x: 0, y: 1, size: "large" } })).toContain("data-expanded");
    expect(markup({ ...running, hidden: true })).toBe("");
  } finally {
    setComputerUsePreviewControls(previous);
  }
});

test("dragging a resize handle resizes the card manually and keeps host moves bridge-compatible", async () => {
  const preview = { ...running, session: "resize-handle" };
  const onMove = mock();
  const previousControls = computerUsePreviewControls();
  const previousPreview = currentComputerUsePreview();
  const page = await renderInDom(
    <ComputerUsePreviewCard preview={preview} onClose={() => undefined} onMove={onMove} />,
  );
  const previousStyle = Object.getOwnPropertyDescriptor(globalThis, "getComputedStyle");
  try {
    act(() => setComputerUsePreviewControls(true));
    globalThis.getComputedStyle = window.getComputedStyle.bind(window);
    const pane = page.container;
    const card = pane.querySelector<HTMLElement>(".acpmux-cu-preview")!;
    const handle = card.querySelector<HTMLElement>('[data-resize="se"]')!;
    Object.defineProperty(card, "offsetParent", { value: pane });
    pane.getBoundingClientRect = () => new window.DOMRect(0, 0, 800, 600);
    card.getBoundingClientRect = () => new window.DOMRect(100, 80, 200, 120);
    const pointer = (type: string, clientX: number, clientY: number) =>
      handle.dispatchEvent(new window.PointerEvent(type, { bubbles: true, pointerId: 2, clientX, clientY }));
    act(() => {
      pointer("pointerdown", 300, 200);
      pointer("pointermove", 400, 200);
      pointer("pointerup", 400, 200);
    });
    expect(card.hasAttribute("data-resized")).toBe(true);
    expect(card.style.getPropertyValue("--cu-width")).toBe("300px");
    // Host bridge only receives x/y (never unknown keys like width).
    expect(onMove.mock.calls.length).toBe(1);
    expect(Object.keys(onMove.mock.calls[0]![1]).sort()).toEqual(["x", "y"]);
  } finally {
    await page.close();
    if (previousStyle) Object.defineProperty(globalThis, "getComputedStyle", previousStyle);
    else Reflect.deleteProperty(globalThis, "getComputedStyle");
    setComputerUsePreview(previousPreview);
    setComputerUsePreviewControls(previousControls);
  }
});

test("a release before the drag rerenders sends the last pointer position to the host", async () => {
  const preview = { ...running, session: "drag-release" };
  const onMove = mock();
  const previousControls = computerUsePreviewControls();
  const previousPreview = currentComputerUsePreview();
  const page = await renderInDom(
    <ComputerUsePreviewCard preview={preview} onClose={() => undefined} onMove={onMove} />,
  );
  const previousStyle = Object.getOwnPropertyDescriptor(globalThis, "getComputedStyle");
  try {
    act(() => setComputerUsePreviewControls(true));
    globalThis.getComputedStyle = window.getComputedStyle.bind(window);
    const pane = page.container;
    const card = pane.querySelector<HTMLElement>(".acpmux-cu-preview")!;
    const button = card.querySelector<HTMLButtonElement>(".acpmux-cu-preview__open")!;
    Object.defineProperty(card, "offsetParent", { value: pane });
    // After the card, header and margins are taken out, both axes have 400px of travel.
    pane.getBoundingClientRect = () => new window.DOMRect(0, 0, 524, 564);
    card.getBoundingClientRect = () => new window.DOMRect(412, 52, 100, 100);
    const pointer = (type: string, clientX: number, clientY: number) =>
      button.dispatchEvent(new window.PointerEvent(type, { bubbles: true, pointerId: 1, clientX, clientY }));
    act(() => {
      pointer("pointerdown", 450, 80);
      pointer("pointermove", 400, 130);
      pointer("pointermove", 350, 280);
      pointer("pointerup", 350, 280);
    });
    expect(onMove.mock.calls).toEqual([["drag-release", { x: 0.75, y: 0.5 }]]);
  } finally {
    await page.close();
    if (previousStyle) Object.defineProperty(globalThis, "getComputedStyle", previousStyle);
    else Reflect.deleteProperty(globalThis, "getComputedStyle");
    setComputerUsePreview({ ...preview, place: { x: 0.75, y: 0.5, size: "small" } });
    setComputerUsePreview(previousPreview);
    setComputerUsePreviewControls(previousControls);
  }
});
