import type { AcpmuxRow } from "../model";

export type PermissionGroupsInput = {
  supported?: boolean;
  groups?: readonly { items: readonly { permissionId: string }[] }[];
};

/**
 * Filters permission rows already represented in `permissionGroups` or the standalone
 * `individualPermissionId` card. Returns `rows` verbatim (zero array/Set allocation) when no row
 * needs exclusion, which is the common case on every streamed token.
 */
export function filterPermissionRows(
  rows: AcpmuxRow[],
  groups: PermissionGroupsInput | undefined,
  individualPermissionId: string | undefined,
): AcpmuxRow[] {
  if (!groups?.supported) {
    if (!individualPermissionId) return rows;
    let firstDrop = -1;
    for (let i = 0; i < rows.length; i += 1) {
      if (rows[i]!.permission?.permissionId === individualPermissionId) {
        firstDrop = i;
        break;
      }
    }
    if (firstDrop < 0) return rows;
    const out = rows.slice(0, firstDrop);
    for (let i = firstDrop + 1; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (row.permission?.permissionId !== individualPermissionId) out.push(row);
    }
    return out;
  }

  let groupedIds: Set<string> | undefined;
  const groupList = groups.groups;
  if (groupList && groupList.length > 0) {
    for (let g = 0; g < groupList.length; g += 1) {
      const items = groupList[g]!.items;
      for (let j = 0; j < items.length; j += 1) {
        if (!groupedIds) groupedIds = new Set();
        groupedIds.add(items[j]!.permissionId);
      }
    }
  }

  let firstDrop = -1;
  for (let i = 0; i < rows.length; i += 1) {
    if (!keepPermissionRow(rows[i]!, groupedIds, individualPermissionId)) {
      firstDrop = i;
      break;
    }
  }
  if (firstDrop < 0) return rows;
  const out = rows.slice(0, firstDrop);
  for (let i = firstDrop + 1; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (keepPermissionRow(row, groupedIds, individualPermissionId)) out.push(row);
  }
  return out;
}

function keepPermissionRow(
  row: AcpmuxRow,
  groupedIds: Set<string> | undefined,
  individualPermissionId: string | undefined,
): boolean {
  if (row.kind !== "permission") return true;
  const perm = row.permission;
  if (!perm) return true;
  if (perm.groupId) return false;
  if (groupedIds && perm.permissionId && groupedIds.has(perm.permissionId)) return false;
  if (individualPermissionId && perm.permissionId === individualPermissionId) return false;
  return true;
}
