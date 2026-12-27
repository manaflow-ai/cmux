import { intl } from "./intl";

const EPOCH_MS = 60_000;
let defaultCollator: Intl.Collator | undefined;
let defaultCollatorAt = 0;

/**
 * Fast locale-aware string comparison using a cached default `Intl.Collator`
 * (avoids per-call `String.prototype.localeCompare` overhead inside `.sort()`).
 */
export function compareLocale(a: string, b: string): number {
  if (a === b) return 0;
  const now = Date.now();
  if (!defaultCollator || now - defaultCollatorAt >= EPOCH_MS) {
    defaultCollator = intl.Collator();
    defaultCollatorAt = now;
  }
  return defaultCollator.compare(a, b);
}

/** Tests only: clear cached default collator. */
export function resetCompareLocaleForTests(): void {
  defaultCollator = undefined;
  defaultCollatorAt = 0;
}
