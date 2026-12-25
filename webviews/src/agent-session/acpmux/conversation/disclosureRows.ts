/// The motion owner declares every row below the first matching anchor, including
/// unmounted rows. Only allocate the suffix that the transition keeps.
export function disclosureRows(rows: readonly { id: string }[], anchor: string): string[] {
  const at = rows.findIndex((row) => row.id === anchor);
  if (at < 0) return [];
  const ids = new Array<string>(rows.length - at - 1);
  for (let i = at + 1; i < rows.length; i++) ids[i - at - 1] = rows[i]!.id;
  return ids;
}
