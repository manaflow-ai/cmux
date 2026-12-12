// Settings > Theme is one card (Leo, 2026-10-19: "why are these different"): the terminal theme and
// the app theme, each with Match System Appearance, then the accent. The schema's App Theme group
// lists the same keys, so the page drew them twice, the second time with a plain "Filter" list and a
// menu for the accent. Every theme choice is now the one ThemePicker, the accent is a swatch popup in
// its style, and every row keeps its Reset slot.
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, fire, ops, renderCard, renderPage, run } = await import("./testing");
const { ThemeStudio } = await import("./components/ThemeStudio");
const { t } = await import("./strings");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const card = (page: Rendered) => page.container.querySelector<HTMLElement>('[data-card="theme"]')!;
const themeRow = (page: Rendered, kind: string) => card(page).querySelector<HTMLElement>(`[data-theme-row="${kind}"]`);
const STUDIO_KEYS = [
  "appearance.theme",
  "appearance.appTheme",
  "appearance.accent",
  "appearance.selection",
  "appearance.themeFile",
];

/** The keys the page wrote (`cmux.settings.set`), in order. */
const setKeys = (page: Rendered) => ops(page.provider, "cmux.settings.set").map((op) => (op as { key: string }).key);

test("the Theme page draws each theme key once, in one card, with no second App Theme group", async () => {
  page = await renderCard(<ThemeStudio />);
  const titles = [...page.container.querySelectorAll(".group-title")].map((title) => title.textContent);
  expect(titles).not.toContain("App Theme");
  for (const key of STUDIO_KEYS) {
    const rows = [...page.container.querySelectorAll(`[data-row-key="${key}"]`)];
    expect(rows.length).toBeGreaterThan(0);
    expect(rows.every((row) => card(page!).contains(row))).toBe(true);
  }
  // The theme card has no plain "Filter" list; Appearance's other cards may draw one.
  expect(card(page).querySelector(".domain-button")).toBeNull();
  // One Match System Appearance, the terminal theme, then the app theme, then the accent, then Open Theme File.
  expect([...card(page).querySelectorAll("[data-theme-row]")].map((row) => row.getAttribute("data-theme-row"))).toEqual(
    ["match", "single", "app", "accent", "themeFileOpen"],
  );
});

test("every popup is the same fixed-width button, and no row has a Reset button", async () => {
  page = await renderCard(<ThemeStudio />);
  const buttons = [...card(page).querySelectorAll("[data-theme-picker], [data-accent-picker]")];
  expect(buttons.length).toBe(3);
  for (const button of buttons) expect(button.classList.contains("theme-button")).toBe(true);
  await run(() => page!.store.set("appearance.accent", "blue"));
  expect(card(page).querySelector(".reset-slot, [data-reset]")).toBeNull();
});

test("the accent is a swatch popup: each choice has its swatch, the check is on the right, a pick writes it", async () => {
  page = await renderCard(<ThemeStudio />, { mock: { values: { "appearance.theme": "Dracula" } } });
  const button = themeRow(page, "accent")!.querySelector<HTMLElement>("[data-accent-picker]")!;
  expect(button.textContent).toContain(t("settings.choice.accent.neutral"));
  expect(button.querySelector("[data-accent-swatch]")?.getAttribute("style")).toContain("background");
  await click(button);
  const options = [...document.querySelectorAll<HTMLElement>("[data-accent-option]")];
  expect(options.map((option) => option.getAttribute("data-accent-option"))).toEqual([
    "neutral",
    "theme",
    "art",
    "red",
    "green",
    "yellow",
    "blue",
    "magenta",
    "cyan",
  ]);
  for (const option of options) expect(option.querySelector("[data-accent-swatch]")).not.toBeNull();
  // Art Color's hue comes from the art: a wheel, not a color of the theme.
  expect(document.querySelector('[data-accent-option="art"] [data-accent-art]')).not.toBeNull();
  // Red is Dracula's red, made to meet contrast; it differs from Neutral's.
  const swatch = (value: string) =>
    document.querySelector<HTMLElement>(`[data-accent-option="${value}"] [data-accent-swatch]`)!.style.background;
  expect(swatch("red")).not.toBe(swatch("neutral"));
  // Only the chosen row has the check, as its row's last element.
  const checked = options.filter((option) => option.querySelector(".theme-option-check"));
  expect(checked.map((option) => option.getAttribute("data-accent-option"))).toEqual(["neutral"]);
  expect(checked[0]!.querySelector(".theme-option-row > :last-child")?.classList.contains("theme-option-check")).toBe(
    true,
  );
  await fire(document.querySelector('[data-accent-option="blue"]')!, "mousedown");
  expect(ops(page.provider, "cmux.settings.set").at(-1)).toEqual({ key: "appearance.accent", value: "blue" });
  expect(button.textContent).toContain(t("settings.choice.accent.blue"));
});

test("one Match System Appearance drives both themes; an app theme that follows the terminal's has no pair to set", async () => {
  page = await renderCard(<ThemeStudio />);
  const matchSwitch = () => themeRow(page!, "match")!.querySelector<HTMLButtonElement>("[role=switch]")!;
  expect(document.body.textContent).not.toContain(t("settingsPage.theme.appFollowsTerminal"));
  expect(page.container.textContent!.split(t("settingsPage.theme.matchSystem")).length).toBe(2);
  // The app theme follows the terminal theme: the switch writes the terminal pair only.
  await click(matchSwitch());
  expect(setKeys(page)).toEqual(["appearance.theme"]);
  expect(themeRow(page, "app")).not.toBeNull();
});

test("Match System Appearance on sets both pairs; it reads on when either is a pair and off clears both", async () => {
  page = await renderCard(<ThemeStudio />, {
    mock: { values: { "appearance.theme": "Dracula", "appearance.appTheme": "Gruvbox Dark" } },
  });
  const matchSwitch = () => themeRow(page!, "match")!.querySelector<HTMLButtonElement>("[role=switch]")!;
  expect(matchSwitch().getAttribute("aria-checked")).toBe("false");
  await click(matchSwitch());
  expect([...setKeys(page)].sort((x, y) => x.localeCompare(y))).toEqual(["appearance.appTheme", "appearance.theme"]);
  expect(themeRow(page, "light")).not.toBeNull();
  expect(themeRow(page, "app-light")).not.toBeNull();
  // Only the app theme a pair: the switch reads on; Off sets the app theme to one theme and leaves the terminal's.
  await run(() => page!.store.set("appearance.theme", "Dracula"));
  expect(matchSwitch().getAttribute("aria-checked")).toBe("true");
  const before = ops(page.provider, "cmux.settings.set").length;
  await click(matchSwitch());
  expect(ops(page.provider, "cmux.settings.set").slice(before)).toEqual([
    { key: "appearance.appTheme", value: expect.not.stringContaining(":") },
  ]);
});

test("a theme row in search results is the Theme section's picker, not a plain list", async () => {
  page = await renderPage({ path: "/settings/general" });
  await changeValue(page.container.querySelector<HTMLInputElement>("[data-settings-search]")!, "app theme");
  const row = page.container.querySelector<HTMLElement>('[data-search-results] [data-row-key="appearance.appTheme"]')!;
  expect(row.querySelector("[data-theme-picker]")?.textContent).toContain(t("settings.default.followTerminal"));
  expect(row.querySelector(".domain-button")).toBeNull();
  await click(row.querySelector("[data-theme-picker]")!);
  expect(document.querySelector(".theme-popover input")?.getAttribute("placeholder")).toBe(
    t("settingsWindow.themeSearch"),
  );
  expect(document.querySelector(".theme-count")).not.toBeNull();
});

test("?focus= on a theme key reveals its row in the card", async () => {
  page = await renderCard(<ThemeStudio focus="appearance.accent" />);
  expect(document.activeElement?.closest('[data-theme-row="accent"]')).not.toBeNull();
});

test("Back to the same ?focus= reveals the row again after a route without it", async () => {
  page = await renderPage({ path: "/settings/appearance?focus=appearance.accent" });
  expect(document.activeElement?.closest('[data-row-key="appearance.accent"]')).not.toBeNull();
  (document.activeElement as HTMLElement | null)?.blur();
  await run(() => page!.history.push("/settings/appearance"));
  expect(document.activeElement?.closest('[data-row-key="appearance.accent"]')).toBeNull();
  await run(() => page!.history.push("/settings/appearance?focus=appearance.accent"));
  expect(document.activeElement?.closest('[data-row-key="appearance.accent"]')).not.toBeNull();
});

test("search-result theme pickers draw the default choice's colors, not an empty circle", async () => {
  page = await renderPage({ path: "/settings/general" });
  for (const [query, key] of [
    ["terminal theme", "appearance.theme"],
    ["app theme", "appearance.appTheme"],
  ] as const) {
    await changeValue(page.container.querySelector<HTMLInputElement>("[data-settings-search]")!, query);
    const button = page.container.querySelector<HTMLElement>(
      `[data-search-results] [data-row-key="${key}"] [data-theme-picker]`,
    )!;
    expect(button.querySelector(".theme-ball")).not.toBeNull();
    expect(button.querySelector(".theme-ball-empty")).toBeNull();
  }
});

test("a pick on one side of the app pair keeps the other side; Match off goes back to one theme", async () => {
  page = await renderCard(<ThemeStudio />, {
    mock: { values: { "appearance.appTheme": "light:GitHub Light,dark:Dracula" } },
  });
  await click(themeRow(page, "app-light")!.querySelector("[data-theme-picker]")!);
  // Past a menu's worth of themes the picker mounts only the rows in view, as divs, not li (#46242).
  await click(document.querySelector('[data-theme-option="Solarized Light"]')!.closest(".ui-combobox-item")!);
  expect(ops(page.provider, "cmux.settings.set").at(-1)).toEqual({
    key: "appearance.appTheme",
    value: "light:Solarized Light,dark:Dracula",
  });
  await click(themeRow(page, "match")!.querySelector("[role=switch]")!);
  expect(ops(page.provider, "cmux.settings.set").at(-1)).toEqual({
    key: "appearance.appTheme",
    value: expect.not.stringContaining(":"),
  });
  expect(themeRow(page, "app")).not.toBeNull();
});

test("a managed app theme pair says why its controls are off", async () => {
  page = await renderCard(<ThemeStudio />, {
    mock: {
      managed: {
        "appearance.appTheme": {
          value: "light:GitHub Light,dark:Dracula",
          source: "profile",
          reason: "Set by your organization",
        },
      },
    },
  });
  // A pair draws no single app row: the Light row carries the key's managed reason, and both sides are off.
  expect(themeRow(page, "app")).toBeNull();
  expect(themeRow(page, "app-light")!.querySelector("[data-managed-reason]")).not.toBeNull();
  expect(themeRow(page, "app-light")!.querySelector<HTMLButtonElement>("[data-theme-picker]")!.disabled).toBe(true);
  expect(themeRow(page, "app-dark")!.querySelector<HTMLButtonElement>("[data-theme-picker]")!.disabled).toBe(true);
});

test("the Reset command on a focused appearance accent row resets its key", async () => {
  page = await renderPage({ path: "/settings/appearance", mock: { values: { "appearance.accent": "blue" } } });
  page.container.querySelector<HTMLElement>('[data-row-key="appearance.accent"] :is(button, select, input)')!.focus();
  await run(() => page!.provider.sendCommand("reset"));
  expect(ops(page.provider, "cmux.settings.reset")).toEqual([{ key: "appearance.accent" }]);
});

test("?focus= on a paired theme lands on its Light row, once: a later Match switch keeps the focus", async () => {
  page = await renderCard(<ThemeStudio focus="appearance.theme" />, {
    mock: { values: { "appearance.theme": "light:GitHub Light,dark:Dracula" } },
  });
  expect(document.activeElement?.closest('[data-theme-row="light"]')).not.toBeNull();
  const toggle = themeRow(page, "match")!.querySelector<HTMLElement>("[role=switch]")!;
  toggle.focus();
  await click(toggle);
  expect(themeRow(page, "single")).not.toBeNull();
  expect(document.activeElement).toBe(toggle);
});

// The schema's App Theme group was the only place these keys showed a settings-file notice, a
// managed reason or a refused write; the card's rows show them as every SettingRow does.
test("the card's rows show the key's notice, managed reason and refused write", async () => {
  page = await renderCard(<ThemeStudio />, {
    mock: {
      diagnostics: [{ path: "appearance.theme", message: "theme must be a string" }],
      managed: { "appearance.appTheme": { value: "Dracula", source: "profile", reason: "Set by your organization" } },
    },
  });
  expect(themeRow(page, "match")!.querySelector("[data-notice]")?.textContent).toContain("theme must be a string");
  expect(themeRow(page, "single")!.querySelector("[data-notice]")).toBeNull();
  expect(themeRow(page, "app")!.querySelector("[data-managed-reason]")).not.toBeNull();
  expect(themeRow(page, "app")!.hasAttribute("data-managed")).toBe(true);
  await run(() => page!.store.set("appearance.accent", "not-an-accent"));
  expect(themeRow(page, "accent")!.querySelector(".row-error")).not.toBeNull();
});

// Leo, 2026-10-20: "you should also be able to star themes and pick from them and maybe even be able
// to have them rotate". Every theme picker shares appearance.favoriteThemes.
test("a row's star stars the theme without picking it, and starred themes list first under their heading", async () => {
  page = await renderCard(<ThemeStudio />, { mock: { values: { "appearance.theme": "Dracula" } } });
  await click(themeRow(page, "single")!.querySelector("[data-theme-picker]")!);
  const star = document.querySelector<HTMLButtonElement>('[data-theme-star="Solarized Light"]')!;
  expect(star.getAttribute("aria-pressed")).toBe("false");
  expect(star.getAttribute("aria-label")).toBe(t("settingsPage.theme.star", "Solarized Light"));
  expect(document.querySelector(".theme-group-heading")).toBeNull();
  await fire(star, "mousedown");
  await click(star);
  expect(ops(page.provider, "cmux.settings.set")).toEqual([
    { key: "appearance.favoriteThemes", value: ["Solarized Light"] },
  ]);
  // The list stays open and nothing was picked.
  expect(document.querySelector(".theme-popover input")).not.toBeNull();
  const rows = [...document.querySelectorAll<HTMLElement>("[data-theme-option]")];
  expect(rows[0]!.dataset.themeOption).toBe("Solarized Light");
  expect(rows[0]!.hasAttribute("data-starred-row")).toBe(true);
  expect(rows[0]!.querySelector(".theme-group-heading")?.textContent).toBe(t("settingsPage.theme.starred"));
  expect(rows[1]!.hasAttribute("data-starred-row")).toBe(false);
  expect(rows[1]!.querySelector(".theme-group-heading")?.textContent).toBe(t("settingsPage.theme.allThemes"));
  const starred = document.querySelectorAll<HTMLButtonElement>('[data-theme-star="Solarized Light"]');
  expect([...starred].map((button) => button.getAttribute("aria-pressed"))).toEqual(["true", "true"]);
  // A pick from the starred group writes the theme itself.
  // Past a menu's worth of themes the picker mounts only the rows in view, as divs, not li (#46242).
  await click(rows[0]!.closest(".ui-combobox-item")!);
  expect(ops(page.provider, "cmux.settings.set").at(-1)).toEqual({ key: "appearance.theme", value: "Solarized Light" });
  // The last star off resets the key.
  await click(themeRow(page, "single")!.querySelector("[data-theme-picker]")!);
  await click(document.querySelector("[data-starred-row] [data-theme-star]")!);
  expect(ops(page.provider, "cmux.settings.reset").at(-1)).toEqual({ key: "appearance.favoriteThemes" });
});

test("Cmd-S stars the highlighted row", async () => {
  page = await renderCard(<ThemeStudio />);
  await click(themeRow(page, "single")!.querySelector("[data-theme-picker]")!);
  const input = document.querySelector<HTMLInputElement>(".theme-popover input")!;
  await changeValue(input, "Solarized Light");
  await fire(input, "keydown", { key: "ArrowDown" });
  await fire(input, "keydown", { key: "s", metaKey: true });
  expect(ops(page.provider, "cmux.settings.set")).toEqual([
    { key: "appearance.favoriteThemes", value: ["Solarized Light"] },
  ]);
});

test("Rotate Starred Themes shows once a theme is starred, and works from two", async () => {
  const rotate = (page: Rendered) =>
    card(page).querySelector<HTMLElement>('[data-row-key="appearance.rotateFavoriteThemes"]');
  const control = (page: Rendered) =>
    rotate(page)!.querySelector<HTMLButtonElement>(".row-control input, .row-control button, .row-control select")!;
  page = await renderCard(<ThemeStudio />);
  expect(rotate(page)).toBeNull();
  expect(page.container.querySelector('[data-row-key="appearance.favoriteThemes"]')).toBeNull();
  page.unmount();
  page = await renderCard(<ThemeStudio />, { mock: { values: { "appearance.favoriteThemes": ["Dracula"] } } });
  expect(rotate(page)).not.toBeNull();
  expect(control(page).disabled).toBe(true);
  await run(() => page!.store.set("appearance.favoriteThemes", ["Dracula", "Nord"]));
  expect(control(page).disabled).toBe(false);
  // Drawn once, in the card: the schema's App Theme group draws no second copy.
  expect(page.container.querySelectorAll('[data-row-key="appearance.rotateFavoriteThemes"]').length).toBe(1);
});
