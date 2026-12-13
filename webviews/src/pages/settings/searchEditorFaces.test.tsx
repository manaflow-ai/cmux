// Settings search results draw a switch or menu row's control as its face (editors/EditorFace.tsx)
// until the person reaches for the row: Base UI's switch and menu were a third of a one-letter
// key's work (Lawrence 2026-12-02, "search in settings feels laggy"). The pointer entering the row,
// or the keyboard's focus going into it, draws the real editor (which then takes that focus); a
// press or any other activation of a face acts as the control.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, ops, renderPage, settle } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const field = () => page!.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
const result = (key: string) =>
  page!.container.querySelector<HTMLElement>(`[data-search-results] [data-row-key="${key}"]`)!;
const enter = async (row: Element) => {
  await act(async () => {
    // React reads onPointerEnter from `pointerover`.
    row.dispatchEvent(new window.MouseEvent("pointerover", { bubbles: true, relatedTarget: null }));
  });
  await settle();
};

const TOGGLE = "browser.showAgentCursor";
const MENU = "editor.cursorStyle";

test("a search result's switch and menu are faces until the pointer enters the row", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "cursor");
  const toggle = result(TOGGLE);
  const menu = result(MENU);
  expect(toggle).not.toBeNull();
  expect(menu).not.toBeNull();
  // The faces: the switch's and the menu button's look, named as the controls are.
  const face = toggle.querySelector<HTMLElement>('[role="switch"][data-face]')!;
  expect(face).not.toBeNull();
  expect(face.getAttribute("aria-checked")).toBe("true");
  expect(face.getAttribute("aria-labelledby")).toBe(toggle.querySelector(".row-title")!.id);
  const button = menu.querySelector<HTMLElement>("[data-face] .ui-select-button")!;
  expect(button.querySelector(".ui-select-value")?.textContent).not.toBe("");
  expect(menu.querySelector<HTMLSelectElement>("select.ui-select-native")?.value).toBe("line");
  // The pointer entering a row draws its real editor; the other row keeps its face.
  await enter(toggle);
  expect(toggle.querySelector("[data-face]")).toBeNull();
  expect(toggle.querySelector('[role="switch"]')).not.toBeNull();
  expect(menu.querySelector("[data-face]")).not.toBeNull();
});

test("a focused search result draws its real editor", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "cursor");
  const menu = result(MENU);
  await act(async () => menu.focus());
  await settle();
  expect(menu.querySelector("[data-face]")).toBeNull();
  expect(menu.querySelector(".ui-select-button")).not.toBeNull();
});

test("a face the keyboard focuses hands the focus to its real control", async () => {
  // Review, 2026-12-03: the face left as the focus reached it, and the focus fell to the page.
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "cursor");
  await act(async () => result(TOGGLE).querySelector<HTMLElement>('[role="switch"][data-face]')!.focus());
  await settle();
  const control = result(TOGGLE).querySelector<HTMLElement>('[role="switch"]')!;
  expect(control.hasAttribute("data-face")).toBe(false);
  expect(document.activeElement).toBe(control);
});

test("a press on a face keeps the face until its click lands", async () => {
  // A press focuses the face before its click: drawing the real switch then would take the click.
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "cursor");
  const face = result(TOGGLE).querySelector<HTMLElement>('[role="switch"][data-face]')!;
  await act(async () => {
    face.dispatchEvent(new window.MouseEvent("pointerdown", { bubbles: true }));
    face.focus();
  });
  await settle();
  expect(face.isConnected).toBe(true);
  await act(async () => face.dispatchEvent(new window.MouseEvent("pointerup", { bubbles: true })));
  await click(face);
  expect(ops(page.provider, "cmux.settings.set")).toContainEqual(
    expect.objectContaining({ key: TOGGLE, value: false }),
  );
});

test("a switch face activated without the pointer turns the setting over", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "cursor");
  await click(result(TOGGLE).querySelector('[role="switch"][data-face]')!);
  await settle();
  expect(ops(page.provider, "cmux.settings.set")).toContainEqual(
    expect.objectContaining({ key: TOGGLE, value: false }),
  );
});

test("a menu face activated without the pointer opens the real menu", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "cursor");
  await click(result(MENU).querySelector("[data-face] .ui-select-button")!);
  await settle();
  const button = result(MENU).querySelector<HTMLElement>(".ui-select-button")!;
  expect(result(MENU).querySelector("[data-face]")).toBeNull();
  // The real menu button opened its menu (the menu takes the focus, as a click on the button gives it).
  expect(button.hasAttribute("data-popup-open")).toBe(true);
});
