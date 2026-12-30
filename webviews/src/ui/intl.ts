// One Intl formatter per (kind, locales, options), shared by every caller.
//
// Constructing an Intl object resolves the locale, loads its ICU data and compiles a pattern; that costs
// far more than the format() call it is made for (Allegro Tech, "Using ESLint to improve your app's
// performance": https://blog.allegro.tech/2020/08/using-eslint.html). A row that built one per render
// paid it once per row per render. Call `intl.NumberFormat(locale, options)` where you would write
// `new Intl.NumberFormat(locale, options)`; the perf-footguns lint rule `cmux-perf/no-intl-construct`
// points here.
//
// A formatter made without an explicit locale or `timeZone` keeps the defaults it was made with, so the
// whole cache is dropped once a minute: a zone or language change shows within a minute, and the cache
// stays small. `intl.DateTimeFormat().resolvedOptions()` reads the current defaults the same way.

const EPOCH_MS = 60_000;
const LIMIT = 512;

let cache = new Map<string, unknown>();
let epoch = 0;

function localesKeyPart(locales: unknown): string | undefined {
  if (locales === undefined) return "u";
  if (typeof locales === "string") return `s${locales.length}:${locales}`;
  if (Array.isArray(locales)) {
    let out = `a${locales.length}:`;
    for (let i = 0; i < locales.length; i += 1) {
      const item = locales[i];
      if (typeof item !== "string") return undefined;
      out += `${item.length}:${item}`;
    }
    return out;
  }
  return undefined;
}

function flatOptionsKey(options: unknown): string | undefined {
  if (options === null || typeof options !== "object" || Array.isArray(options)) return undefined;
  let out = "";
  const record = options as Record<string, unknown>;
  // Include inherited enumerable options because native Intl constructors read prototype properties.
  for (const k in record) {
    const v = record[k];
    if (v === undefined) continue;
    if (typeof v === "string") out += `${k.length}:${k}=s${v.length}:${v},`;
    else if (typeof v === "number") out += `${k.length}:${k}=n${v},`;
    else if (typeof v === "boolean") out += `${k.length}:${k}=b${v ? 1 : 0},`;
    else return undefined;
  }
  return out;
}

function cached<T>(kind: string, locales: unknown, options: unknown, make: () => T): T {
  const now = Date.now();
  if (now - epoch >= EPOCH_MS || cache.size >= LIMIT) {
    if (cache.size > 0) cache.clear();
    epoch = now;
  }
  // Fast path: undefined/string/string[] locales and primitive-valued options skip JSON.stringify with
  // disjoint, length-prefixed keys (no \u0000 vs \u0000s: vs \u0000a: vs \u0000f: vs \u0000j:).
  let key: string;
  if (options === undefined) {
    if (locales === undefined) {
      key = kind;
    } else if (typeof locales === "string") {
      key = `${kind}\u0000s:${locales}`;
    } else {
      const locPart = localesKeyPart(locales);
      key = locPart !== undefined ? `${kind}\u0000a:${locPart}` : `${kind}\u0000j:${JSON.stringify(locales)}\u0000null`;
    }
  } else {
    const locPart = localesKeyPart(locales);
    const optPart = locPart !== undefined ? flatOptionsKey(options) : undefined;
    if (optPart !== undefined) {
      key = `${kind}\u0000f:${locPart}|${optPart}`;
    } else {
      if (options !== null && typeof options === "object") {
        const proto = Object.getPrototypeOf(options);
        if (proto !== null && proto !== Object.prototype) return make();
      }
      key = `${kind}\u0000j:${JSON.stringify(locales ?? null)}\u0000${JSON.stringify(options)}`;
    }
  }
  let found = cache.get(key) as T | undefined;
  if (found === undefined) {
    found = make();
    cache.set(key, found);
  }
  return found;
}

type Locales = string | readonly string[] | undefined;

export const intl = {
  NumberFormat: (locales?: Locales, options?: Intl.NumberFormatOptions): Intl.NumberFormat =>
    cached("NumberFormat", locales, options, () => new Intl.NumberFormat(locales as string[], options)),
  DateTimeFormat: (locales?: Locales, options?: Intl.DateTimeFormatOptions): Intl.DateTimeFormat =>
    cached("DateTimeFormat", locales, options, () => new Intl.DateTimeFormat(locales as string[], options)),
  RelativeTimeFormat: (locales?: Locales, options?: Intl.RelativeTimeFormatOptions): Intl.RelativeTimeFormat =>
    cached("RelativeTimeFormat", locales, options, () => new Intl.RelativeTimeFormat(locales as string[], options)),
  ListFormat: (locales?: Locales, options?: Intl.ListFormatOptions): Intl.ListFormat =>
    cached("ListFormat", locales, options, () => new Intl.ListFormat(locales as string[], options)),
  PluralRules: (locales?: Locales, options?: Intl.PluralRulesOptions): Intl.PluralRules =>
    cached("PluralRules", locales, options, () => new Intl.PluralRules(locales as string[], options)),
  Collator: (locales?: Locales, options?: Intl.CollatorOptions): Intl.Collator =>
    cached("Collator", locales, options, () => new Intl.Collator(locales as string[], options)),
  Segmenter: (locales?: Locales, options?: Intl.SegmenterOptions): Intl.Segmenter =>
    cached("Segmenter", locales, options, () => new Intl.Segmenter(locales as string[], options)),
  DisplayNames: (locales: Locales, options: Intl.DisplayNamesOptions): Intl.DisplayNames =>
    cached("DisplayNames", locales, options, () => new Intl.DisplayNames(locales as string[], options)),
};

const MAX_DATE_MS = 8.64e15;

/** Format an epoch-ms timestamp with a cached DateTimeFormat, returning "Invalid Date" for
 *  out-of-range or non-finite values just like `new Date(ms).toLocale*String(...)`. */
export function formatDate(ms: number, locales?: Locales, options?: Intl.DateTimeFormatOptions): string {
  if (!Number.isFinite(ms) || Math.abs(Math.trunc(ms)) > MAX_DATE_MS) return "Invalid Date";
  return intl.DateTimeFormat(locales, options).format(ms);
}

/** Tests only: start from an empty cache. */
export function resetIntlCacheForTests(): void {
  cache = new Map();
  epoch = 0;
}
