// One settings area (David Beyer, 2026-11-20: "Personalization and Settings are redundant", and
// Settings felt overwhelming). How cmux looks has one page, Appearance, with no second Personalization
// page or nested sidebar rows beside it; old Personalization links land there. The sidebar's top level
// is short: the everyday pages show, the rest sit under one More that stays closed until opened, and
// search, links and the keyboard still reach every page.
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage } = await import("./testing");
const { categories, shownSidebarSections } = await import("./categories");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const shownSection = (container: ParentNode) => container.querySelector("[data-section]")?.getAttribute("data-section");

/** The sidebar links a person sees without opening anything: none inside a closed (inert) region. */
const visibleLinks = (container: ParentNode) =>
  [
    ...container.querySelectorAll<HTMLElement>(".section-list [data-section-link], .section-list [data-part-link]"),
  ].filter((link) => link.closest("[inert]") === null);

test("how cmux looks has one page: Appearance draws the theme, the background and density", async () => {
  page = await renderPage({ path: "/settings/appearance" });
  expect(page.container.querySelector('[data-section-link="personalization"]')).toBeNull();
  expect(page.container.querySelector("[data-part-link]")).toBeNull();
  expect(shownSection(page.container)).toBe("appearance");
  const content = page.container.querySelector(".content")!;
  expect(content.querySelector('[data-group="appearance.theme"]')).not.toBeNull();
  expect(content.querySelector('[data-card="backgroundShelf"]')).not.toBeNull();
  expect(content.querySelector('[data-card="textSize"]')).not.toBeNull();
  // One title: the page's own, not a part's heading beside it.
  expect([...content.querySelectorAll("h1")].map((heading) => heading.textContent)).toEqual(["Appearance"]);
});

test("old Personalization links open Appearance, on the part they named", async () => {
  page = await renderPage({ path: "/settings/personalization" });
  expect(shownSection(page.container)).toBe("appearance");
  page.unmount();
  page = await renderPage({ path: "/settings/personalization?focus=personalization.background&open=1" });
  expect(shownSection(page.container)).toBe("appearance");
  expect(page.container.querySelector('.content [data-card="backgroundShelf"]')).not.toBeNull();
  page.unmount();
  page = await renderPage({ path: "/settings/theme" });
  expect(shownSection(page.container)).toBe("appearance");
});

test("the Chief's chat look sits on the Chief page", async () => {
  page = await renderPage({ path: "/settings/chief" });
  expect(page.container.querySelector('.content [data-row-key="home.chiefBubbleStyle"]')).not.toBeNull();
});

test("the sidebar draws the flat Phase 1 sections with no collapsed More drawer", async () => {
  page = await renderPage({ path: "/settings/general" });
  expect(page.container.querySelector(".sidebar-more")).toBeNull();
  const expected = shownSidebarSections(true).flatMap(({ categories: sectionCategories }) =>
    sectionCategories.map((category) => category.id),
  );
  const all = visibleLinks(page.container).map((link) => link.getAttribute("data-section-link"));
  expect(all).toEqual(expected);
  expect(all).not.toContain("customize");
  expect(all).not.toContain("mcpServers");
});

// A category missing from phase1Layout.json's sidebarOrder is dropped from the sidebar in every build: Extensions
// (Helper Apps) shipped that way in Nightly 7113806 with no link to it.
test("a release build's sidebar links Extensions, the Helper Apps page", async () => {
  const release = shownSidebarSections(false).flatMap(({ categories: sectionCategories }) =>
    sectionCategories.map((category) => category.id),
  );
  expect(release).toContain("extensions");
  page = await renderPage({ path: "/settings/general" });
  const link = visibleLinks(page.container).find((el) => el.getAttribute("data-section-link") === "extensions");
  expect(link).toBeDefined();
});

test("opening a sidebar page marks its link as current without any inert ancestor", async () => {
  page = await renderPage({ path: "/settings/developer" });
  const current = page.container.querySelector('.section-list [aria-current="page"]');
  expect(current?.getAttribute("data-section-link")).toBe("developer");
  expect(current?.closest("[inert]")).toBeNull();
});

test("Devices sits under Accounts and Devices, shown without opening More", async () => {
  page = await renderPage({ path: "/settings/general" });
  const devices = visibleLinks(page.container).find((link) => link.getAttribute("data-section-link") === "devices");
  expect(devices).toBeDefined();
  const sections = categories.map((category) => category.id);
  expect(sections.slice(sections.indexOf("accounts"), sections.indexOf("accounts") + 3)).toEqual([
    "accounts",
    "mobile",
    "devices",
  ]);
});
