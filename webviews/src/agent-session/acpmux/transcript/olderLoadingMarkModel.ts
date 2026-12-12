// When the older history's loading mark (OlderLoadingMark.tsx) mounts. Plain functions and constants
// live here, apart from the component, so a save of OlderLoadingMark.tsx keeps the transcript's state
// (Fast Refresh, scripts/check-refresh-exports.mjs).

/// The box of the spinner over the loaded rows while older ones load (`.acpmux-older-loading`): it
/// shows only where the room held for them has this much space above the first loaded row.
export const OLDER_SPINNER_BOX = 32;

/// Whether the older-history loading spinner should mount above the first loaded row.
/// Never mounts while following at the bottom (a short or collapsed tail leaves room above it where
/// read-ahead may be declined after shedding or still arriving from a Cloud VM) or when the only
/// space above the rows is `footRoom` rather than real older-history reserve.
export function showsOlderLoadingMark({
  canLoadOlder,
  rowCount,
  origin,
  footRoom,
  following,
}: {
  canLoadOlder: boolean;
  rowCount: number;
  origin: number;
  footRoom: number;
  following: boolean;
}): boolean {
  if (!canLoadOlder || rowCount === 0 || following) return false;
  return Math.max(0, origin - footRoom) >= OLDER_SPINNER_BOX;
}
