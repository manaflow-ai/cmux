// The Settings page reads in sections (user 2026-10-30: "refactoring the settings page to look a lot
// better with sections"): the sidebar lists its categories under small headers, the layout the Swift
// `SettingsPageLayout.sidebarSections` exports, and no card is a wall of rows.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage } = await import("./testing");
const { categories, sidebarSections } = await import("./categories");
const { arrangeGroups } = await import("./rowLevels");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

/** The sidebar as a person reads it: each section's header (null when untitled), then its links. */
function sidebar(container: ParentNode): Array<{ header: string | null; links: string[] }> {
  return [...container.querySelectorAll("[data-sidebar-section]")].map((section) => ({
    header: section.querySelector(".sidebar-section-title, .sidebar-more-label")?.textContent ?? null,
    links: [...section.querySelectorAll("[data-section-link]")].map((link) => link.getAttribute("data-section-link")!),
  }));
}

test("the sidebar sections hold every category once, in category order", () => {
  expect(sidebarSections.flatMap((section) => section.categories)).toEqual(categories.map((category) => category.id));
  expect(sidebarSections[0]!.title).toBeNull();
  expect(sidebarSections.slice(1).every((section) => section.title !== null)).toBe(true);
  // Only the last, More, is drawn closed.
  expect(sidebarSections.filter((section) => section.collapsed).map((section) => section.id)).toEqual(["more"]);
  expect(sidebarSections.at(-1)!.collapsed).toBe(true);
});

test("no card holds more than 16 rows", () => {
  const long = categories.flatMap((category) =>
    arrangeGroups(category.id, category.groups)
      .filter((group) => group.rows.length > 16)
      .map((group) => `${category.id}/${group.key}`),
  );
  expect(long).toEqual([]);
});

test("the sidebar draws each section's header above its categories", async () => {
  page = await renderPage({ path: "/settings/general" });
  const shown = sidebar(page.container);
  expect(shown).toEqual([
    { header: "Personal", links: ["general", "accounts", "privacy", "devices", "mobile"] },
    { header: "Look and Feel", links: ["appearance", "sidebar", "tabs", "chat"] },
    { header: "Tools", links: ["terminal", "editor", "browser", "extensions"] },
    { header: "AI & Cloud", links: ["agents", "chief", "models", "cloud", "projects", "computerUse", "iphoneUse"] },
    { header: "System", links: ["notifications", "keyboard", "import", "developer", "updates"] },
  ]);
  expect(page.container.querySelector('[data-sidebar-section="more"]')).toBeNull();
  // A header labels its group for VoiceOver and is never a link a click or Tab lands on.
  const header = page.container.querySelector(".sidebar-section-title")!;
  expect(header.closest("a")).toBeNull();
  const group = header.closest("[data-sidebar-section]")!;
  expect(group.getAttribute("role")).toBe("group");
  expect(group.getAttribute("aria-labelledby")).toBe(header.id);
});

test("outside DEV builds Development is absent from the sidebar", async () => {
  page = await renderPage({
    path: "/settings/general",
    setup: (provider) => provider.setHost({ ...provider.host, dev_build: false }),
  });
  const links = sidebar(page.container).flatMap((section) => section.links);
  expect(links).not.toContain("development");
  expect(links).not.toContain("mcpServers");
  expect(links).toContain("projects");
  expect(page.container.querySelector('[data-section-link="projects"]')?.textContent).toBe("Environments");
  expect(links).toHaveLength(24);
  expect(page.container.querySelector('[data-sidebar-section="more"]')).toBeNull();
});

test("clicking the current category or switching to another category scrolls the content back to the top", async () => {
  page = await renderPage({ path: "/settings/general" });
  const content = page.container.querySelector<HTMLElement>(".content")!;
  const tops: number[] = [];
  content.scrollTo = ((options: ScrollToOptions) => void tops.push(options.top ?? -1)) as typeof content.scrollTo;
  await act(async () => page!.container.querySelector<HTMLElement>('[data-section-link="general"]')!.click());
  expect(tops).toEqual([0]);
  await act(async () => page!.container.querySelector<HTMLElement>('[data-section-link="updates"]')!.click());
  expect(tops).toEqual([0, 0]);
});
