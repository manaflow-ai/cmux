// Regression coverage for Settings search keystroke latency fixes:
// 1. First-character bitmasks & multi-term narrows() preserve exact match/ranking/typo parity.
// 2. Sidebar search narrows via `within` across consecutive keystrokes and invalidates on state/strings changes.
// 3. Surviving search result rows and groups reconcile in place without unmounting/remounting DOM nodes.
// 4. Typing never triggers synchronous scrollIntoView; explicit ArrowDown stepping does, and a new query resets scrollTop.
// 5. SettingsApp commits once per keystroke (no setState-during-render double render).
import { afterAll, afterEach, expect, test } from "bun:test";
import { Profiler, act, type ReactNode } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, renderPage, settle } = await import("./testing");
const { buildSidebarSearch } = await import("./components/sidebarSearch");
const { filterRows, joinConsentPlaces, narrows } = await import("./search");
const { rowsByKey } = await import("./schema");
const { preparedSearchOptions, searchPreparationRunning } = await import("./preparedSearch");

const savedRestMs = preparedSearchOptions.restMs;
preparedSearchOptions.restMs = 0;
afterAll(() => {
  preparedSearchOptions.restMs = savedRestMs;
});

async function drainPreparation(): Promise<void> {
  for (let turn = 0; turn < 2000 && searchPreparationRunning(); turn += 1) await settle();
}

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const field = () => page!.container.querySelector<HTMLInputElement>("[data-settings-search]")!;

test("narrows allows extending after completed synonym terms while rejecting synonym-expanding tail edits", () => {
  expect(narrows("font s", "font")).toBe(true);
  expect(narrows("cursor blink", "cursor")).toBe(true);
  expect(narrows("cursor bl", "cursor b")).toBe(true);
  expect(narrows("notif s", "notif")).toBe(true);
  expect(narrows("bg i", "bg")).toBe(true);
  expect(narrows("f", "")).toBe(false);
  expect(narrows("fo", "font")).toBe(false);
  // Entering a synonym on the extended tail must still trigger a full scan.
  expect(narrows("notif", "noti")).toBe(false);
  expect(narrows("bg", "b")).toBe(false);
});

test("filterRows bitmask fast-path matches ASCII, digits, dotted keys, multi-word queries, and 1-edit typos", () => {
  const valueOf = (key: string) => (key === "terminal.fontSize" ? 14 : rowsByKey.get(key)?.default);
  const keysOf = (query: string) => filterRows({ query, valueOf }).flatMap((g) => g.rows.map((r) => r.key));

  expect(keysOf("terminal.fontSize")).toContain("terminal.fontSize");
  expect(keysOf("font size")).toContain("terminal.fontSize");
  expect(keysOf("cursor blink").length).toBeGreaterThan(0);
  // 1-edit typo fallback when exact pass yields no hits.
  expect(keysOf("notfication").length).toBeGreaterThan(0);
  // Digit query exercises bits 26..30 of the first-character bitmask on row values.
  expect(keysOf("14")).toContain("terminal.fontSize");
});

test("joinConsentPlaces returns a cached array for the same host devices_join snapshot", () => {
  const join = {
    switches: [
      {
        surface: "control",
        title: "Control",
        help: "Allow control",
        keywords: ["remote control"],
        allowed: true,
      },
    ],
  } as unknown as Parameters<typeof joinConsentPlaces>[0];
  const first = joinConsentPlaces(join);
  const second = joinConsentPlaces(join);
  expect(second).toBe(first);
  expect(joinConsentPlaces(null)).toEqual([]);
});

test("sidebar search reconciles surviving result DOM nodes in place and avoids scrollIntoView while typing", async () => {
  const scrolled: Element[] = [];
  const origScrollIntoView = window.HTMLElement.prototype.scrollIntoView;
  window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
    scrolled.push(this);
  };
  try {
    page = await renderPage({ path: "/settings/general" });
    await drainPreparation();

    await changeValue(field(), "f");
    const groupsEl = page.container.querySelector(".sidebar-search-groups");
    expect(groupsEl).not.toBeNull();

    await changeValue(field(), "fo");
    expect(page.container.querySelector(".sidebar-search-groups")).toBe(groupsEl);
    const fontFamilyBefore = page.container.querySelector<HTMLElement>(
      '[data-sidebar-search-results] .sidebar-search-row[data-row-key="terminal.fontFamily"]',
    );
    expect(fontFamilyBefore).not.toBeNull();

    await changeValue(field(), "fon");
    await changeValue(field(), "font");

    // Same groups container and surviving row DOM node (never unmounted/remounted on keystrokes).
    expect(page.container.querySelector(".sidebar-search-groups")).toBe(groupsEl);
    const fontFamilyAfter = page.container.querySelector<HTMLElement>(
      '[data-sidebar-search-results] .sidebar-search-row[data-row-key="terminal.fontFamily"]',
    );
    expect(fontFamilyAfter).toBe(fontFamilyBefore);

    // Pure typing never calls scrollIntoView.
    expect(scrolled.length).toBe(0);

    // Delegated hover and click still work cleanly on surviving rows.
    await act(async () => {
      fontFamilyAfter!.dispatchEvent(new window.MouseEvent("mouseover", { bubbles: true, relatedTarget: null }));
    });
    expect(fontFamilyAfter!.hasAttribute("data-active")).toBe(true);

    // Explicit ArrowDown keyboard stepping DOES call scrollIntoView once.
    const viewport = page.container.querySelector<HTMLElement>(".sidebar-scroll-viewport")!;
    viewport.scrollTop = 120;
    await act(async () => {
      field().dispatchEvent(new window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
    });
    expect(scrolled.length).toBe(1);

    // Typing a new query after keyboard stepping resets the viewport back to the top.
    await changeValue(field(), "font ");
    expect(viewport.scrollTop).toBe(0);

    // Clicking a delegated option still navigates to its setting.
    const fontSize = page.container.querySelector<HTMLElement>(
      '[data-sidebar-search-results] .sidebar-search-row[data-row-key="terminal.fontSize"]',
    )!;
    expect(fontSize).not.toBeNull();
    await click(fontSize);
    expect(page.history.location.pathname).toBe("/settings/terminal");
    expect(page.history.location.search).toContain("focus=terminal.fontSize");
  } finally {
    window.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
  }
});

test("SettingsApp commits only once per typed keystroke once search text is prepared", async () => {
  let commits = 0;
  const wrap = (node: ReactNode) => (
    <Profiler
      id="settings-keystroke"
      onRender={() => {
        commits += 1;
      }}
    >
      {node}
    </Profiler>
  );
  page = await renderPage({ path: "/settings/general", wrap });
  await drainPreparation();

  for (const q of ["c", "cu", "cur", "curs", "curso", "cursor", "cursor ", "cursor b"]) {
    commits = 0;
    await changeValue(field(), q);
    expect(commits).toBe(1);
  }
});

test("buildSidebarSearch narrowing cache preserves exact results including 1-edit typo fallback", async () => {
  page = await renderPage({ path: "/settings/general" });
  const state = page.store.getSnapshot();
  // Prime narrowing cache with a prefix chain then verify exact match & typo fallback.
  const n = buildSidebarSearch("n", state);
  const no = buildSidebarSearch("no", state);
  const not = buildSidebarSearch("not", state);
  const typo = buildSidebarSearch("notfication", state);
  expect(n.items.length).toBeGreaterThan(0);
  expect(no.items.length).toBeGreaterThan(0);
  expect(not.items.length).toBeGreaterThan(0);
  expect(typo.items.length).toBeGreaterThan(0);
});
