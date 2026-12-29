// The page's navigation (SETTINGS-PAGE-FIRST-PRINCIPLES P2, P4): categories by user task, not by
// scope or by the schema's sections. The layout (categories, group cards, their order and titles) is
// defined once in schemas/settings/source/page-layout.json and exported as the schema's `page`; this
// page and the GPUI client render it from there (layer-ownership.md L5). Routes still accept the schema's section
// ids (`app settings <section>`, `#/settings/rooms`): each category lists them as `aliases`.
import { rowsByKey, schema, type LocalizedText, type SchemaRow } from "./schema";
import { PHASE1_LAYOUT } from "./phase1Overhaul";
import { releaseFlagOn } from "../../experiments/releaseFlags";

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
  "density",
  "textSize",
  "replayIntro",
  "importSuggestions",
  "channels",
  "appUpdate",
  "webUpdates",
  "notices",
  "server",
  "cloudCompute",
  "billing",
  "cloudModels",
  "cloudEnvironments",
  "environmentVault",
  "worktreeSetup",
  "extensions",
  "helperApps",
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
  "accountDelete",
] as const;

/** A non-schema part a category draws (host lists, the theme studio, file actions). */
export type CategoryCard = (typeof CATEGORY_CARDS)[number];

const CATEGORY_CARD_SET: ReadonlySet<string> = new Set(CATEGORY_CARDS);

export const isCard = (card: string): card is CategoryCard => CATEGORY_CARD_SET.has(card);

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
  const builtCategories: Category[] = [];
  for (const category of schema.page.categories) {
    const groups: CategoryGroup[] = [];
    for (const group of category.groups) {
      const rows: SchemaRow[] = [];
      for (const key of group.rows) {
        const row = rowsByKey.get(key);
        if (row) {
          rows.push(row);
          homes.set(row.key, { category: category.id, group: group.key });
        }
      }
      if (rows.length > 0) groups.push({ key: group.key, title: group.title, rows });
    }
    builtCategories.push({
      id: category.id,
      title: category.title,
      symbol: category.symbol,
      groups,
      lead: category.lead.filter(isCard),
      trail: category.trail.filter(isCard),
      actions: category.actions,
      devOnly: category.dev_only === true,
    });
  }
  return { categories: builtCategories, homes };
}

const built = build();

export const categories: readonly Category[] = built.categories;
const CATEGORY_BY_ID: ReadonlyMap<string, Category> = new Map(categories.map((category) => [category.id, category]));
const ROWS_BY_CATEGORY: ReadonlyMap<string, readonly SchemaRow[]> = new Map(
  categories.map((category) => {
    const rows: SchemaRow[] = [];
    for (let i = 0; i < category.groups.length; i += 1) {
      const groupRows = category.groups[i]!.rows;
      for (let j = 0; j < groupRows.length; j += 1) rows.push(groupRows[j]!);
    }
    return [category.id, rows];
  }),
);

/** A titled run of categories in the sidebar; the lead run (General, Updates) is untitled. A
 * `collapsed` run (More, the last) is drawn closed until opened or until one of its categories shows. */
export type SidebarSection = { id: string; title: LocalizedText | null; collapsed?: boolean; categories: string[] };

/** The sidebar's sections, as the Swift layout exports them. */
export const sidebarSections: readonly SidebarSection[] = schema.page.sidebar_sections;

/** The sections this build shows, each with its shown categories; a section left empty is dropped. */
export function shownSidebarSections(
  devBuild: boolean,
  anyRelease = false,
): Array<{ section: SidebarSection; categories: Category[] }> {
  const shownList = shownCategories(devBuild, anyRelease);
  const shown = new Map<string, Category>();
  for (let i = 0; i < shownList.length; i += 1) {
    const cat = shownList[i]!;
    shown.set(cat.id, cat);
  }
  const order = PHASE1_LAYOUT.sidebarOrder;
  if (order && order.length > 0) {
    const placed = new Set<string>();
    const result: Array<{ section: SidebarSection; categories: Category[] }> = [];
    for (let g = 0; g < order.length; g += 1) {
      const group = order[g]!;
      const members: Category[] = [];
      const memberIds: string[] = [];
      for (let i = 0; i < group.categories.length; i += 1) {
        const rawId = group.categories[i]!;
        const id = rawId === "mcp" ? "mcpServers" : rawId;
        const cat = shown.get(id);
        if (!cat || placed.has(id)) continue;
        placed.add(id);
        members.push(cat);
        memberIds.push(cat.id);
      }
      if (members.length === 0) continue;
      result.push({
        section: {
          id: group.id,
          title: { text: group.label, key: null },
          categories: memberIds,
        },
        categories: members,
      });
    }
    return result;
  }
  const result: Array<{ section: SidebarSection; categories: Category[] }> = [];
  for (let s = 0; s < sidebarSections.length; s += 1) {
    const section = sidebarSections[s]!;
    const members: Category[] = [];
    for (let i = 0; i < section.categories.length; i += 1) {
      const cat = shown.get(section.categories[i]!);
      if (cat) members.push(cat);
    }
    if (members.length > 0) result.push({ section, categories: members });
  }
  return result;
}

/** Categories hidden from the Settings UI (Phase 1 overhaul, Lucas 2026-11-30). */
const HIDDEN_CATEGORIES: ReadonlySet<string> = new Set(["customize", "mcpServers"]);
/** cmux Cloud's categories (Cloud, and Projects: its Environments), and Keys (cmux issue
 *  https://github.com/manaflow-ai/cmux/issues/83832; releaseCards.ts), hidden while cmux Cloud's release flag is off. */
const CLOUD_CATEGORIES: ReadonlySet<string> = new Set(["cloud", "projects", "keys"]);

/** Whether category `id` is hidden now: always for HIDDEN_CATEGORIES, cmux Cloud's while its release flag is off
 *  (unless `anyRelease`: what the page shows with every release flag on, for caches built once). */
export function categoryHidden(id: string, anyRelease = false): boolean {
  return HIDDEN_CATEGORIES.has(id) || (!anyRelease && CLOUD_CATEGORIES.has(id) && !releaseFlagOn("cloudRelease"));
}

/** Hidden categories another page draws: MCP Servers card and its chats switch live on Agents
 * (phase1Layout.json, PHASE1_CARDS), so a link to them opens Agents, not the default category. */
const FOLDED_INTO: Readonly<Record<string, string>> = { mcpServers: "agents" };

/** The page that draws hidden category SECTION, or null when no page does. */
export function foldedInto(section: string): string | null {
  return FOLDED_INTO[section] ?? null;
}

/** The categories this build shows: DEV-only ones (Development) only when `devBuild`, never hidden ones. */
export function shownCategories(devBuild: boolean, anyRelease = false): readonly Category[] {
  return categories.filter((category) => !categoryHidden(category.id, anyRelease) && (devBuild || !category.devOnly));
}

/** The category a route shows in this build: a DEV-only or hidden one (a deep link, `app settings
 * --section development`, a focused key) opens the default category instead of an empty page. */
export function shownSection(section: string, devBuild: boolean): string {
  const category = categoryById(section);
  if (categoryHidden(category.id)) return foldedInto(category.id) ?? defaultCategory;
  return category.devOnly && !devBuild ? defaultCategory : section;
}

/** Where each row lives: its category and group. */
export const homes: ReadonlyMap<string, { category: string; group: string }> = built.homes;

export const defaultCategory = schema.page.default_category;

const aliases: ReadonlyMap<string, string> = (() => {
  const map = new Map<string, string>();
  for (const category of schema.page.categories) {
    for (const alias of category.aliases) map.set(alias, category.id);
  }
  map.set("mcp", "mcpServers");
  return map;
})();

export function isCategory(id: string | undefined): id is string {
  return id !== undefined && CATEGORY_BY_ID.has(id);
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
  let named = section;
  if (focus?.startsWith("card.")) {
    const colon = focus.indexOf(":", 5);
    named = colon === -1 ? focus.slice(5) : focus.slice(5, colon);
  }
  if (!named || named === category || !isCard(named)) return null;
  const { lead, trail } = categoryById(category);
  return lead.includes(named) || trail.includes(named) ? named : null;
}

export function categoryById(id: string): Category {
  return CATEGORY_BY_ID.get(id) ?? categories[0]!;
}

/** The rows of a category, in display order. */
export function categoryRows(id: string): SchemaRow[] {
  const rows = ROWS_BY_CATEGORY.get(id) ?? ROWS_BY_CATEGORY.get(categories[0]!.id)!;
  return rows.slice();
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
