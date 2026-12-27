// Synchronous permission and reasoning-effort defaults seeded from Swift Settings (`window.__cmuxNewTabContext.startDefaults`),
// so cold New Tab mounts draw the user's configured permission mode and reasoning effort on frame 0
// without waiting for `_acpmux/start_mode` or `_acpmux/harnesses`.
import {
  type BootStartDefaults,
  familyOf,
  normalizePermissionModeSetting,
  parseBootStartDefaults,
} from "./newtab/bootStartChips";

let seeded: BootStartDefaults | undefined;

export function seedStartDefaults(raw: unknown): void {
  const parsed = parseBootStartDefaults(raw);
  if (parsed) seeded = parsed;
}

export function readSeededStartDefaults(): BootStartDefaults | undefined {
  return seeded;
}

export function seededStartAllowsFullAccess(): boolean | undefined {
  return seeded?.allowsFullAccess;
}

export function seededStartPermissionAsk(): boolean {
  if (!seeded) return false;
  if (seeded.allowsFullAccess === false) return true;
  return normalizePermissionModeSetting(seeded.permissionMode) === "ask";
}

export function seededStartEffort(family: string | undefined, harness: string | undefined): string | undefined {
  if (!seeded?.efforts) return undefined;
  const fam = familyOf(family, harness);
  return (fam ? seeded.efforts[fam] : undefined) ?? (harness ? seeded.efforts[harness.toLowerCase()] : undefined);
}

/** Tests only: clear seeded defaults. */
export function resetStartDefaultsForTests(): void {
  seeded = undefined;
}
