import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";
import { configureKeyStyle } from "../../ui/keyStyle";
import exported from "../../../../schemas/settings/settings-schema.json";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, fire, ops, renderPage, rowElement, run } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  configureKeyStyle({});
  page?.unmount();
  page = null;
});

const search = (page: Rendered) => page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
const resultKeys = (page: Rendered) =>
  [...page.container.querySelectorAll("[data-search-results] [data-row-key]:not([data-filtered])")].map((row) =>
    row.getAttribute("data-row-key"),
  );

test("opening the page focuses the search field", async () => {
  page = await renderPage();
  expect(document.activeElement).toBe(search(page));
});

test("search finds rows by keyword grouped under their sections in the sidebar, calm with no yellow marks", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "transparency");
  expect(resultKeys(page)).toEqual(
    expect.arrayContaining(["appearance.backgroundOpacity", "appearance.backgroundBlur"]),
  );
  await changeValue(search(page), "font");
  const keys = resultKeys(page);
  expect(keys).toContain("terminal.fontFamily");
  expect(keys).toContain("appearance.appFont");
  // Hidden / Phase 1 cut rows never surface in search results.
  expect(keys).not.toContain("appearance.metrics.chromeFontSize");
  // Calm Linear-style sidebar results: no noisy <mark> chips.
  expect(page.container.querySelectorAll("[data-search-results] mark").length).toBe(0);
  // Clicking a sidebar result navigates the right pane to its real section with editable control.
  await click(page.container.querySelector('[data-search-results] [data-row-key="terminal.fontSize"]')!);
  expect(page.history.location.pathname).toBe("/settings/terminal");
  expect(page.container.querySelector('.content [data-row-key="terminal.fontSize"] select.field')).not.toBeNull();
});

test("sidebar search groups matching settings directly under their clickable section headers", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "font");
  const sectionOf = (key: string) =>
    page!.container
      .querySelector(`[data-search-results] [data-row-key="${key}"]`)
      ?.closest("[data-search-section]")
      ?.getAttribute("data-search-section");
  expect(sectionOf("terminal.fontSize")).toBe("terminal");
  await changeValue(search(page), "transparency");
  expect(sectionOf("appearance.backgroundOpacity")).toBe("appearance");
});

test("search finds Keep Mac Awake under the words people use for it", async () => {
  page = await renderPage();
  for (const query of ["keep awake", "sleep", "prevent sleep", "caffeinate", "stay awake"]) {
    await changeValue(search(page), query);
    expect(resultKeys(page)).toContain("sessions.keepAwake");
  }
});

test("search for going back to Classic lands on Updates, where Switch to cmux Classic is", async () => {
  page = await renderPage();
  for (const query of ["classic", "downgrade", "rollback"]) {
    await changeValue(search(page), query);
    expect(resultKeys(page)).toContain("updates.showWhatsNew");
  }
});

test("search finds rows by current value", async () => {
  page = await renderPage({
    mock: { values: { "browser.newTabPage": "https://start.cmux.dev", "appearance.backgroundBlur": "glass-clear" } },
  });
  await changeValue(search(page), "start.cmux");
  expect(resultKeys(page)).toEqual(["browser.newTabPage"]);
  await changeValue(search(page), "clear glass");
  expect(resultKeys(page)).toContain("appearance.backgroundBlur");
  await changeValue(search(page), "zzzz-no-match");
  expect(page.container.querySelector(".empty[data-open]")).not.toBeNull();
});

test("Return reveals the row in its section and focuses its control; Esc clears, then focuses the list", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "appearance.backgroundOpacity");
  await fire(search(page), "keydown", { key: "Enter" });
  // Appearance draws the background rows: Return opens it on the row while keeping sidebar results available.
  expect(page.history.location.pathname).toBe("/settings/appearance");
  expect(page.history.location.search).toContain("focus=appearance.backgroundOpacity");
  expect(page.container.querySelector('[data-section="appearance"]')).not.toBeNull();
  const focused = document.activeElement as HTMLElement;
  expect(focused.closest("[data-row-key]")?.getAttribute("data-row-key")).toBe("appearance.backgroundOpacity");

  await changeValue(search(page), "abc");
  await fire(search(page), "keydown", { key: "Escape" });
  expect(search(page).value).toBe("");
  await fire(search(page), "keydown", { key: "Escape" });
  expect(document.activeElement?.getAttribute("data-section-link")).toBe("appearance");
});

test("Up/Down move between rows, Space toggles; dispatcher commands reset, go back and find; chords do nothing", async () => {
  page = await renderPage({ path: "/settings/privacy" });
  const sectionRows = [
    ...page.container.querySelectorAll<HTMLElement>(".content [data-row-key], .content [data-action-row]"),
  ];
  await fire(search(page), "keydown", { key: "ArrowDown" });
  expect(document.activeElement).toBe(sectionRows[0]!);
  // A toggle row by key, so a new row in Privacy and Security does not change what this test drives.
  const first = rowElement(page.container, "history.terminalCommands");
  first.focus();
  await fire(first, "keydown", { key: " " });
  expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "history.terminalCommands", value: true }]);
  // The page handles no Cmd chords: the app's key dispatcher owns them.
  await fire(first, "keydown", { key: "Backspace", metaKey: true });
  expect(ops(page.provider, "cmux.settings.reset")).toEqual([]);
  await run(() => page!.provider.sendCommand("reset"));
  expect(ops(page.provider, "cmux.settings.reset")).toEqual([{ key: "history.terminalCommands" }]);
  // The next row in the section's rendered order (the schema decides which one it is).
  const rows = [...page.container.querySelectorAll(".content [data-row-key], .content [data-action-row]")];
  const next = rows[rows.indexOf(first) + 1]!;
  await fire(first, "keydown", { key: "ArrowDown" });
  expect(document.activeElement).toBe(next);

  // A section entry is a router link: a click is a mouse click (WebKit sends one for Enter too).
  await click(page.container.querySelector('[data-section-link="browser"]')!);
  expect(page.history.location.pathname).toBe("/settings/browser");
  await fire(document.body, "keydown", { key: "[", metaKey: true });
  expect(page.history.location.pathname).toBe("/settings/browser");
  await run(() => page!.provider.sendCommand("back"));
  expect(page.history.location.pathname).toBe("/settings/privacy");
  await run(() => page!.provider.sendCommand("forward"));
  expect(page.history.location.pathname).toBe("/settings/browser");
  await fire(document.body, "keydown", { key: "f", metaKey: true });
  expect(document.activeElement).not.toBe(search(page));
  await run(() => page!.provider.sendCommand("find"));
  expect(document.activeElement).toBe(search(page));
});

test("Up/Down in search step through sidebar sections and rows while keeping focus in the search input", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "font");
  await changeValue(search(page), "font family");
  const visible = resultKeys(page);
  expect(visible.length).toBeGreaterThan(0);
  const allOptions = [...page.container.querySelectorAll<HTMLElement>("[data-sidebar-search-results] [role='option']")];
  const activeKey = () =>
    page!.container.querySelector("[data-sidebar-search-results] [data-active]")?.getAttribute("data-row-key");
  // When no section header itself matched, the top matching setting row is active by default.
  expect(activeKey()).toBe(visible[0]!);
  for (let step = 0; step < allOptions.length + 2; step += 1) {
    await fire(search(page), "keydown", { key: "ArrowDown" });
  }
  expect(activeKey()).toBe(visible.at(-1)!);
});

test("a focused route reveals its row once values arrive and focuses its visible control", async () => {
  const revealed: string[] = [];
  const original = window.HTMLElement.prototype.scrollIntoView;
  window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
    revealed.push(this.getAttribute("data-row-key") ?? this.tagName);
  };
  try {
    page = await renderPage({ path: "/settings/general?focus=app.quitBehavior" });
    expect(revealed).toEqual(["app.quitBehavior"]);
    const active = document.activeElement as HTMLElement;
    expect(active.closest('[data-row-key="app.quitBehavior"]')).not.toBeNull();
    expect(active.getAttribute("aria-hidden")).toBeNull();
  } finally {
    window.HTMLElement.prototype.scrollIntoView = original;
  }
});

// `app.keyStyle` is the page's own row (SettingsApp feeds it to the key layer): Vim's Esc in the
// search field gives the keyboard to the rows, j/k step them and G and gg reach the ends, / goes
// back; Emacs' Ctrl-N steps from the field. Standard keeps today's keys (Esc focuses the list).
// The row until settings-schema.json is regenerated with it, then the page's own value: both say the style.
function styledPage(style: string) {
  configureKeyStyle({ "app.keyStyle": style });
  return renderPage({ path: "/settings/privacy", mock: { values: { "app.keyStyle": style } } });
}

test("Vim and Emacs move through the rows as Up and Down do; Standard keeps today's keys", async () => {
  page = await styledPage("vim");
  const rows = [...page.container.querySelectorAll(".content [data-row-key], .content [data-action-row]")].filter(
    (row) => !row.matches("[data-filtered]") && !row.closest("[data-filtered], [inert]"),
  );
  await fire(search(page), "keydown", { key: "Escape", code: "Escape" });
  expect(document.activeElement).toBe(rows[0]!);
  await fire(document.activeElement!, "keydown", { key: "j", code: "KeyJ" });
  expect(document.activeElement).toBe(rows[1]!);
  await fire(document.activeElement!, "keydown", { key: "G", code: "KeyG", shiftKey: true });
  expect(document.activeElement).toBe(rows.at(-1)!);
  await fire(document.activeElement!, "keydown", { key: "g", code: "KeyG" });
  await fire(document.activeElement!, "keydown", { key: "g", code: "KeyG" });
  expect(document.activeElement).toBe(rows[0]!);
  await fire(document.activeElement!, "keydown", { key: "k", code: "KeyK" });
  expect(document.activeElement).toBe(search(page));
  await fire(rows[1]!, "keydown", { key: "/", code: "Slash" });
  expect(document.activeElement).toBe(search(page));
  page.unmount();

  page = await styledPage("emacs");
  await fire(search(page), "keydown", { key: "n", code: "KeyN", ctrlKey: true });
  const first = document.activeElement as HTMLElement;
  expect(first.matches("[data-row-key], [data-action-row]")).toBe(true);
  await fire(first, "keydown", { key: "n", code: "KeyN", ctrlKey: true });
  expect(document.activeElement).not.toBe(first);
  page.unmount();

  page = await styledPage("standard");
  const row = page.container.querySelector<HTMLElement>(".content [data-row-key]")!;
  row.focus();
  await fire(row, "keydown", { key: "j", code: "KeyJ" });
  expect(document.activeElement).toBe(row);
  await fire(search(page), "keydown", { key: "Escape", code: "Escape" });
  expect((document.activeElement as HTMLElement).getAttribute("data-section-link")).toBe("privacy");
});

// Leo, 2026-11-15: "I want people to not accidentally soft lock themselves and like have good
// recovery options". From Vim or Emacs, the Settings page gets back to Standard with keys alone:
// the search field still types (no letter is taken as a list key), Return opens the Key Style
// row on its menu button, and the menu picks Standard by keys.
// The Key Style row reaches the page through settings-schema.json, which only the Mac autofix exports
// from the Swift descriptors (schemas/settings/source/keyboard-style.json has it); until that export
// carries `app.keyStyle` the search has no row to find, so these run from the first export with it.
const exportsKeyStyle = (exported.rows as { key: string }[]).some((row) => row.key === "app.keyStyle");
const keyStyleTest = test.skipIf(!exportsKeyStyle);
for (const style of ["vim", "emacs"]) {
  keyStyleTest(`${style}: keys alone set Key Style back to Standard from the Settings search`, async () => {
    page = await styledPage(style);
    const field = search(page);
    for (const key of "key style") {
      const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
      field.dispatchEvent(event);
      expect(event.defaultPrevented).toBe(false);
    }
    await changeValue(field, "key style");
    expect(resultKeys(page)).toContain("app.keyStyle");
    await fire(field, "keydown", { key: "Enter" });
    const button = document.activeElement as HTMLElement;
    expect(button.closest("[data-row-key]")?.getAttribute("data-row-key")).toBe("app.keyStyle");
    // Return on a focused button: the browser sends the keydown, then a keyboard click (detail 0).
    const pressReturn = async (element: HTMLElement) => {
      await fire(element, "keydown", { key: "Enter" });
      await act(async () => {
        element.dispatchEvent(new window.MouseEvent("click", { bubbles: true, cancelable: true, detail: 0 }));
      });
    };
    await pressReturn(button);
    const items = () => [...document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')];
    expect(items().length).toBe(3);
    const standard = items().find((item) => /standard/i.test(item.textContent ?? ""))!;
    // The menu's own keys (Home, then Return), which no key style changes.
    await fire(document.activeElement ?? button, "keydown", { key: "Home" });
    expect(document.activeElement === standard || standard.hasAttribute("data-highlighted")).toBe(true);
    await pressReturn(standard);
    expect(ops(page.provider, "cmux.settings.set")).toContainEqual({ key: "app.keyStyle", value: "standard" });
  });
}

test("search finds the Devices page by the words of its switches; a click opens it", async () => {
  page = await renderPage({ path: "/settings/general" });
  const hits = () =>
    [...page!.container.querySelectorAll("[data-search-results] [data-page-hit]")].map((hit) =>
      hit.getAttribute("data-page-hit"),
    );
  for (const query of ["devices", "control", "screen sharing", "mac screen", "remote control", "Devices"]) {
    await changeValue(search(page), query);
    expect(hits()).toContain("devices");
    expect(page.container.querySelector(".empty[data-open]")).toBeNull();
  }
  await changeValue(search(page), "zzzz-no-match");
  expect(hits()).toEqual([]);
  await changeValue(search(page), "screen sharing");
  await click(page.container.querySelector('[data-page-hit="devices"]')!);
  expect(page.history.location.pathname).toBe("/settings/devices");
  expect(page.container.querySelector('[data-section="devices"]')).not.toBeNull();
});

test("a query that adds text tests only the rows the shorter one matched, and finds the same rows", async () => {
  // Each key filtered all ~1,000 rows: in a Chromium profile of typed words, the filter was an
  // eighth of the results' script. A key that adds text can only narrow the matches.
  const { filterRows, narrows } = await import("./search");
  const { rowsByKey } = await import("./schema");
  let reads = 0;
  const valueOf = (key: string) => {
    reads += 1;
    return rowsByKey.get(key)?.default;
  };
  const keys = (groups: ReturnType<typeof filterRows>) => groups.flatMap((group) => group.rows.map((row) => row.key));
  const prior = filterRows({ query: "fon", valueOf });
  const all = reads;
  reads = 0;
  const narrowed = filterRows({ query: "font s", valueOf, within: prior });
  expect(reads).toBe(keys(prior).length);
  expect(reads).toBeLessThan(all / 2);
  expect(keys(narrowed)).toEqual(keys(filterRows({ query: "font s", valueOf })));
  expect(keys(narrowed).length).toBeGreaterThan(0);
  // Only text added at the end narrows: a changed or removed letter, or no prior search, does not.
  expect(narrows("font", "fo")).toBe(true);
  expect(narrows("FONT", "fo")).toBe(true);
  expect(narrows("fo", "font")).toBe(false);
  expect(narrows("fa", "fo")).toBe(false);
  expect(narrows("f", "")).toBe(false);
  expect(narrows("fo", "fo")).toBe(false);
});

test("smart search uses word boundaries, ranks title/section matches first, and handles shorthands and 1-edit typos", async () => {
  page = await renderPage({ path: "/settings/general" });
  // Mid-word substring spam ("tes" inside "updates" / "latest") is rejected.
  await changeValue(search(page), "tes");
  expect(resultKeys(page)).not.toContain("updates.automatic");
  expect(resultKeys(page)).not.toContain("updates.channel");

  await changeValue(search(page), "font size");
  expect(resultKeys(page)[0]).toBe("terminal.fontSize");

  await changeValue(search(page), "accent");
  expect(resultKeys(page)[0]).toBe("appearance.accent");

  // Hidden categories and cut/hidden settings never leak into search results.
  await changeValue(search(page), "sidebar");
  const sidebarKeys = resultKeys(page);
  expect(sidebarKeys).not.toContain("sidebar.look");
  expect(sidebarKeys).not.toContain("appearance.metrics.sidebarWidth");
  expect(sidebarKeys).not.toContain("chief.subagentSidebarMinWords");
  expect(page.container.querySelector('[data-page-hit="experimental"]')).toBeNull();
  const firstHit = page.container.querySelector("[data-sidebar-search-results] [data-search-index='0']");
  expect(firstHit?.getAttribute("data-page-hit")).toBe("sidebar");

  // Shorthand alias: "bg" surfaces Background first.
  await changeValue(search(page), "bg");
  expect(resultKeys(page)[0]).toBe("appearance.background");

  // 1-edit transposition typo recovers cleanly.
  await changeValue(search(page), "shrotcut");
  expect(resultKeys(page)).toContain("app.shortcutLayout");
});

test("clear button empties search and clicking a sidebar result activates landing highlight that dismisses on outside click", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "accent");
  const clearBtn = page.container.querySelector<HTMLButtonElement>(".search-clear");
  expect(clearBtn).not.toBeNull();
  await click(clearBtn!);
  expect(search(page).value).toBe("");
  expect(document.activeElement).toBe(search(page));

  await changeValue(search(page), "accent");
  const accentHit = page.container.querySelector<HTMLButtonElement>(
    '[data-sidebar-search-results] [data-row-key="appearance.accent"]',
  );
  expect(accentHit).not.toBeNull();
  await click(accentHit!);
  expect(page.history.location.pathname).toBe("/settings/appearance");
  expect(page.history.location.search).toContain("focus=appearance.accent");
  const section = page.container.querySelector<HTMLElement>('.section[data-section="appearance"]')!;
  expect(section.getAttribute("data-spotlight")).toBe("active");
  const target = section.querySelector<HTMLElement>('[data-row-key="appearance.accent"]')!;
  expect(target.hasAttribute("data-link-target")).toBe(true);
  // Calm right-hand pane: no noisy yellow <mark> tags.
  expect(target.querySelectorAll("mark").length).toBe(0);

  // Clicking outside the highlighted row dismisses it into its smooth fade-out state.
  await act(async () => {
    section.querySelector(".section-title")!.dispatchEvent(new window.Event("pointerdown", { bubbles: true }));
  });
  expect(target.hasAttribute("data-link-target")).toBe(false);
  expect(section.getAttribute("data-spotlight")).toBe("fading");
});

test("clicking Background in sidebar search scrolls BackgroundShelf into view and highlights it", async () => {
  const scrolled: string[] = [];
  const original = window.HTMLElement.prototype.scrollIntoView;
  window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
    scrolled.push(this.getAttribute("data-row-key") ?? this.tagName);
  };
  try {
    page = await renderPage({ path: "/settings/general" });
    await changeValue(search(page), "background");
    const bgHit = page.container.querySelector<HTMLButtonElement>(
      '[data-sidebar-search-results] [data-row-key="appearance.background"]',
    );
    expect(bgHit).not.toBeNull();
    await click(bgHit!);
    expect(page.history.location.pathname).toBe("/settings/appearance");
    expect(page.history.location.search).toContain("focus=appearance.background");
    expect(scrolled).toContain("appearance.background");
    const shelf = page.container.querySelector<HTMLElement>('.content [data-row-key="appearance.background"]')!;
    expect(shelf.hasAttribute("data-link-target")).toBe(true);
  } finally {
    window.HTMLElement.prototype.scrollIntoView = original;
  }
});

test("sidebar search indexes Keyboard shortcuts under Keyboard and clicking it lands on the row", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(search(page), "shortcuts");
  expect(resultKeys(page)[0]).toBe("keyboard.shortcuts");
  const hit = page.container.querySelector<HTMLButtonElement>(
    '[data-sidebar-search-results] [data-row-key="keyboard.shortcuts"]',
  );
  expect(hit?.textContent).toBe("Keyboard shortcuts");
  await click(hit!);
  expect(page.history.location.pathname).toBe("/settings/keyboard");
  expect(page.history.location.search).toContain("focus=keyboard.shortcuts");
  const row = page.container.querySelector<HTMLElement>('.content [data-row-key="keyboard.shortcuts"]')!;
  expect(row).not.toBeNull();
  expect(row.hasAttribute("data-link-target")).toBe(true);
});
