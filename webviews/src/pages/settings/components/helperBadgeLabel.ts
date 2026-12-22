/** A badge's count as the tab's pill reads it: above 99 is "99+". */
export function badgeLabel(count: number): string {
  return count > 99 ? "99+" : String(count);
}
