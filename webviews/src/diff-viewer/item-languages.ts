// Owns the language of each diff item: resolving it once per item, re-resolving after the
// language registry changes, and the languages a highlighter must preload.
import { resolveDiffFileLanguage, resolveDiffPreloadLanguages } from "../diff-language";
import { fileName, type DiffItem } from "../diff-stream";

/// Sets `fileDiff.lang` to the detected language. The language the parser chose and the
/// worker cache key are kept beside it, so a later language change (the host pushed new user
/// languages) detects from the same input and never reads a cached render of the old language.
export function resolveDiffItemLanguage(item: DiffItem): void {
  const diff = item.fileDiff;
  if (diff == null) {
    return;
  }
  if (!("cmuxParsedLanguage" in diff)) {
    diff.cmuxParsedLanguage = diff.lang;
    diff.cmuxBaseCacheKey = diff.cacheKey;
  }
  const lang = resolveDiffFileLanguage(fileName(diff, ""), diff.cmuxParsedLanguage, diff);
  diff.lang = lang;
  if (typeof diff.cmuxBaseCacheKey === "string") {
    diff.cacheKey = `${diff.cmuxBaseCacheKey}:${lang}`;
  }
}

/// The items whose language changed under the current language registry, as new objects.
export function relanguagedItems(items: DiffItem[]): DiffItem[] {
  let result: DiffItem[] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const diff = item.fileDiff;
    if (diff == null) {
      if (result) result.push(item);
      continue;
    }
    const parsedLang = "cmuxParsedLanguage" in diff ? diff.cmuxParsedLanguage : diff.lang;
    const lang = resolveDiffFileLanguage(fileName(diff, ""), parsedLang, diff);
    if (lang === diff.lang) {
      if (result) result.push(item);
      continue;
    }
    if (!result) result = items.slice(0, i);
    const next = { ...item, fileDiff: { ...diff }, version: (item.version ?? 0) + 1 };
    resolveDiffItemLanguage(next);
    result.push(next);
  }
  return result ?? items;
}

export function diffItemPreloadLanguages(item: DiffItem): string[] {
  const diff = item.fileDiff;
  if (diff == null) {
    return [];
  }
  return resolveDiffPreloadLanguages(fileName(diff, ""), diff.lang, diff);
}

const languageSetCache = new WeakMap<readonly string[], Set<string>>();

function languageSetFor(current: readonly string[]): Set<string> {
  let set = languageSetCache.get(current);
  if (!set) {
    set = new Set(current);
    languageSetCache.set(current, set);
  }
  return set;
}

export function mergeLanguages(current: string[], next: readonly string[]): string[] {
  if (next.length === 0) return current;
  const existing = languageSetFor(current);
  let result: string[] | undefined;
  let seen: Set<string> | undefined;
  for (let i = 0; i < next.length; i += 1) {
    const language = next[i]!;
    if (language.trim().length === 0) continue;
    if (!seen) {
      if (existing.has(language)) continue;
      seen = new Set(existing);
      seen.add(language);
      result = current.slice();
      result.push(language);
    } else if (!seen.has(language)) {
      seen.add(language);
      result!.push(language);
    }
  }
  if (result && seen) languageSetCache.set(result, seen);
  return result ?? current;
}

export function mergeItemPreloadLanguages(current: string[], items: readonly DiffItem[]): string[] {
  if (items.length === 0) return current;
  const existing = languageSetFor(current);
  let result: string[] | undefined;
  let seen: Set<string> | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const diff = items[i]!.fileDiff;
    if (diff == null) continue;
    const preloads = resolveDiffPreloadLanguages(fileName(diff, ""), diff.lang, diff);
    for (let j = 0; j < preloads.length; j += 1) {
      const language = preloads[j]!;
      if (language.trim().length === 0) continue;
      if (!seen) {
        if (existing.has(language)) continue;
        seen = new Set(existing);
        seen.add(language);
        result = current.slice();
        result.push(language);
      } else if (!seen.has(language)) {
        seen.add(language);
        result!.push(language);
      }
    }
  }
  if (result && seen) languageSetCache.set(result, seen);
  return result ?? current;
}
