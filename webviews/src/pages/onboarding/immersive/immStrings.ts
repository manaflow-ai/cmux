import { formatString, type Strings } from "../../shared/i18n";

/** Looks up a localized onboarding key with an English fallback (safe on frame 0 before strings.json resolves). */
export function tr(strings: Strings | undefined, key: string, fallback: string): string {
  if (!strings) return fallback;
  const value = strings.t(key);
  return value === key ? fallback : value;
}

/** Looks up and formats a printf-style localized key (`%@`), falling back to formatted English. */
export function trFormat(strings: Strings | undefined, key: string, fallback: string, ...args: string[]): string {
  if (!strings) return formatString(fallback, args);
  const raw = strings.t(key);
  return raw === key ? formatString(fallback, args) : strings.format(key, ...args);
}
