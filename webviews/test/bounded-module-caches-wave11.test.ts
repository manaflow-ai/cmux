import { describe, expect, test } from "bun:test";
import {
  MAX_PAINTS_BY_NAME,
  paintsByNameCacheSizeForTest,
  paintsOnlyForTest,
  resetPaintsByNameCacheForTest,
} from "../src/agent-session/acpmux/conversation/offscreenMotion";
import {
  MAX_AGES_WIDEST,
  agesWidestCacheSizeForTest,
  messageAgeWidest,
  resetAgesWidestCacheForTest,
} from "../src/agent-session/acpmux/conversation/relativeTime";
import {
  MAX_RELATIVE_FORMATS,
  relativeFormatsCacheSizeForTest,
  relativeTime,
  resetRelativeFormatsCacheForTest,
} from "../src/pages/feed/model";
import {
  MAX_DARK_TEMPLATE_CACHE_CHARS,
  MAX_DARK_TEMPLATE_CACHE_ENTRIES,
  darkTemplateCacheStatsForTest,
  resetDarkTemplateCacheForTest,
  writeDarkTemplateCache,
} from "../src/pages/onboarding/browserImportModel";
import {
  MAX_CACHED_STROKES,
  cachedStrokeCountForTest,
  resetStrokeCacheForTest,
  strokeMatches,
} from "../src/ui/keyStyle";

describe("bounded module-level webview caches (wave 11)", () => {
  test("browserImportModel darkTemplateCache bounds entries, UTF-16 chars, and preserves MRU hot keys", () => {
    resetDarkTemplateCacheForTest();
    const hot = "data:image/png;base64,HOT_ICON";
    writeDarkTemplateCache(hot, true);
    for (let i = 0; i < MAX_DARK_TEMPLATE_CACHE_ENTRIES + 40; i += 1) {
      if (i % 50 === 0) expect(darkTemplateCacheStatsForTest().has(hot)).toBe(true);
      writeDarkTemplateCache(`https://icon.example/${i}.png`, i % 2 === 0);
    }
    const afterEntries = darkTemplateCacheStatsForTest();
    expect(afterEntries.entries).toBe(MAX_DARK_TEMPLATE_CACHE_ENTRIES);
    expect(afterEntries.has(hot)).toBe(true);

    // UTF-16 character budget evicts large data URLs so total stays capped.
    resetDarkTemplateCacheForTest();
    const big = "data:image/svg+xml;base64," + "A".repeat(40_000);
    for (let i = 0; i < 12; i += 1) {
      writeDarkTemplateCache(`${big}_${i}`, true);
    }
    const afterChars = darkTemplateCacheStatsForTest();
    expect(afterChars.chars).toBeLessThanOrEqual(MAX_DARK_TEMPLATE_CACHE_CHARS);
    expect(afterChars.entries).toBeLessThan(12);

    // Oversized single URL exceeding budget is never pinned in the cache.
    const huge = "data:image/png;base64," + "X".repeat(MAX_DARK_TEMPLATE_CACHE_CHARS + 1);
    writeDarkTemplateCache(huge, true);
    expect(darkTemplateCacheStatsForTest().has(huge)).toBe(false);
    expect(darkTemplateCacheStatsForTest().chars).toBeLessThanOrEqual(MAX_DARK_TEMPLATE_CACHE_CHARS);
    resetDarkTemplateCacheForTest();
  });

  test("keyStyle strokes cache caps parsed shortcut strings at MAX_CACHED_STROKES", () => {
    resetStrokeCacheForTest();
    const event = { code: "KeyK", key: "k", mods: ["cmd"] as const };
    for (let i = 0; i < MAX_CACHED_STROKES + 100; i += 1) {
      strokeMatches("followLayout", `cmd+unknown_${i}`, event);
    }
    expect(cachedStrokeCountForTest()).toBe(MAX_CACHED_STROKES);
    expect(strokeMatches("followLayout", "cmd+k", event)).toBe(true);
    expect(cachedStrokeCountForTest()).toBe(MAX_CACHED_STROKES);
    resetStrokeCacheForTest();
  });

  test("offscreenMotion paintsByName cache caps animation names at MAX_PAINTS_BY_NAME", () => {
    resetPaintsByNameCacheForTest();
    for (let i = 0; i < MAX_PAINTS_BY_NAME + 50; i += 1) {
      const anim = {
        animationName: `fade-${i}`,
        effect: {
          getKeyframes: () => [{ opacity: 0 }, { opacity: 1 }],
        },
      } as unknown as Animation;
      expect(paintsOnlyForTest(anim)).toBe(true);
    }
    expect(paintsByNameCacheSizeForTest()).toBe(MAX_PAINTS_BY_NAME);
    resetPaintsByNameCacheForTest();
  });

  test("relativeTime agesWidest cache caps locale entries at MAX_AGES_WIDEST", () => {
    resetAgesWidestCacheForTest();
    const locales = [
      "en",
      "en-US",
      "en-GB",
      "en-AU",
      "en-CA",
      "en-NZ",
      "en-IE",
      "en-IN",
      "fr",
      "fr-FR",
      "fr-CA",
      "fr-BE",
      "fr-CH",
      "de",
      "de-DE",
      "de-AT",
      "de-CH",
      "es",
      "es-ES",
      "es-MX",
      "es-AR",
      "es-CO",
      "it",
      "it-IT",
      "pt",
      "pt-BR",
      "pt-PT",
      "nl",
      "nl-NL",
      "nl-BE",
      "pl",
      "pl-PL",
      "sv",
      "sv-SE",
      "da",
      "da-DK",
      "nb",
      "fi",
      "ja",
      "ko",
    ];
    for (const locale of locales) {
      const widest = messageAgeWidest(locale);
      expect(widest.length).toBeGreaterThan(0);
    }
    expect(agesWidestCacheSizeForTest()).toBe(MAX_AGES_WIDEST);
    resetAgesWidestCacheForTest();
  });

  test("feed model relativeFormats cache caps Intl.NumberFormat instances at MAX_RELATIVE_FORMATS", () => {
    resetRelativeFormatsCacheForTest();
    const locales = [
      "en",
      "en-US",
      "en-GB",
      "fr",
      "fr-CA",
      "de",
      "de-AT",
      "es",
      "es-MX",
      "it",
      "pt",
      "pt-BR",
      "nl",
      "pl",
      "sv",
      "da",
      "nb",
      "fi",
      "ja",
      "ko",
    ];
    const now = 1_700_000_000_000;
    const offsetsMs = [10_000, 120_000, 7_200_000, 172_800_000];
    for (const locale of locales) {
      for (const delta of offsetsMs) {
        expect(relativeTime(now - delta, now, locale).length).toBeGreaterThan(0);
      }
    }
    expect(relativeFormatsCacheSizeForTest()).toBe(MAX_RELATIVE_FORMATS);
    resetRelativeFormatsCacheForTest();
  });
});
