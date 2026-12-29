import React from "react";
import { Icon as CmuxIcon } from "./icons/Icon";
import type { ComposerPlusExtension } from "./composerPlusRegistry";
import { type Translate } from "./i18n";

export type PaletteChoice = {
  id: string;
  name: string;
  description?: string;
  icon?: React.ReactNode;
  hint?: string;
  keywords?: readonly string[];
  /** What Return does to this row, as a verb ("Open", "Run", "Switch to", "Ask Chief"); the row shows it when
   * highlighted under the `verb` and `footer` Return looks. Falls back to the section's verb. */
  verb?: string;
  /** The outcome with its target, read after the Return keycap ("opens “Fix the login bug” in this pane"), for the
   * `footer` look. */
  outcome?: string;
};

export type PaletteSection = {
  title: string;
  choices: PaletteChoice[];
  onPick?: (id: string) => void | "keep" | Promise<void | "keep">;
  /** Return's verb for every row in the section that names none of its own. */
  verb?: string;
};

// Registry rows are actions the user opens from the palette. App commands are the one group whose
// action is execution, so its highlighted-row hint says "Run" while the navigation groups say "Open".
const PALETTE_RETURN_VERBS = {
  tools: "Open",
  apps: "Run",
  sessions: "Open",
  tabs: "Open",
} as const;

/** How the highlighted row says what Return will do before Return (Beyer's P3, pushed past New Tab's ↩):
 * nothing (today), the Return keycap alone, the keycap with a verb, or the keycap and verb with the
 * whole outcome and its target in a quiet line under the list. */
export type PaletteReturnLook = "none" | "keycap" | "verb" | "footer";

// Words a description may add without saying more than the title: articles and the verbs every row means.
const RESTATING_WORDS = new Set(["a", "an", "the", "open", "new", "find", "search", "show", "start", "create"]);
const WORD_SPLIT_RE = /[^\p{L}\p{N}]+/u;
const PALETTE_SECTION_ORDER = ["tools", "apps", "sessions", "tabs"] as const;
const PALETTE_SECTION_TITLE_KEYS: Record<(typeof PALETTE_SECTION_ORDER)[number], string> = {
  tools: "plus.tools",
  apps: "plus.apps",
  sessions: "sidebar.sessions",
  tabs: "newTab.openTabs",
};

const stem = (word: string) => (word.length > 3 && word.endsWith("s") ? word.slice(0, -1) : word);

/** A description that only restates its row's title ("New Browser Tab" / "Open a browser tab"): every word it
 * has is the title's or a word every row means. Such a line is narration (design/menus.md) and can go. */
export function descriptionRestatesName(name: string, description: string | undefined): boolean {
  if (!description) return false;
  const titleParts = name.toLocaleLowerCase().split(WORD_SPLIT_RE);
  const title = new Set<string>();
  for (let i = 0; i < titleParts.length; i += 1) {
    const part = titleParts[i]!;
    if (part) title.add(stem(part));
  }
  const descParts = description.toLocaleLowerCase().split(WORD_SPLIT_RE);
  let count = 0;
  for (let i = 0; i < descParts.length; i += 1) {
    const part = descParts[i]!;
    if (!part) continue;
    count += 1;
    const stemmed = stem(part);
    if (!title.has(stemmed) && !RESTATING_WORDS.has(stemmed)) return false;
  }
  return count > 0;
}

/** The tools and navigation exposed from the same native action catalog as Cmd-P. */
export function paletteSections(
  onAction: (id: string) => void | Promise<void>,
  t: Translate,
  extensions: readonly ComposerPlusExtension[] = [],
): PaletteSection[] {
  if (extensions.length === 0) return [];
  const buckets = new Map<string, ComposerPlusExtension[]>();
  for (let i = 0; i < extensions.length; i += 1) {
    const entry = extensions[i]!;
    let list = buckets.get(entry.section);
    if (!list) {
      list = [];
      buckets.set(entry.section, list);
    }
    list.push(entry);
  }
  const out: PaletteSection[] = [];
  for (let s = 0; s < PALETTE_SECTION_ORDER.length; s += 1) {
    const section = PALETTE_SECTION_ORDER[s]!;
    const entries = buckets.get(section);
    if (!entries || entries.length === 0) continue;
    const choices: PaletteChoice[] = [];
    const byId = new Map<string, ComposerPlusExtension>();
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      byId.set(entry.id, entry);
      choices.push({
        id: entry.id,
        name: entry.name,
        description: entry.description,
        keywords: entry.keywords,
        icon: <CmuxIcon name={entry.icon} size={16} />,
      });
    }
    out.push({
      title: t(PALETTE_SECTION_TITLE_KEYS[section] as Parameters<Translate>[0]),
      verb: PALETTE_RETURN_VERBS[section],
      choices,
      onPick: (id: string) => {
        const entry = byId.get(id);
        if (entry?.action.kind !== "command") return "keep" as const;
        return onAction(entry.action.id);
      },
    });
  }
  return out;
}

function choiceMatchesQuery(choice: PaletteChoice, text: string): boolean {
  if (choice.name.toLocaleLowerCase().includes(text)) return true;
  if (choice.description && choice.description.toLocaleLowerCase().includes(text)) return true;
  const keywords = choice.keywords;
  if (keywords) {
    for (let i = 0; i < keywords.length; i += 1) {
      if (keywords[i]!.toLocaleLowerCase().includes(text)) return true;
    }
  }
  // Cross-field queries like "<name> <description>" still match via the combined fallback when space-separated.
  if (text.includes(" ")) {
    const combined = choice.keywords?.length
      ? `${choice.name} ${choice.description ?? ""} ${choice.keywords.join(" ")}`
      : `${choice.name} ${choice.description ?? ""}`;
    return combined.toLocaleLowerCase().includes(text);
  }
  return false;
}

export function filterPaletteSections(sections: readonly PaletteSection[], query: string): PaletteSection[] {
  const text = query.trim().toLocaleLowerCase();
  const out: PaletteSection[] = [];
  if (!text) {
    for (let i = 0; i < sections.length; i += 1) {
      const section = sections[i]!;
      if (section.choices.length > 0) out.push(section);
    }
    return out;
  }
  for (let i = 0; i < sections.length; i += 1) {
    const section = sections[i]!;
    const matched: PaletteChoice[] = [];
    for (let c = 0; c < section.choices.length; c += 1) {
      const choice = section.choices[c]!;
      if (choiceMatchesQuery(choice, text)) matched.push(choice);
    }
    if (matched.length > 0) out.push({ ...section, choices: matched });
  }
  return out;
}
