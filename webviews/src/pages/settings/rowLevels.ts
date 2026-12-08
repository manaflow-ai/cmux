// How a category's groups show (Lucas's settings overhaul, 2026-11): each row's level
// (rowLevelsData.ts) keeps main rows on the card, puts "more" rows under the card's More Options
// row (MoreOptions.tsx, opening in place) and leaves "hidden" rows off the page (search, the palette,
// the CLI and cmux.json still have them). Small cards merge into one.
import type { CategoryGroup } from "./categories";
import { rowsByKey, type SchemaRow } from "./schema";
import { ROW_LEVELS } from "./rowLevelsData";
import {
  PHASE1_PAGES,
  isPhase1CustomRowKey,
  type Phase1ConditionalSpec,
  type Phase1CustomRowKey,
  type Phase1LeadWidget,
} from "./phase1Overhaul";

export type Phase1GroupEntry = { kind: "schema"; row: SchemaRow } | { kind: "custom"; key: Phase1CustomRowKey };

/** A card as the page draws it: its main rows, the rows behind More Options, and whether
 * it is a merged card that draws no title. */
export type ArrangedGroup = CategoryGroup & {
  more?: SchemaRow[];
  untitled?: boolean;
  leadWidget?: Phase1LeadWidget;
  /** Drawn only while its parent setting has this value (phase1Layout.json `visibleWhen`). */
  visibleWhen?: Phase1ConditionalSpec;
  entries?: readonly Phase1GroupEntry[];
};

export function arrangeGroups(
  categoryId: string,
  groups: readonly CategoryGroup[],
  focus: string | null = null,
): ArrangedGroup[] {
  // Phase 1 pages (General, Updates, Appearance, Sidebar) render exact curated cards in display
  // order with zero More Options drawers; a deep link or search hit for a hidden key still reveals
  // that row in its own card so navigation never lands on an empty page.
  const phase1 = PHASE1_PAGES[categoryId];
  if (phase1) {
    const byKey = new Map<string, SchemaRow>();
    for (const group of groups) {
      for (const row of group.rows) byKey.set(row.key, row);
    }
    const placed = new Set<string>();
    const cards: ArrangedGroup[] = [];
    for (const spec of phase1) {
      const rows: SchemaRow[] = [];
      const entries: Phase1GroupEntry[] = [];
      for (const key of spec.rows) {
        if (isPhase1CustomRowKey(key)) {
          entries.push({ kind: "custom", key });
          continue;
        }
        const row = byKey.get(key) ?? rowsByKey.get(key);
        if (!row) continue;
        placed.add(key);
        rows.push(row);
        entries.push({ kind: "schema", row });
      }
      if (spec.leadWidget === "backgroundShelf") {
        placed.add("appearance.background");
      }
      if (entries.length > 0 || spec.leadWidget) {
        cards.push({
          key: `${categoryId}.${spec.id}`,
          title: { text: spec.title, key: null },
          rows,
          leadWidget: spec.leadWidget,
          visibleWhen: spec.visibleWhen,
          entries,
        });
      }
    }
    if (focus && !placed.has(focus)) {
      const focusedRow = byKey.get(focus);
      if (focusedRow) {
        cards.push({
          key: `${categoryId}.focused`,
          title: focusedRow.group,
          rows: [focusedRow],
        });
      }
    }
    return cards;
  }

  // A link to a hidden row (a search result, Return in search) shows it behind its card's More
  // Options, which the link opens, so the link never lands on a page without its row.
  const level = (row: SchemaRow) => {
    const own = ROW_LEVELS.levels[row.key];
    return own === "hidden" && row.key === focus ? "more" : own;
  };
  const sorted: ArrangedGroup[] = groups.map((group) => ({
    ...group,
    rows: group.rows.filter((row) => !level(row)),
    more: group.rows.filter((row) => level(row) === "more"),
  }));
  const byKey = new Map(sorted.map((group) => [group.key, group]));
  const gone = new Set<string>();
  for (const merge of ROW_LEVELS.merges[categoryId] ?? []) {
    const into = byKey.get(merge.into);
    if (!into) continue;
    for (const key of merge.from) {
      const from = byKey.get(key);
      if (!from || from === into) continue;
      into.rows = [...into.rows, ...from.rows];
      into.more = [...(into.more ?? []), ...(from.more ?? [])];
      gone.add(key);
    }
    if (merge.title === "") into.untitled = true;
    else into.title = { text: merge.title, key: null };
  }
  return sorted.filter((group) => !gone.has(group.key) && (group.rows.length > 0 || (group.more?.length ?? 0) > 0));
}
