// Minute-keyed bounded LRU time formatter for PreviewCard: `hour: "numeric", minute: "2-digit"` is
// invariant within each clock minute, so hovering across rail ticks reuses formatted labels in O(1)
// without allocating `Date` objects or invoking `Intl.DateTimeFormat.format` on every frame.
import { intl } from "../../../ui/intl";

const MAX_TIME_LABEL_CACHE = 256;

let timeFormat: Intl.DateTimeFormat | undefined;
const timeLabelCache = new Map<number, string>();

export function timeLabel(at: number): string {
  let formatter = timeFormat;
  if (!formatter) {
    formatter = intl.DateTimeFormat(undefined, {
      hour: "numeric",
      minute: "2-digit",
    });
    timeFormat = formatter;
  }
  if (!Number.isFinite(at)) return formatter.format(new Date(at));
  const minute = Math.floor(at / 60_000);
  const hit = timeLabelCache.get(minute);
  if (hit !== undefined) {
    // Refresh recency for LRU ordering.
    timeLabelCache.delete(minute);
    timeLabelCache.set(minute, hit);
    return hit;
  }
  const formatted = formatter.format(new Date(at));
  if (timeLabelCache.size >= MAX_TIME_LABEL_CACHE) {
    const oldest = timeLabelCache.keys().next().value;
    if (oldest !== undefined) timeLabelCache.delete(oldest);
  }
  timeLabelCache.set(minute, formatted);
  return formatted;
}

/// Clears the bounded time-label LRU cache (tests).
export function resetTimeLabelCache(): void {
  timeFormat = undefined;
  timeLabelCache.clear();
}
