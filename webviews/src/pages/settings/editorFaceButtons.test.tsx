// A search result's switch and menu faces (editors/EditorFace.tsx) are ui/Button with `bare`: the
// element, classes and attributes of the control they stand for until the row wakes. These read a
// face's button, wake its row, and read the real control's button: the same tag, type, role, classes,
// labels and state, and the same tabindex (Base UI's buttons set tabindex="0", the real ones too).
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderCard, settle } = await import("./testing");
const { SearchResults } = await import("./components/SearchResults");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const result = (key: string) =>
  page!.container.querySelector<HTMLElement>(`[data-search-results] [data-row-key="${key}"]`)!;
const wake = async (row: Element) => {
  await act(async () => {
    // React reads onPointerEnter from `pointerover`.
    row.dispatchEvent(new window.MouseEvent("pointerover", { bubbles: true, relatedTarget: null }));
  });
  await settle();
};
const read = (button: HTMLElement, names: string[]) => ({
  tag: button.tagName,
  attributes: Object.fromEntries(names.map((name) => [name, button.getAttribute(name)])),
});

const TOGGLE = "browser.showAgentCursor";
const MENU = "terminal.cursorStyle";

test("a switch face's button is the real switch's: tag, type, role, class, state, label and tabindex", async () => {
  page = await renderCard(<SearchResults query="cursor" />);
  const names = ["type", "role", "class", "data-size", "aria-checked", "aria-labelledby", "tabindex", "disabled"];
  const face = result(TOGGLE).querySelector<HTMLElement>('[role="switch"][data-face]')!;
  expect(face).not.toBeNull();
  const drawnAsFace = read(face, names);
  const faceState = face.hasAttribute("data-checked") ? "data-checked" : "data-unchecked";
  await wake(result(TOGGLE));
  const control = result(TOGGLE).querySelector<HTMLElement>('[role="switch"]')!;
  expect(control.hasAttribute("data-face")).toBe(false);
  expect(drawnAsFace).toEqual(read(control, names));
  expect(control.hasAttribute(faceState)).toBe(true);
});

test("a menu face's button is the real menu button's: tag, type, classes, popup, label and tabindex", async () => {
  page = await renderCard(<SearchResults query="cursor" />);
  const names = ["type", "class", "aria-haspopup", "aria-expanded", "data-field-trigger", "tabindex", "disabled"];
  const face = result(MENU).querySelector<HTMLElement>("[data-face] .ui-select-button")!;
  expect(face).not.toBeNull();
  const drawnAsFace = read(face, names);
  const faceLabel = face.textContent;
  await wake(result(MENU));
  expect(result(MENU).querySelector("[data-face]")).toBeNull();
  const control = result(MENU).querySelector<HTMLElement>(".ui-select-button")!;
  expect(drawnAsFace).toEqual(read(control, names));
  expect(control.textContent).toBe(faceLabel);
});
