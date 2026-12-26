// P2/P4: every setting the page shows has exactly one home, and every old section route still
// opens the category that holds its rows. Category and group titles are in the page catalog.
import { expect, test } from "bun:test";
import exported from "../../../../schemas/settings/settings-schema.json";
import "./testCatalog";
import { readFileSync } from "node:fs";
import {
  CATEGORY_CARDS,
  categories,
  categoryOf,
  defaultCategory,
  homes,
  shownCategories,
  shownSection,
} from "./categories";
import { hasIcon } from "./icons";
import strings from "./generated/strings.json";
import { PHASE1_LAYOUT } from "./phase1Overhaul";
import { parseLocation } from "./router";
import { schema, sections } from "./schema";

test("every page row has exactly one home", () => {
  const placed = categories.flatMap((category) => category.groups.flatMap((group) => group.rows.map((row) => row.key)));
  expect(placed.length).toBe(new Set(placed).size);
  expect([...new Set(placed)].sort()).toEqual(schema.rows.map((row) => row.key).sort());
  expect(homes.size).toBe(schema.rows.length);
});

// Two layouts place each row: the schema's (page-layout.json, which deep links, the CLI, the docs and
// the GPUI client follow) and the web page's (phase1Layout.json, what the page draws). When they named
// different pages for Borders, a link to it opened Appearance while the page drew it on Tabs and Panes.
// Every row the web page draws is on the page the schema layout homes it on, but for the DEV-only
// Developer page, which also draws two rows the schema keeps on Advanced and Development.
const KNOWN_DRIFT = new Set(["developerTools.appPages", "app.internalDeveloperMode"]);
test("the web page draws every row on the page the schema layout homes it on", () => {
  const drift: string[] = [];
  for (const [page, layout] of Object.entries(PHASE1_LAYOUT.pages)) {
    for (const section of layout.sections) {
      for (const row of section.rows) {
        const home = homes.get(row.key);
        if (home && home.category !== page && !KNOWN_DRIFT.has(row.key))
          drift.push(`${row.key}: drawn on ${page}, homed on ${home.category}`);
      }
    }
  }
  expect(drift).toEqual([]);
});

test("helper source trust is visible under Privacy and Security without developer mode", () => {
  const helpers = PHASE1_LAYOUT.pages.privacy?.sections.find((section) => section.id === "helpers");
  expect(helpers?.visibleWhen).toBeUndefined();
  expect(helpers?.rows.map((row) => row.key)).toContain("helpers.allowedSources");
  expect(homes.get("helpers.allowedSources")?.category).toBe("privacy");
});

// User 2026-12-08: "move Borders to the Panes and Splits area at the bottom".
test("Borders is the last row of Panes and Splits on Tabs and Panes", () => {
  expect(homes.get("appearance.borders")?.category).toBe("tabs");
  const panes = PHASE1_LAYOUT.pages.tabs?.sections.find((section) => section.id === "panes-splits");
  expect(panes?.rows.at(-1)?.key).toBe("appearance.borders");
  const appearance = PHASE1_LAYOUT.pages.appearance?.sections.flatMap((section) => section.rows.map((row) => row.key));
  expect(appearance).not.toContain("appearance.borders");
});

test("Window style is above New panes in Panes and Splits on Tabs and Panes", () => {
  expect(homes.get("appearance.chromeStyle")?.category).toBe("tabs");
  const panes = PHASE1_LAYOUT.pages.tabs?.sections.find((section) => section.id === "panes-splits");
  expect(panes?.rows.slice(0, 2).map((row) => row.key)).toEqual(["appearance.chromeStyle", "layout.newPanePlacement"]);
  const appearance = PHASE1_LAYOUT.pages.appearance?.sections.flatMap((section) => section.rows.map((row) => row.key));
  expect(appearance).not.toContain("appearance.chromeStyle");
});

// In sidebar-section order (user 2026-10-30, "sections"): General, Customize (every customization
// one click away, Leo 2026-11-22) and Updates, then Look and Feel,
// Tools, AI, Interaction, Accounts and Devices, then More, closed until opened (one settings area,
// David Beyer 2026-11-20: Settings felt overwhelming).
test("the categories are the approved ones, in order", () => {
  expect(categories.map((category) => category.id)).toEqual([
    "general",
    "customize",
    "updates",
    // Appearance holds the theme, the background and density; old Theme and Personalization links
    // open it (next tests).
    "appearance",
    // Settings overhaul (2026-11-07): the sidebar and tabs have pages.
    "sidebar",
    "tabs",
    "terminal",
    "editor",
    "browser",
    "chat",
    "agents",
    "chief",
    // Settings > Models: which subscription or key each Cloud thread runs on (model-connections.md).
    "models",
    // Settings > Cloud: what Cloud chats run on and Cloud Workspaces; under AI, next to Models (#69330).
    "cloud",
    // Settings > Projects & Setup: how new Cloud machines start (environments, setup script, variables,
    // secrets, network), its own page (2026-12-04).
    "projects",
    // Settings > Automations: cloud automations, what sets an agent off and what it does (Leo
    // 2026-11-24: "having people be able to set up their own conditions for when autocloud will go off").
    "automations",
    "notifications",
    "keyboard",
    "accounts",
    // Mobile stays its own page (Lucas 2026-11-11).
    "mobile",
    // Devices holds what Server showed, and its old id opens it (next test). It sits under Accounts
    // and Devices, where the join prompt's "Settings > Devices" points (Leo 2026-11-22: "i also
    // couldnt find settings devices control").
    "devices",
    // More: the pages a person opens less often.
    "newTab",
    // Settings > Menus: every right-click menu's arrangement (Customize Menu… opens it).
    "menus",
    "computerUse",
    // Settings > MCP Servers: the services agents use for the person (user 2026-11-18).
    "mcpServers",
    // Settings > Extensions: each installed extension's own declared settings.
    "extensions",
    // Keys: the keys agents keep and ask the person for (design/settings-keys.md).
    "keys",
    // Integrations: the integrations hub, linked accounts agents act through (Leo 2026-11-23: "an
    // aggregator of integrations. linking up things like e.g. stripe so that your agents can refund for you").
    "integrations",
    // Developer: API tokens for scripts, CI and GitHub Actions (Leo 2026-11-25: "Convienient beats all.
    // Just make good ui for it so people flow.").
    "developer",
    "import",
    "privacy",
    "advanced",
    "experimental",
  ]);
});

test("old Theme and Personalization links open Appearance", () => {
  expect(categoryOf("theme")).toBe("appearance");
  expect(categoryOf("personalization")).toBe("appearance");
});

test("Mobile opens its own page, and old Server links open Devices", () => {
  expect(categoryOf("mobile")).toBe("mobile");
  expect(categoryOf("server")).toBe("devices");
});

test('the Development page is cut: its links and rows open Developer (Leo 2026-12-08: "agree development/developer")', () => {
  expect(categoryOf("development")).toBe("developer");
  expect(shownSection("advanced", false)).toBe("advanced");
  expect(homes.get("macScreen.debug.relayOnly")?.category).toBe("developer");
  expect(homes.get("deviceHub.url")?.category).toBe("developer");
  expect(homes.get("app.internalDeveloperMode")?.category).toBe("developer");
  const ids = (devBuild: boolean) => shownCategories(devBuild).map((category) => category.id);
  expect(ids(false)).not.toContain("development");
  expect(ids(true)).not.toContain("development");
  expect(categories.filter((category) => category.devOnly).map((category) => category.id)).toEqual([]);
});

test('Show Feature Tips lives on General, not Updates (Leo 2026-12-08: "agreed updates")', () => {
  expect(homes.get("updates.showFeatureTips")?.category).toBe("general");
});

test("the Customize category is hidden from Settings navigation and redirects to General", () => {
  const ids = (devBuild: boolean) => shownCategories(devBuild).map((category) => category.id);
  expect(ids(false)).not.toContain("customize");
  expect(ids(true)).not.toContain("customize");
  expect(shownSection("customize", false)).toBe(defaultCategory);
  expect(shownSection("customize", true)).toBe(defaultCategory);
});

test("MCP Servers is hidden from navigation and its links open Agents, which draws its card and switch", () => {
  const ids = (devBuild: boolean) => shownCategories(devBuild).map((category) => category.id);
  expect(ids(false)).not.toContain("mcpServers");
  expect(shownSection("mcpServers", false)).toBe("agents");
  expect(shownSection("mcpServers", true)).toBe("agents");
});

test("Devices shows in every build: NIGHTLY and Release use the built-in device hub", () => {
  // Mac Screen's sharing switch, device permissions and relays live only in Settings > Devices.
  const ids = (devBuild: boolean) => shownCategories(devBuild).map((category) => category.id);
  expect(ids(false)).toContain("devices");
  expect(ids(true)).toContain("devices");
  expect(shownSection("devices", false)).toBe("devices");
  expect(shownSection(parseLocation("/settings/devices").section, false)).toBe("devices");
});

test("old section routes and focused keys open the category that holds the row", () => {
  for (const section of sections)
    expect(categories.some((category) => category.id === categoryOf(section.id))).toBe(true);
  expect(parseLocation("/settings/notifications").section).toBe("notifications");
  expect(parseLocation("/settings/general?focus=history.terminalCommands").section).toBe("privacy");
  expect(parseLocation("/settings/nope").section).toBe("general");
});

test.each(["/settings/%", "/settings/%ZZ", "/settings/%E0%A4%A"])(
  "a malformed deep-link section falls back to General without breaking Settings (%s)",
  (href) => {
    expect(parseLocation(href).section).toBe(defaultCategory);
    // A real focused key still resolves to its home even when the section slug is corrupt.
    expect(parseLocation(`${href}?focus=history.terminalCommands`).section).toBe("privacy");
  },
);

test("a valid percent-encoded Settings category still opens normally", () => {
  expect(parseLocation("/settings/%61ppearance").section).toBe("appearance");
});

test("every category and group title is in all locales", () => {
  const catalog = strings as Record<string, Record<string, string>>;
  const keys = categories.flatMap((category) => [
    category.title.key!,
    ...category.groups.map((group) => group.title.key!),
  ]);
  const missing = Object.entries(catalog).flatMap(([locale, table]) =>
    keys.filter((key) => !table[key]).map((key) => `${locale}:${key}`),
  );
  expect(missing).toEqual([]);
});

// Every non-schema card the export names has a renderer here; none is dropped silently.
test("every exported card is one the page draws", () => {
  const page = (exported as { page?: { categories: Array<{ lead: string[]; trail: string[] }> } }).page;
  const cards = (page?.categories ?? []).flatMap((category) => [...category.lead, ...category.trail]);
  expect(cards.length).toBeGreaterThan(0);
  expect(cards.filter((card) => !(CATEGORY_CARDS as readonly string[]).includes(card))).toEqual([]);
});

// Parity: the page draws the layout the Swift schema exports (`page`), nothing it copied by hand.
test("the page renders the exported layout", () => {
  const page = (exported as { page?: { categories: unknown[]; default_category: string } }).page;
  expect(page).toBeDefined();
  expect(
    categories.map((category) => ({
      id: category.id,
      title: category.title,
      symbol: category.symbol,
      lead: category.lead,
      trail: category.trail,
      actions: category.actions,
      groups: category.groups.map((group) => ({
        key: group.key,
        title: group.title,
        rows: group.rows.map((row) => row.key),
      })),
    })),
  ).toEqual(
    // dev_only is the Category's devOnly (checked by the DEV-only test above).
    (page!.categories as Array<Record<string, unknown>>).map(
      ({ aliases: _aliases, dev_only: _devOnly, ...category }) => category,
    ) as never,
  );
});

// Live QA 7c: Mobile's `iphone` (and Import's `square.and.arrow.down`) had no icon, so the sidebar
// drew the General gear for them. Every symbol the layout names, in the exported schema and in the
// layout source it is exported from, has its own icon.
test("every category and section symbol has its own icon", () => {
  const exportedSymbols = [
    ...categories.map((category) => category.symbol),
    ...sections.map((section) => section.symbol),
  ];
  const layout = JSON.parse(
    readFileSync(new URL("../../../../schemas/settings/source/page-layout.json", import.meta.url), "utf8"),
  ) as { sidebar_sections: Array<{ categories: Array<{ symbol: string }> }> };
  const layoutSymbols = layout.sidebar_sections.flatMap((run) => run.categories.map((category) => category.symbol));
  expect(layoutSymbols).toContain("sidebar.left");
  const missing = [...new Set([...exportedSymbols, ...layoutSymbols])].filter((symbol) => !hasIcon(symbol));
  expect(missing).toEqual([]);
});
