// Rows behind More Options stay reachable: by the keyboard only while they show, and by a link
// (search, the CLI, the palette, MCP) on the page that draws them.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, fire, renderPage, settle } = await import("./testing");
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

test("the rows of a closed More Options are no arrow-key stops", async () => {
  page = await renderPage({ path: "/settings/chief", closedMore: true });
  const toggle = page.container.querySelector<HTMLElement>(".more-options")!;
  // Open, then close: the rows stay mounted, inert.
  await act(async () => toggle.click());
  await settle();
  await act(async () => toggle.click());
  await settle();
  const hidden = [...page.container.querySelectorAll<HTMLElement>(".more-options-rows [data-row-key]")];
  expect(hidden.length).toBeGreaterThan(0);
  const rows = [...page.container.querySelectorAll<HTMLElement>(".content [data-row-key]")];
  const before = rows[rows.indexOf(hidden[0]!) - 1]!;
  before.focus();
  await fire(before, "keydown", { key: "ArrowDown" });
  expect(hidden).not.toContain(document.activeElement as HTMLElement);
});

test("Curated Phase 1 + Phase 2 pages render with zero More Options drawers", async () => {
  for (const path of [
    "/settings/general",
    "/settings/updates",
    "/settings/appearance",
    "/settings/sidebar",
    "/settings/tabs",
    "/settings/terminal",
    "/settings/editor",
    "/settings/browser",
    "/settings/chat",
    "/settings/agents",
    "/settings/models",
    "/settings/cloud",
    "/settings/mcpServers",
    "/settings/accounts",
    "/settings/notifications",
    "/settings/keyboard",
    "/settings/mobile",
    "/settings/developer",
    "/settings/devices",
    "/settings/privacy",
  ]) {
    page?.unmount();
    page = await renderPage({ path });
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

  // Appearance: unified Text and Density card (Crafted Rows stepped rail + segmented density), inline accent swatches, Transparency thumbnails, Open theme file button, and visual Background shelf + expandable library
  page.unmount();
  page = await renderPage({ path: "/settings/appearance" });
  const textDensityGroup = page.container.querySelector('[data-group="appearance.text-density"]')!;
  expect(textDensityGroup.querySelector('[data-card="textSize"]')).not.toBeNull();
  expect(textDensityGroup.querySelector(".crafted-step-rail")).not.toBeNull();
  expect(textDensityGroup.querySelector(".crafted-seg")).not.toBeNull();
  expect(textDensityGroup.querySelector('[data-row-key="appearance.appFont"]')).not.toBeNull();
  expect(page.container.querySelector("[data-mode-select]")).not.toBeNull();
  expect(page.container.querySelector("[data-mode-select] .swatch-mini")).not.toBeNull();
  expect(page.container.querySelector("[data-accent-swatches]")).not.toBeNull();
  expect(page.container.querySelector('[data-accent-option="art"]')).toBeNull();
  expect(page.container.querySelector("[data-transparency-picker]")).not.toBeNull();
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
// (focusRing.color) is on its home page, Tabs and Panes, behind the More Options of the card that
// holds the focus ring rows (Pane Style), and a link to the key opens that page.
test("the active pane highlight color shows directly on Tabs and Panes inside the Focus and Style card", async () => {
  expect(routeSection("appearance", "focusRing.color")).toBe("tabs");
  page = await renderPage({ path: "/settings/tabs" });
  const rows = [...page.container.querySelectorAll<HTMLElement>('[data-row-key="focusRing.color"]')];
  expect(rows.length).toBe(1);
  expect(rows[0]!.closest(".more-options-rows")).toBeNull();
  const card = rows[0]!.closest("[data-group]");
  expect(card?.querySelector('[data-row-key="focusRing.enabled"]')).not.toBeNull();
});

test("BackgroundShelf snaps opacity to 100% on None and restores last wallpaper opacity or 80% default", async () => {
  window.localStorage.removeItem("cmux.settings.lastWallpaperOpacity");
  page = await renderPage({
    path: "/settings/appearance",
    mock: { values: { "appearance.background": "none", "appearance.backgroundOpacity": 1 } },
  });
  const tile = (label: string) =>
    [...page!.container.querySelectorAll<HTMLButtonElement>(".bg-shelf-grid .bg-shelf-tile")].find(
      (btn) => btn.querySelector(".bg-shelf-name")?.textContent?.trim() === label,
    )!;

  // From None at 100% with no prior wallpaper opacity, picking Desktop applies 80% default visibility.
  await click(tile("Desktop"));
  expect(page.store.getSnapshot().rows.get("appearance.background")?.value).toBe("desktop");
  expect(page.store.getSnapshot().rows.get("appearance.backgroundOpacity")?.value).toBe(0.8);

  // User adjusts opacity to 65% while on Desktop, then clicks None -> snaps to 100%.
  await act(async () => {
    await page!.store.set("appearance.backgroundOpacity", 0.65);
  });
  await settle();
  await click(tile("None"));
  expect(page.store.getSnapshot().rows.get("appearance.background")?.value).toBe("none");
  expect(page.store.getSnapshot().rows.get("appearance.backgroundOpacity")?.value).toBe(1);

  // Clicking Desktop again restores the remembered 65% opacity.
  await click(tile("Desktop"));
  expect(page.store.getSnapshot().rows.get("appearance.background")?.value).toBe("desktop");
  expect(page.store.getSnapshot().rows.get("appearance.backgroundOpacity")?.value).toBe(0.65);
});
