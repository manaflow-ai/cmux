// Rows behind More Options stay reachable: by the keyboard only while they show, and by a link
// (search, the CLI, the palette, MCP) on the page that draws them.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, renderPage, settle } = await import("./testing");
const { routeSection } = await import("./sectionQueries");
const { APPEARANCE_CATEGORIES } = await import("./appearanceUndo");
const { categories } = await import("./categories");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

test("a link to a key opens its home; an old Personalization link opens the page that draws it now", () => {
  expect(routeSection("notifications", "notifications.sound")).toBe("notifications");
  expect(routeSection("appearance", "appearance.backgroundOpacity")).toBe("appearance");
  // Text Size is drawn by Appearance's density card.
  expect(routeSection("general", "appearance.metrics.chromeFontSize")).toBe("appearance");
  expect(routeSection("general", "app.quitBehavior")).toBe("general");
  expect(routeSection("personalization", "personalization.sounds")).toBe("notifications");
  expect(routeSection("personalization", "personalization.chief")).toBe("chief");
  expect(routeSection("personalization", null)).toBe("appearance");
});

test("Appearance's undo and reset cover only real categories, never General by fallback", () => {
  const ids = new Set(categories.map((category) => category.id));
  expect(APPEARANCE_CATEGORIES.filter((id) => !ids.has(id))).toEqual([]);
});

test("no settings page draws a More Options drawer", async () => {
  for (const category of categories) {
    page?.unmount();
    page = await renderPage({ path: `/settings/${category.id}` });
    expect(page.container.querySelectorAll(".more-options").length).toBe(0);
  }
});

test("Phase 1 parity rows render on General, Updates, and Appearance", async () => {
  const { PHASE1_LAYOUT, isPhase1CustomRowKey } = await import("./phase1Overhaul");
  const { rowsByKey } = await import("./schema");
  for (const [, layoutPage] of Object.entries(PHASE1_LAYOUT.pages)) {
    const seen = new Set<string>();
    for (const sec of layoutPage.sections) {
      for (const row of sec.rows) {
        expect(seen.has(row.key)).toBe(false);
        seen.add(row.key);
        expect(isPhase1CustomRowKey(row.key) || rowsByKey.has(row.key)).toBe(true);
      }
    }
  }
  for (const [key, cond] of Object.entries(PHASE1_LAYOUT.conditionals)) {
    expect(rowsByKey.has(key)).toBe(true);
    expect(rowsByKey.has(cond.parent)).toBe(true);
  }

  // General: Local storage row in System and Storage
  page = await renderPage({ path: "/settings/general" });
  expect(page.container.querySelector('[data-row-key="general.storage"]')).not.toBeNull();
  expect(page.container.querySelector('[data-phase1-action="local-storage"]')?.textContent).toBe("Manage…");

  // Updates: one Application card: the app card (View changelog sits on it, by the version; no
  // Changelog row), then Show What's New right under it, the channel and Automatic Updates. Show
  // Feature Tips moved to General (Leo 2026-12-08: "agreed updates").
  page.unmount();
  page = await renderPage({
    path: "/settings/updates",
    setup: (provider) =>
      provider.setHost({
        ...provider.host,
        app_update: {
          title: "App Update",
          phase: "idle",
          status: "You have 0.70.0",
          detail: null,
          actions: [{ id: "check" as never, title: "Check Now", prominent: false }],
        },
      }),
  });
  await settle();
  expect(page.container.querySelectorAll(".group").length).toBe(1);
  expect(page.container.querySelector('[data-row-key="updates.changelog"]')).toBeNull();
  const hero = page.container.querySelector('[data-card="app-update"]')!;
  expect(hero.querySelector('[data-phase1-action="changelog"]')?.textContent).toBe("View changelog");
  expect([...page.container.querySelectorAll("[data-row-key]")].map((row) => row.getAttribute("data-row-key"))).toEqual(
    ["updates.showWhatsNew", "updates.channel", "updates.automatic"],
  );
  page.unmount();
  page = await renderPage({ path: "/settings/general" });
  expect(page.container.querySelector('[data-row-key="updates.showFeatureTips"]')).not.toBeNull();

  // Appearance: unified Text and Density card (Crafted Rows stepped rail + segmented density), inline accent swatches, Open theme file button, and visual Background shelf + expandable library
  page.unmount();
  page = await renderPage({ path: "/settings/appearance" });
  const textDensityGroup = page.container.querySelector('[data-group="appearance.text-density"]')!;
  expect(textDensityGroup.querySelector('[data-card="textSize"]')).not.toBeNull();
  expect(textDensityGroup.querySelector(".ui-size-rail")).not.toBeNull();
  expect(textDensityGroup.querySelector(".crafted-seg")).not.toBeNull();
  expect(textDensityGroup.querySelector('[data-row-key="appearance.appFont"]')).not.toBeNull();
  expect(page.container.querySelector("[data-mode-select]")).not.toBeNull();
  expect(page.container.querySelector("[data-mode-select] .swatch-mini")).not.toBeNull();
  expect(page.container.querySelector("[data-accent-swatches]")).not.toBeNull();
  expect(page.container.querySelector('[data-accent-option="art"]')).toBeNull();
  // Appearance omits Liquid Glass from its layout.
  expect(page.container.querySelector("[data-transparency-picker]")).toBeNull();
  expect(page.container.querySelector("[data-theme-file-open]")?.textContent).toBe("Open Ghostty config");
  const bgGroup = page.container.querySelector('[data-group="appearance.wallpaper"]')!;
  expect(bgGroup.querySelector('[data-card="backgroundShelf"]')).not.toBeNull();
  expect(bgGroup.querySelectorAll(".bg-shelf-grid .bg-shelf-tile").length).toBeGreaterThanOrEqual(4);
  expect(document.querySelector("[data-bg-shelf-drawer]")).toBeNull();
  const shelfToggle = bgGroup.querySelector<HTMLButtonElement>("[data-bg-shelf-toggle]")!;
  await click(shelfToggle);
  expect(document.querySelector("[data-bg-shelf-drawer]")).not.toBeNull();
});

// Leo, 2026-11-19: "just have them be highlights." The active pane highlight color
// (focusRing.color) is on its home page, Tabs and Panes, in the card that holds the focus ring rows
// (Pane Style), and a link to the key opens that page.
test("the active pane highlight color shows directly on Tabs and Panes inside the Focus and Style card", async () => {
  expect(routeSection("appearance", "focusRing.color")).toBe("tabs");
  page = await renderPage({ path: "/settings/tabs" });
  const rows = [...page.container.querySelectorAll<HTMLElement>('[data-row-key="focusRing.color"]')];
  expect(rows.length).toBe(1);
  const card = rows[0]!.closest("[data-group]");
  expect(card?.querySelector('[data-row-key="focusRing.enabled"]')).not.toBeNull();
});

for (const scheme of ["light", "dark"] as const) {
  test(`BackgroundShelf uses the ${scheme} default and restores chosen wallpaper opacity`, async () => {
    const previousMatchMedia = window.matchMedia;
    window.matchMedia = (query) =>
      Object.assign(new window.EventTarget(), {
        matches: query === `(prefers-color-scheme: ${scheme})`,
        media: query,
        onchange: null,
        addListener() {},
        removeListener() {},
      });
    window.localStorage.removeItem("cmux.settings.lastWallpaperOpacity");
    try {
      page = await renderPage({
        path: "/settings/appearance",
        mock: { values: { "appearance.background": "none" } },
        setup: (provider) => provider.setHost({ ...provider.host, derived: { "appearance.backgroundOpacity": 1 } }),
      });
      const row = (key: string) => page!.store.getSnapshot().rows.get(key);
      const tile = (label: string) =>
        [...page!.container.querySelectorAll<HTMLButtonElement>(".bg-shelf-grid .bg-shelf-tile")].find(
          (btn) => btn.querySelector(".bg-shelf-name")?.textContent?.trim() === label,
        )!;

      await click(tile("Desktop"));
      expect(row("appearance.background")?.value).toBe("desktop");
      // In light mode, an unset opacity lets the host draw the theme's tint.
      expect(row("appearance.backgroundOpacity")?.stored).toBe(scheme === "light" ? null : 0.8);

      await act(async () => {
        await page!.store.set("appearance.backgroundOpacity", 0.65);
      });
      await settle();
      await click(tile("None"));
      expect(row("appearance.background")?.value).toBe("none");
      expect(row("appearance.backgroundOpacity")?.value).toBe(1);

      await click(tile("Desktop"));
      expect(row("appearance.background")?.value).toBe("desktop");
      expect(row("appearance.backgroundOpacity")?.value).toBe(0.65);
    } finally {
      window.localStorage.removeItem("cmux.settings.lastWallpaperOpacity");
      window.matchMedia = previousMatchMedia;
    }
  });
}
