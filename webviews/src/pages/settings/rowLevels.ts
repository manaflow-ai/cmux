// How a category's groups show (Lucas's settings overhaul, 2026-11): each card shows all its rows
// except "hidden" ones (rowLevelsData.ts), which leave the page (search, the palette, the CLI and
// cmux.json still have them). Small cards merge into one.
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

/** A card as the page draws it: its rows, and whether it is a merged card that draws no title. */
export type ArrangedGroup = CategoryGroup & {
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
  // order; a deep link or search hit for a hidden key still reveals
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

  // A link to a hidden row (a search result, Return in search) shows it in its place on its card,
  // so the link never lands on a page without its row.
  const sorted: ArrangedGroup[] = [];
  const byKey = new Map<string, ArrangedGroup>();
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    const rows: SchemaRow[] = [];
    for (let r = 0; r < group.rows.length; r += 1) {
      const row = group.rows[r]!;
      if (ROW_LEVELS.levels[row.key] !== "hidden" || row.key === focus) rows.push(row);
    }
    const arranged: ArrangedGroup = { ...group, rows };
    sorted.push(arranged);
    byKey.set(arranged.key, arranged);
  }
  const gone = new Set<string>();
  const merges = ROW_LEVELS.merges[categoryId];
  if (merges) {
    for (let m = 0; m < merges.length; m += 1) {
      const merge = merges[m]!;
      const into = byKey.get(merge.into);
      if (!into) continue;
      const targetRows = into.rows as SchemaRow[];
      for (let f = 0; f < merge.from.length; f += 1) {
        const key = merge.from[f]!;
        const from = byKey.get(key);
        if (!from || from === into) continue;
        for (let r = 0; r < from.rows.length; r += 1) targetRows.push(from.rows[r]!);
        gone.add(key);
      }
      if (merge.title === "") into.untitled = true;
      else into.title = { text: merge.title, key: null };
    }
  }
  const out: ArrangedGroup[] = [];
  for (let i = 0; i < sorted.length; i += 1) {
    const group = sorted[i]!;
    if (!gone.has(group.key) && group.rows.length > 0) out.push(group);
  }
  return out;
}
