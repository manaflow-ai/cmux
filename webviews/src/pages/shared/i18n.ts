// Page strings come from xcstrings tables (scripts/pages/gen-strings.mjs writes
// `<page>/generated/strings.json`); no string lives only in TypeScript. The page picks the app's
// language from `appLanguages()` (appLanguage.ts): the Language setting's, else
// `navigator.languages`, which WebKit sets from the app's preferred localizations.
import { intl } from "../../ui/intl";
import { appLanguages } from "./appLanguage";

export type StringTable = Record<string, Record<string, string>>;

const RTL_LANGUAGES = new Set(["ar", "fa", "he", "ur", "ps", "sd", "ug", "yi"]);
const ZH_TRAD_RE = /^(hant|tw|hk|mo)$/i;
const PRINTF_TOKEN_RE = /%(?:(\d+)\$)?(?:@|l{0,2}d)|%%/g;

export function isRtlLanguage(language: string): boolean {
  let end = 0;
  while (end < language.length) {
    const code = language.charCodeAt(end);
    if (code === 45 || code === 95) break;
    end += 1;
  }
  return RTL_LANGUAGES.has((end === language.length ? language : language.slice(0, end)).toLowerCase());
}

/** Apple localization code for a BCP 47 language tag, among the codes the table has. */
export function resolveLanguage(tags: readonly string[], available: readonly string[]): string {
  const has = new Set(available);
  for (let i = 0; i < tags.length; i += 1) {
    const raw = tags[i]!;
    const tag = raw.includes("_") ? raw.replaceAll("_", "-") : raw;
    if (has.has(tag)) return tag;
    const dash = tag.indexOf("-");
    const lower = (dash < 0 ? tag : tag.slice(0, dash)).toLowerCase();
    if (lower === "zh") {
      let traditional = false;
      if (dash >= 0) {
        let start = dash + 1;
        while (start <= tag.length) {
          const next = tag.indexOf("-", start);
          const part = next < 0 ? tag.slice(start) : tag.slice(start, next);
          if (ZH_TRAD_RE.test(part)) {
            traditional = true;
            break;
          }
          if (next < 0) break;
          start = next + 1;
        }
      }
      const code = traditional ? "zh-Hant" : "zh-Hans";
      if (has.has(code)) return code;
      continue;
    }
    if (lower === "pt" && has.has("pt-BR")) return "pt-BR";
    if ((lower === "no" || lower === "nn") && has.has("nb")) return "nb";
    if (has.has(lower)) return lower;
  }
  return "en";
}

export interface Strings {
  readonly language: string;
  t(key: string): string;
  /** `t(key)` with printf-style object placeholders (`%@`, `%1$@`) replaced by `args`. A plural
   * string (`key#<category>` in the table, gen-strings.mjs) takes the form the language's plural
   * rules pick for the first argument, its count. */
  format(key: string, ...args: string[]): string;
}

/** Replaces `%@` and the integer specifiers `%d`, `%ld`, `%lld` (in order; `%N$@`, `%N$lld` by
 * position) with `args`; `%%` is a percent sign. A plural catalog string must use an integer
 * specifier, which Xcode's catalog compiler requires of a plural variation. */
export function formatString(text: string, args: readonly string[]): string {
  if (!text.includes("%")) return text;
  let next = 0;
  return text.replace(PRINTF_TOKEN_RE, (match, position: string | undefined) => {
    if (match === "%%") return "%";
    const index = position ? Number(position) - 1 : next++;
    return args[index] ?? "";
  });
}

export function createStrings(table: StringTable, tags: readonly string[] = appLanguages()): Strings {
  const language = resolveLanguage(tags, Object.keys(table));
  followDocumentLanguage(table);
  setDocumentLanguage(language);
  const local = table[language] ?? {};
  const english = table.en ?? {};
  const t = (key: string) => local[key] ?? english[key] ?? key;
  const rules = intl.PluralRules(language);
  // A plural string's text for the count, else the locale's plain text for the key (a catalog that
  // gave this language no plural forms), else English.
  const form = (key: string, args: readonly string[]) => {
    if (!(`${key}#other` in english)) return t(key);
    const plural = `${key}#${rules.select(Number(args[0] ?? 0))}`;
    return local[plural] ?? local[key] ?? english[plural] ?? english[`${key}#other`] ?? key;
  };
  return {
    language,
    t,
    format: (key, ...args) => formatString(form(key, args), args),
  };
}

// A document owns one languagechange listener, shared by every string table on the page.
const documentLanguages = new WeakMap<Document, StringTable>();

/** Updates the page metadata for the locale actually selected by its string catalog. */
export function setDocumentLanguage(language: string): void {
  const root = globalThis.document?.documentElement;
  if (!root) return;
  root.lang = language;
  root.dir = isRtlLanguage(language) ? "rtl" : "ltr";
}

function followDocumentLanguage(table: StringTable): void {
  const doc = globalThis.document;
  if (!doc?.documentElement || documentLanguages.has(doc)) return;
  documentLanguages.set(doc, table);
  doc.defaultView?.addEventListener("languagechange", () => {
    setDocumentLanguage(resolveLanguage(appLanguages(), Object.keys(table)));
  });
}
