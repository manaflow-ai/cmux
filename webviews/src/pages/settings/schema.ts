// The settings schema exported from the Swift descriptors (schemas/settings/settings-schema.json).
// The page renders one row per schema row; values come from the daemon (settings.list).
import exported from "../../../../schemas/settings/settings-schema.json";

export type LocalizedText = { text: string; key: string | null };

export type SettingKind =
  | "toggle"
  | "choice"
  | "choice_or_number"
  // A choice, or an object whose only member `url_key` is an http(s) origin (`home.server`).
  | "choice_or_url"
  | "number"
  | "color"
  | "sound"
  | "url"
  | "host_list"
  | "folder_list"
  | "time_range"
  | "theme"
  | "font_family"
  // Free text, empty for none (`files.textEditor`: an app name, bundle ID or app path).
  | "text"
  // Numbers as tokens (`editor.rulers`).
  | "number_list"
  // Keyed values (`browser.siteEngines`: site to engine); `appearance.themeEdits` is the theme
  // studio's and never a row.
  | "string_map"
  // Notification sound rules by id or name (`notifications.sounds.workspaces`): a sound name, or
  // `{sound, volume, events}`. Set from the sidebar menus, the palette and the CLI; never a row.
  | "sound_rules"
  // Ordered choices (`row.choices`) or free-text tokens (`browser.urlsToAlwaysOpenExternally`).
  | "string_list"
  // A nested value of the row's `shape`, a JSON Schema (`sidebar.workspaceRow.lines`: lists of token
  // lists). The daemon checks it and says where a value went wrong (`accepted.problems`).
  | "json";

export type NumberUnit = "points" | "milliseconds" | "seconds" | "minutes" | "days" | "count" | "fraction";

export type NumberRange = { min: number; max: number; step: number; unit: NumberUnit; placeholder: number };

export type Choice = { value: string; title: LocalizedText };

export type SchemaRow = {
  key: string;
  path: string[];
  section: string;
  group: LocalizedText;
  title: LocalizedText;
  /** The long documentation text (docs, MDM manifest, search); the page never shows it. */
  help: LocalizedText | null;
  /** The one short line the page shows under the title; null when the title says it all. */
  summary: LocalizedText | null;
  kind: SettingKind;
  choices?: Choice[];
  /** A string_list of `choices`: true in an order the user picks, false any subset in choice order. */
  ordered?: boolean;
  range?: NumberRange;
  /** choice_or_url: the member that holds the address (`selfHosted`). */
  url_key?: string;
  /** json: the value's JSON Schema (draft 2020-12; cmux-config schema/shape.rs checks it). */
  shape?: { type: "array" | "object" } & Record<string, unknown>;
  default: unknown;
  default_label: LocalizedText | null;
  /** What a list row's empty field shows; null or absent shows none (a host list: its host example). */
  placeholder?: LocalizedText | null;
  keywords: string[];
  agent_settable: boolean;
  kept_on_reset_all: boolean;
  /** The apps that read this key from the shared cmux.json (`cmux-next`, `cmux-browser`). */
  consumers: string[];
  /** Kept off this page although cmux-next reads it; another surface edits it (the sidebar row
   * menu mutes a workspace). Still valid through settings.set. */
  page_hidden: boolean;
  validation: string;
  /** domain:app_id: the app manifest's id pattern (cmux-app.schema.json `properties.id.pattern`). */
  pattern?: string;
  accepts: unknown[];
  refuses: unknown[];
};

export type SchemaSection = { id: string; title: LocalizedText; symbol: string };

/** A group card of the page layout: its title and the keys of its rows, in display order. */
export type PageGroup = { key: string; title: LocalizedText; rows: string[] };

/** A category of the page layout (Swift `SettingsPageLayout`, exported as `page`). */
export type PageCategory = {
  id: string;
  title: LocalizedText;
  symbol: string;
  groups: PageGroup[];
  /** Non-schema cards (`SettingsPageLayout.Card`) drawn before the groups, and after them. */
  lead: string[];
  trail: string[];
  /** The sections whose registry buttons (cmux.settings.section.actions) show at the end. */
  actions: string[];
  /** The section ids (old links, `app settings <section>`) that open this category. */
  aliases: string[];
  /** Shown only in DEV builds (the host says so in `dev_build`); absent means everywhere. */
  dev_only?: boolean;
};

/** A titled run of categories in the page's sidebar (Swift `SettingsPageLayout.SidebarSection`);
 * the lead run (General, Updates) has a null title. */
/** A sidebar section of the export; `collapsed` (More) is drawn closed until opened. */
export type PageSidebarSection = { id: string; title: LocalizedText | null; collapsed?: boolean; categories: string[] };

export type PageLayout = {
  default_category: string;
  categories: PageCategory[];
  /** The sidebar's sections, every category once in category order. */
  sidebar_sections: PageSidebarSection[];
};

type Schema = {
  rows: SchemaRow[];
  sections: SchemaSection[];
  page: PageLayout;
  version: number;
};

const document = exported as unknown as Schema;

const visibleRows: SchemaRow[] = [];
const visibleRowsByKey = new Map<string, SchemaRow>();
const allHostRowsByKey = new Map<string, SchemaRow>();
const rowsBySectionMap = new Map<string, SchemaRow[]>();

for (let i = 0; i < document.rows.length; i += 1) {
  const row = document.rows[i]!;
  allHostRowsByKey.set(row.key, row);
  if (!row.page_hidden && row.consumers.includes("cmux-next")) {
    visibleRows.push(row);
    visibleRowsByKey.set(row.key, row);
    let bucket = rowsBySectionMap.get(row.section);
    if (!bucket) {
      bucket = [];
      rowsBySectionMap.set(row.section, bucket);
    }
    bucket.push(row);
  }
}

/** The page's schema: only keys cmux-next reads and that are not page-hidden. Keys only
 * cmux-browser reads stay valid and documented in the export, but this page shows no control that
 * changes nothing here; page-hidden keys (raw workspace ids) are edited elsewhere. */
export const schema: Schema = {
  ...document,
  rows: visibleRows,
};

export const sections: SchemaSection[] = schema.sections;

const sectionIds = new Set<string>();
for (let i = 0; i < sections.length; i += 1) sectionIds.add(sections[i]!.id);

export const rowsByKey: ReadonlyMap<string, SchemaRow> = visibleRowsByKey;

/** Every row the host accepts a write for, page-hidden ones too (a card writes those itself, as the
 * customize checklist writes `customize.checklist.done`); the mock host validates against it. */
export const hostRowsByKey: ReadonlyMap<string, SchemaRow> = allHostRowsByKey;

export function rowsInSection(section: string): SchemaRow[] {
  const rows = rowsBySectionMap.get(section);
  return rows ? rows.slice() : [];
}

export function isSection(id: string | undefined): id is string {
  return id !== undefined && sectionIds.has(id);
}
