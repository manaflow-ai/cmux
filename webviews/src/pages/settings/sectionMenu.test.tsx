// A narrow Settings pane lists its categories in one pop-up button, never a sideways tab strip
// (https://github.com/manaflow-ai/cmux/issues/74453: the strip cut "Editor" and "Computer Use" off at
// both edges). The button names the shown category; its menu lists every category under its
// section's header, and a pick opens that page. layout.css draws the button only below 600 px and
// the sidebar list above it (layout.test.ts).
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue } = await import("./testing");
const { shownSidebarSections } = await import("./categories");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const button = (container: ParentNode) => container.querySelector<HTMLButtonElement>(".sidebar .section-menu-button");

async function openMenu(trigger: HTMLButtonElement): Promise<void> {
  await act(async () => {
    trigger.dispatchEvent(new window.MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
    trigger.dispatchEvent(new window.MouseEvent("mouseup", { bubbles: true, cancelable: true, button: 0 }));
    trigger.click();
  });
  await settle();
}

test("the narrow pane's pop-up button names the shown category", async () => {
  page = await renderPage({ path: "/settings/developer" });
  const trigger = button(page.container);
  expect(trigger).not.toBeNull();
  expect(trigger!.getAttribute("aria-haspopup")).toBe("menu");
  expect(trigger!.querySelector(".section-name")?.textContent).toBe(
    page.container.querySelector('.section-list [aria-current="page"] .section-name')?.textContent ?? "",
  );
  expect(trigger!.querySelector('.section-icon[data-category="developer"]')).not.toBeNull();
});

test("its menu lists every category, under its section headers, and a pick opens that page", async () => {
  page = await renderPage({ path: "/settings/general" });
  await openMenu(button(page.container)!);
  const items = [...document.querySelectorAll<HTMLElement>(".section-menu-popup .section-menu-item")];
  const expected = shownSidebarSections(true).flatMap(({ categories }) => categories.map((category) => category.id));
  expect(items.map((item) => item.querySelector(".section-icon")?.getAttribute("data-category"))).toEqual(expected);
  const headers = [...document.querySelectorAll(".section-menu-popup .ui-menu-group-label")].map(
    (label) => label.textContent,
  );
  const titled = shownSidebarSections(true).filter(({ section }) => section.title).length;
  expect(headers.length).toBe(titled);
  const checked = items.find((item) => item.getAttribute("aria-checked") === "true");
  expect(checked?.querySelector(".section-icon")?.getAttribute("data-category")).toBe("general");

  const target = items.find((item) => item.querySelector('.section-icon[data-category="developer"]'))!;
  await act(async () => {
    target.click();
  });
  await settle();
  expect(page.history.location.pathname).toBe("/settings/developer");
  expect(button(page.container)!.querySelector('.section-icon[data-category="developer"]')).not.toBeNull();
});

test("search results take the button's place while a query is typed", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(page.container.querySelector<HTMLInputElement>(".sidebar input")!, "font");
  await settle();
  expect(button(page.container)).toBeNull();
});
