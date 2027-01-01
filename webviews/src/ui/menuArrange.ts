// The order and icon columns of a page-drawn context menu under the menu-style-v2 experiment
// (menuStyleV2.experiment.ts). Pure: one pass over the rows, no measurement, so its cost grows with
// the rows and nothing else.

/** The fields of a row the arrangement reads (ContextMenu's `ContextMenuItem`). */
export interface ArrangeableRow {
  icon?: unknown;
  destructive?: boolean;
  separatorBefore?: boolean;
}

export interface ArrangedRow<Row> {
  item: Row;
  /** A divider draws above this row: it starts a group that is not the first. */
  separatorBefore: boolean;
  /** The row draws its icon: icons are all-or-none per divider group, so a group where any row has
   *  none draws no icons at all (the native menu's rule, ActionRegistry+ContextMenus styleV2). */
  iconSlot: boolean;
}

/**
 * The rows in their v2 order: the groups between dividers as given, less their destructive rows,
 * which move, in their order, into one last group of their own. A group a move empties drops out,
 * with its divider. A group draws its icons only when every row in it has one.
 */
export function arrangeMenuRows<Row extends ArrangeableRow>(rows: readonly Row[]): ArrangedRow<Row>[] {
  const len = rows.length;
  if (len === 0) return [];
  const groups: Row[][] = [];
  const groupIcons: boolean[] = [];
  let destructive: Row[] | undefined;
  let destructiveIcons = true;
  let splitNext = true;
  for (let i = 0; i < len; i += 1) {
    const row = rows[i]!;
    if (row.separatorBefore) splitNext = true;
    if (row.destructive) {
      if (!destructive) destructive = [];
      destructive.push(row);
      if (!row.icon) destructiveIcons = false;
      continue;
    }
    if (splitNext || groups.length === 0) {
      groups.push([row]);
      groupIcons.push(Boolean(row.icon));
      splitNext = false;
    } else {
      const last = groups.length - 1;
      groups[last]!.push(row);
      if (!row.icon) groupIcons[last] = false;
    }
  }
  const arranged: ArrangedRow<Row>[] = [];
  let groupIndex = 0;
  for (let g = 0; g < groups.length; g += 1) {
    const group = groups[g]!;
    const iconSlot = groupIcons[g]!;
    for (let at = 0; at < group.length; at += 1) {
      arranged.push({ item: group[at]!, separatorBefore: groupIndex > 0 && at === 0, iconSlot });
    }
    groupIndex += 1;
  }
  if (destructive) {
    for (let at = 0; at < destructive.length; at += 1) {
      arranged.push({
        item: destructive[at]!,
        separatorBefore: groupIndex > 0 && at === 0,
        iconSlot: destructiveIcons,
      });
    }
  }
  return arranged;
}

/** Whether a row's `onSelect` returned its work's promise (an async row, menu-row-states). */
export function isThenable(value: unknown): value is PromiseLike<unknown> {
  return (
    (typeof value === "object" || typeof value === "function") &&
    value !== null &&
    typeof (value as { then?: unknown }).then === "function"
  );
}
