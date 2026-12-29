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
/// Returns `items` unchanged when every item keeps its current language.
export function relanguagedItems(items: DiffItem[]): DiffItem[] {
  let out: DiffItem[] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const diff = item.fileDiff;
    if (diff == null) {
      if (out) out.push(item);
      continue;
    }
    const baseLang = "cmuxParsedLanguage" in diff ? diff.cmuxParsedLanguage : diff.lang;
    const lang = resolveDiffFileLanguage(fileName(diff, ""), baseLang, diff);
    if (lang === diff.lang) {
      if (out) out.push(item);
      continue;
    }
    const nextDiff = { ...diff };
    if (!("cmuxParsedLanguage" in nextDiff)) {
      nextDiff.cmuxParsedLanguage = diff.lang;
      nextDiff.cmuxBaseCacheKey = diff.cacheKey;
    }
    nextDiff.lang = lang;
    if (typeof nextDiff.cmuxBaseCacheKey === "string") {
      nextDiff.cacheKey = `${nextDiff.cmuxBaseCacheKey}:${lang}`;
    }
    if (!out) out = items.slice(0, i);
    out.push({ ...item, fileDiff: nextDiff, version: (item.version ?? 0) + 1 });
  }
  return out ?? items;
}

export function diffItemPreloadLanguages(item: DiffItem): string[] {
  const diff = item.fileDiff;
  if (diff == null) {
    return [];
  }
  return resolveDiffPreloadLanguages(fileName(diff, ""), diff.lang, diff);
}

export function mergeLanguages(current: string[], next: readonly string[]): string[] {
  if (next.length === 0) return current;
  let seen: Set<string> | undefined;
  let out: string[] | undefined;
  for (let i = 0; i < next.length; i += 1) {
    const language = next[i]!;
    if (language.trim().length === 0) continue;
    if (!seen) {
      if (current.includes(language)) continue;
      seen = new Set(current);
      out = current.slice();
    }
    if (!seen.has(language)) {
      seen.add(language);
      out!.push(language);
    }
  }
  return out ?? current;
}

/// Merges preload languages across `items` into `current` without intermediate `flatMap` arrays,
/// preserving `current` by reference when every language is already present.
export function mergeItemLanguages(current: string[], items: readonly DiffItem[]): string[] {
  if (items.length === 0) return current;
  let seen: Set<string> | undefined;
  let out: string[] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const diff = items[i]!.fileDiff;
    if (diff == null) continue;
    const preloads = resolveDiffPreloadLanguages(fileName(diff, ""), diff.lang, diff);
    for (let j = 0; j < preloads.length; j += 1) {
      const language = preloads[j]!;
      if (language.trim().length === 0) continue;
      if (!seen) {
        if (current.includes(language)) continue;
        seen = new Set(current);
        out = current.slice();
      }
      if (!seen.has(language)) {
        seen.add(language);
        out!.push(language);
      }
    }
  }
  return out ?? current;
}
