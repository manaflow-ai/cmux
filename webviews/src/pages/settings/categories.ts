// The page's navigation (SETTINGS-PAGE-FIRST-PRINCIPLES P2, P4): categories by user task, not by
// scope or by the schema's sections. The layout (categories, group cards, their order and titles) is
// defined once in schemas/settings/source/page-layout.json and exported as the schema's `page`; this
// page and the GPUI client render it from there (layer-ownership.md L5). Routes still accept the schema's section
// ids (`app settings <section>`, `#/settings/rooms`): each category lists them as `aliases`.
import { rowsByKey, schema, type LocalizedText, type SchemaRow } from "./schema";

/** The non-schema parts this page knows how to draw (Swift `SettingsPageLayout.Card`). */
export const CATEGORY_CARDS = [
  "themeStudio",
  "terminalInfo",
  "ghosttyDiagnostics",
  "computerUse",
  "harnesses",
  "spaces",
  "browserProfiles",
  "machines",
  "accounts",
  "agentHarnesses",
  "agentIntegrations",
  "agentCustomization",
  "agentTools",
  "agentSkills",
  "chiefs",
  "advancedInfo",
  "advancedActions",
  "backdrops",
  "mobile",
  "devices",
  "chiefPet",
  "density",
  "textSize",
  "replayIntro",
  "importSuggestions",
  "channels",
  "appUpdate",
  "webUpdates",
  "voiceInput",
  "notices",
  "server",
  "cloudCompute",
  "cloudModels",
  "cloudEnvironments",
  "worktreeSetup",
  "extensions",
  "contextMenus",
  "sharedLinks",
  "archivedWorkspaces",
  "customizeLibrary",
  "looksGallery",
  "customizeProgress",
  "customizeChecklist",
  "tailnet",
  "models",
  "keys",
  "mcpServers",
  "integrationsHub",
  "developerTokens",
  "automationsCloud",
] as const;

/** A non-schema part a category draws (host lists, the theme studio, file actions). */
export type CategoryCard = (typeof CATEGORY_CARDS)[number];

export const isCard = (card: string): card is CategoryCard => (CATEGORY_CARDS as readonly string[]).includes(card);

export type CategoryGroup = { key: string; title: LocalizedText; rows: SchemaRow[] };

export type Category = {
  id: string;
  title: LocalizedText;
  symbol: string;
  groups: CategoryGroup[];
  lead: CategoryCard[];
  trail: CategoryCard[];
  actions: string[];
  /** Shown only in DEV builds (`dev_only` in the schema). */
  devOnly: boolean;
};

function build(): { categories: Category[]; homes: Map<string, { category: string; group: string }> } {
  const homes = new Map<string, { category: string; group: string }>();
  const categories = schema.page.categories.map((category): Category => {
    const groups = category.groups.flatMap((group): CategoryGroup[] => {
      const rows = group.rows.map((key) => rowsByKey.get(key)).filter((row) => row !== undefined);
      if (rows.length === 0) return [];
      for (const row of rows) homes.set(row.key, { category: category.id, group: group.key });
      return [{ key: group.key, title: group.title, rows }];
    });
    return {
      id: category.id,
      title: category.title,
      symbol: category.symbol,
      groups,
      lead: category.lead.filter(isCard),
      trail: category.trail.filter(isCard),
      actions: category.actions,
      devOnly: category.dev_only === true,
    };
  });
  return { categories, homes };
}

const built = build();

export const categories: readonly Category[] = built.categories;

/** A titled run of categories in the sidebar; the lead run (General, Updates) is untitled. A
 * `collapsed` run (More, the last) is drawn closed until opened or until one of its categories shows. */
export type SidebarSection = { id: string; title: LocalizedText | null; collapsed?: boolean; categories: string[] };

/** The sidebar's sections, as the Swift layout exports them. */
export const sidebarSections: readonly SidebarSection[] = schema.page.sidebar_sections;

/** The lead run `window.settingsLeadPages` draws above the layout's sections (untitled, like General's). */
export const LEAD_SECTION_ID = "lead";

/** The sections this build shows, each with its shown categories; a section left empty is dropped.
 * `lead` (`window.settingsLeadPages`, a profile's page order) moves those categories, in its order, into
 * one untitled run above the rest; an id this build does not show, or a repeat, is skipped. */
export function shownSidebarSections(
  devBuild: boolean,
  lead: readonly string[] = [],
): Array<{ section: SidebarSection; categories: Category[] }> {
  const shown = new Map(shownCategories(devBuild).map((category) => [category.id, category]));
  const leading: Category[] = [];
  for (const id of lead) {
    const category = shown.get(id);
    if (!category) continue;
    leading.push(category);
    shown.delete(id);
  }
  const rest = sidebarSections.flatMap((section) => {
    const members = section.categories.flatMap((id) => shown.get(id) ?? []);
    return members.length === 0 ? [] : [{ section, categories: members }];
  });
  if (leading.length === 0) return rest;
  return [
    { section: { id: LEAD_SECTION_ID, title: null, categories: leading.map((c) => c.id) }, categories: leading },
    ...rest,
  ];
}

/** `window.settingsLanding`: the category a bare Settings open (no section in the route) lands on; an
 * empty value, or one this build does not show, is the layout's default category. */
export function landingCategory(value: unknown, devBuild: boolean): string {
  if (typeof value !== "string" || !isCategory(value)) return defaultCategory;
  return shownSection(value, devBuild);
}

/** `window.settingsLeadPages` as a list of ids (anything else is no lead run). */
export function leadPages(value: unknown): readonly string[] {
  return Array.isArray(value) ? value.filter((id): id is string => typeof id === "string") : [];
}

export const LANDING_KEY = "window.settingsLanding";
export const LEAD_PAGES_KEY = "window.settingsLeadPages";

/** The categories this build shows: DEV-only ones (Development) only when `devBuild`. */
export function shownCategories(devBuild: boolean): readonly Category[] {
  return devBuild ? categories : categories.filter((category) => !category.devOnly);
}

/** The category a route shows in this build: a DEV-only one (a deep link, `app settings
 * --section development`, a focused key) opens the default category outside DEV builds. */
export function shownSection(section: string, devBuild: boolean): string {
  return categoryById(section).devOnly && !devBuild ? defaultCategory : section;
}

/** Where each row lives: its category and group. */
export const homes: ReadonlyMap<string, { category: string; group: string }> = built.homes;

export const defaultCategory = schema.page.default_category;

const aliases: ReadonlyMap<string, string> = new Map(
  schema.page.categories.flatMap((category) => category.aliases.map((alias) => [alias, category.id] as const)),
);

export function isCategory(id: string | undefined): id is string {
  return id !== undefined && categories.some((category) => category.id === id);
}

/** The category a route names: a category id, a schema section id (old links), else General. */
export function categoryOf(id: string | undefined): string {
  if (isCategory(id)) return id;
  return (id && aliases.get(id)) || defaultCategory;
}

/** The card a route names inside `category`: a path that is one of its cards and not the category
 * itself (`#/settings/machines` is Accounts' Machines card), or `?focus=card.<card>` (the host's
 * card deep link). The page opens on that card, not the category's top. Null otherwise. */
export function routeCard(
  section: string | undefined,
  focus: string | null | undefined,
  category: string,
): CategoryCard | null {
  // `card.<card>:<N>` is the same card opened again (settingsLinks.ts resolveFocus).
  const named = focus?.startsWith("card.") ? focus.slice("card.".length).split(":")[0] : section;
  if (!named || named === category || !isCard(named)) return null;
  const { lead, trail } = categoryById(category);
  return lead.includes(named) || trail.includes(named) ? named : null;
}

export function categoryById(id: string): Category {
  return categories.find((category) => category.id === id) ?? categories[0]!;
}

/** The rows of a category, in display order. */
export function categoryRows(id: string): SchemaRow[] {
  return categoryById(id).groups.flatMap((group) => group.rows);
}

/** The category `section` opens, checked against where `key`'s row actually lives.
 *
 * A gallery variant or a test that names a section only to show one row has two ways to name the
 * wrong page and no way to notice: a legacy alias opens its category (`personalization` is
 * Appearance's, so it never looks wrong), and a row that moved to another category leaves the old
 * page rendering fine, just without that row. Either way the capture shows the wrong page and the
 * variant's `play` waits for a row that is never drawn. Refused here, with both pages named. */
export function sectionShowing(section: string, key: string): string {
  const home = homes.get(key)?.category;
  if (home === undefined) throw new Error(`settings: no row ${JSON.stringify(key)} to show`);
  const opens = categoryOf(section);
  if (home !== opens)
    throw new Error(
      `settings: section ${JSON.stringify(section)} opens ${JSON.stringify(opens)}, but ` +
        `${JSON.stringify(key)} is on ${JSON.stringify(home)}`,
    );
  return opens;
}
