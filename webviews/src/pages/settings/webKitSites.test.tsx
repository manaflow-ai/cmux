// Settings > Browser > Sites Moved to WebKit (browser.learnedWebKitSites): the browser.siteEngines
// sites the router sends to WebKit (Spotify among them) are listed read-only first, the defaults
// labeled Built-in; the person's own sites follow with Remove; Add and Return add a site, and a
// site that is not a host, or one a rule already opens in WebKit, is refused before any write.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, ops, renderCard, rowElement, settle } = await import("./testing");
const { SettingRow } = await import("./components/SettingRow");
const { rowsByKey } = await import("./schema");
const { mockWebKitSites } = await import("./mockProvider");
const { webKitSiteHost } = await import("./editors/webKitSiteHost");
const { t } = await import("./strings");

const KEY = "browser.learnedWebKitSites";
const ENGINES = "browser.siteEngines";

function ruleSites(row: HTMLElement): string[] {
  return [...row.querySelectorAll("[data-webkit-rule]")].map((item) => item.getAttribute("data-webkit-rule")!);
}

function ownSites(row: HTMLElement): string[] {
  return [...row.querySelectorAll("[data-webkit-site]")].map((item) => item.getAttribute("data-webkit-site")!);
}

async function typeAndAdd(row: HTMLElement, text: string, how: "button" | "return"): Promise<void> {
  const input = row.querySelector<HTMLInputElement>("input[data-webkit-new-site]")!;
  await changeValue(input, text);
  if (how === "button") await click(row.querySelector("button[data-webkit-add]")!);
  else await act(async () => input.form!.requestSubmit());
  await settle();
}

test("the router's built-in WebKit sites are listed read-only above the person's sites", async () => {
  const page = await renderCard(<SettingRow row={rowsByKey.get(KEY)!} />, {
    mock: { values: { [KEY]: ["listen.tidal.com"] } },
  });
  const row = rowElement(page.container, KEY);
  // The defaults of browser.siteEngines that open in WebKit, every one, Spotify among them.
  const defaults = rowsByKey.get(ENGINES)!.default as Record<string, string>;
  const webkitDefaults = Object.keys(defaults)
    .filter((site) => defaults[site] === "webkit")
    .sort();
  expect(ruleSites(row)).toEqual(webkitDefaults);
  expect(ruleSites(row)).toContain("spotify.com");
  const spotify = row.querySelector('[data-webkit-rule="spotify.com"]')!;
  expect(spotify.textContent).toContain(t("settingsPage.webKitSites.builtIn"));
  expect(spotify.querySelector("button")).toBeNull();
  // The person's own sites come after them, each removable.
  expect(ownSites(row)).toEqual(["listen.tidal.com"]);
  const items = [...row.querySelectorAll("[data-webkit-rule], [data-webkit-site]")];
  expect(items.at(-1)!.getAttribute("data-webkit-site")).toBe("listen.tidal.com");
  await click(row.querySelector('[data-webkit-site="listen.tidal.com"] button[aria-label^="Remove"]')!);
  expect(ops(page.provider, "cmux.settings.set").at(-1)).toEqual({ key: KEY, value: [] });
  page.unmount();
});

test("the person's own WebKit rules are listed but not as built-in", async () => {
  const page = await renderCard(<SettingRow row={rowsByKey.get(KEY)!} />, {
    mock: {
      values: { [KEY]: [], [ENGINES]: { "spotify.com": "webkit", "example.com": "webkit", "netflix.com": "chromium" } },
    },
  });
  const row = rowElement(page.container, KEY);
  expect(ruleSites(row)).toEqual(["spotify.com", "example.com"]);
  expect(row.querySelector('[data-webkit-rule="spotify.com"] [data-webkit-built-in]')).not.toBeNull();
  expect(row.querySelector('[data-webkit-rule="example.com"] [data-webkit-built-in]')).toBeNull();
  page.unmount();
});

test("Add and Return each add a site, written as the app reads it", async () => {
  const page = await renderCard(<SettingRow row={rowsByKey.get(KEY)!} />, { mock: { values: { [KEY]: [] } } });
  const row = () => rowElement(page.container, KEY);
  expect(row().querySelector("button[data-webkit-add]")!.textContent).toBe(t("settingsPage.add"));
  await typeAndAdd(row(), "https://Listen.Tidal.com/", "button");
  expect(ops(page.provider, "cmux.settings.set").at(-1)).toEqual({ key: KEY, value: ["listen.tidal.com"] });
  await typeAndAdd(row(), "www.deezer.com", "return");
  expect(ops(page.provider, "cmux.settings.set").at(-1)).toEqual({
    key: KEY,
    value: ["listen.tidal.com", "www.deezer.com"],
  });
  expect(ownSites(row())).toEqual(["listen.tidal.com", "www.deezer.com"]);
  expect(row().querySelector<HTMLInputElement>("input[data-webkit-new-site]")!.value).toBe("");
  page.unmount();
});

test("a site that is not a host, or one a rule already opens in WebKit, is refused with no write", async () => {
  const page = await renderCard(<SettingRow row={rowsByKey.get(KEY)!} />, { mock: { values: { [KEY]: [] } } });
  const row = () => rowElement(page.container, KEY);
  await typeAndAdd(row(), "not a site", "button");
  expect(row().querySelector('[role="alert"]')!.textContent).toBe(t("settingsPage.invalidHost"));
  await typeAndAdd(row(), "open.spotify.com", "return");
  expect(row().querySelector('[role="alert"]')!.textContent).toBe(t("settingsPage.webKitSites.alreadyListed"));
  expect(ops(page.provider, "cmux.settings.set")).toEqual([]);
  page.unmount();
});

test("a typed site is stored the way the app reads browser.learnedWebKitSites", () => {
  expect(webKitSiteHost(" Listen.Tidal.com ")).toBe("listen.tidal.com");
  expect(webKitSiteHost("https://www.deezer.com/")).toBe("www.deezer.com");
  expect(webKitSiteHost("*.example.org.")).toBe("example.org");
  for (const bad of ["", "  ", "example.com/path", "a b.com"]) expect(webKitSiteHost(bad)).toBeNull();
});

test("the mock host lists the browser.siteEngines WebKit sites as the app does", () => {
  expect(mockWebKitSites({ "b.example": "webkit", "spotify.com": "webkit", "c.example": "chromium" })).toEqual([
    { site: "spotify.com", built_in: true },
    { site: "b.example", built_in: false },
  ]);
  expect(mockWebKitSites(undefined).every((site) => site.built_in)).toBe(true);
});
