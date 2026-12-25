import { describe, expect, test } from "bun:test";
import {
  MAX_LOADED_CHAT_UI_FACES,
  chatUiMeasureStack,
  loadedFacesCacheSizeForTest,
  markLoadedFaceForTest,
  resetLoadedFacesForTest,
  type BundledChatFont,
} from "../src/agent-session/acpmux/chatUiFont";
import {
  MAX_PAGE_SPACES,
  pageSpace,
  pageSpacesCountForTest,
  withIsolatedPageSpacesForTest,
} from "../src/agent-session/acpmux/conversation/disclosureStore";
import {
  MAX_NOT_ALLOWLISTED,
  notAllowlistedCountForTest,
  resetNotAllowlistedForTest,
  warnIfNotAllowlistedForTest,
} from "../src/agent-session/acpmux/direct";
import { AcpmuxRpcError } from "../src/agent-session/acpmux/handoff/protocol";
import {
  MAX_PLURAL_RULES,
  pluralRulesCacheSizeForTest,
  resetPluralRulesCacheForTest,
  translateKey,
  type CatalogKey,
} from "../src/agent-session/acpmux/i18n";
import {
  MAX_MOCK_GIT_REPLIES,
  MAX_MOCK_GIT_REPOS,
  mockGitCacheSizesForTest,
  mockGitCommit,
  mockGitStatus,
  resetMockGitCachesForTest,
} from "../src/agent-session/acpmux/mockGit";
import {
  MAX_SHARED_SHAPES,
  resetSharedShapesCacheForTest,
  sharedShapesCacheSizeForTest,
  withSharedShapes,
} from "../src/agent-session/acpmux/sessionPages";
import { resolveDiffViewerAppearance } from "../src/appearance";
import { markdownFenceLanguages } from "../src/diff-language";
import {
  MAX_REGISTERED_CUSTOM_THEME_NAMES,
  registerDiffViewerThemes,
  registeredCustomThemeNamesCountForTest,
  resetRegisteredCustomThemeNamesForTest,
} from "../src/diff-viewer/useRenderDiff";
import { visibleRowSection } from "../src/pages/settings/search";
import { MAX_POPUP_SIZE_STORES, popupSizeStores } from "../src/ui/PopupResize";

describe("bounded module-level webview caches (wave 12)", () => {
  test("chatUiFont loadedFaces caps entries at MAX_LOADED_CHAT_UI_FACES with O(1) LRU", () => {
    resetLoadedFacesForTest();
    try {
      const hot: BundledChatFont = "inter";
      markLoadedFaceForTest(hot);
      expect(chatUiMeasureStack(hot)).toContain("Inter");

      for (let i = 0; i < MAX_LOADED_CHAT_UI_FACES + 40; i += 1) {
        if (i % 16 === 0) expect(chatUiMeasureStack(hot)).toContain("Inter");
        markLoadedFaceForTest(`synthetic-font-${i}` as BundledChatFont);
      }
      expect(loadedFacesCacheSizeForTest()).toBe(MAX_LOADED_CHAT_UI_FACES);
      expect(chatUiMeasureStack(hot)).toContain("Inter");
    } finally {
      resetLoadedFacesForTest();
    }
  });

  test("disclosureStore spaces caps PageSpace instances at MAX_PAGE_SPACES and preserves MRU hot spaces", () => {
    withIsolatedPageSpacesForTest(() => {
      const hot = pageSpace("hot-space");
      const cold = pageSpace("cold-space");
      for (let i = 0; i < MAX_PAGE_SPACES + 40; i += 1) {
        if (i % 16 === 0) expect(pageSpace("hot-space")).toBe(hot);
        pageSpace(`dynamic-space-${i}`);
      }
      expect(pageSpacesCountForTest()).toBe(MAX_PAGE_SPACES);
      expect(pageSpace("hot-space")).toBe(hot);
      expect(pageSpace("cold-space")).not.toBe(cold);
    });
  });

  test("direct notAllowlisted set caps warned methods at MAX_NOT_ALLOWLISTED with O(1) LRU", () => {
    resetNotAllowlistedForTest();
    const originalWarn = console.warn;
    let warnCount = 0;
    console.warn = () => {
      warnCount += 1;
    };
    try {
      const refused = new AcpmuxRpcError({
        code: "transport.method_refused",
        message: "refused",
        data: { origin: "native" },
      });
      warnIfNotAllowlistedForTest("hot.method", refused);
      warnIfNotAllowlistedForTest("hot.method", refused);
      expect(warnCount).toBe(1);

      for (let i = 0; i < MAX_NOT_ALLOWLISTED + 80; i += 1) {
        if (i % 64 === 0) warnIfNotAllowlistedForTest("hot.method", refused);
        warnIfNotAllowlistedForTest(`unlisted.method.${i}`, refused);
      }
      expect(notAllowlistedCountForTest()).toBe(MAX_NOT_ALLOWLISTED);
      const beforeHotRecheck = warnCount;
      warnIfNotAllowlistedForTest("hot.method", refused);
      expect(warnCount).toBe(beforeHotRecheck);
    } finally {
      console.warn = originalWarn;
      resetNotAllowlistedForTest();
    }
  });

  test("i18n pluralRules cache caps Intl.PluralRules entries at MAX_PLURAL_RULES", () => {
    resetPluralRulesCacheForTest();
    const prevStrings = globalThis.__cmuxPaneStrings;
    const key = "backgroundRun.part.commands" as CatalogKey;
    try {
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
      const table = {
        "backgroundRun.part.commands#one": "{n} command",
        "backgroundRun.part.commands#other": "{n} commands",
      } as unknown as Record<CatalogKey, string>;
      globalThis.__cmuxPaneStrings = Object.fromEntries(locales.map((locale) => [locale, table]));
      for (const locale of locales) {
        expect(translateKey(key, { n: 2 }, locale).length).toBeGreaterThan(0);
      }
      expect(pluralRulesCacheSizeForTest()).toBe(MAX_PLURAL_RULES);
    } finally {
      globalThis.__cmuxPaneStrings = prevStrings;
      resetPluralRulesCacheForTest();
    }
  });

  test("mockGit repos and replies caches stay capped at MAX_MOCK_GIT_REPOS and MAX_MOCK_GIT_REPLIES", () => {
    resetMockGitCachesForTest();
    try {
      for (let i = 0; i < MAX_MOCK_GIT_REPOS + 40; i += 1) {
        mockGitStatus(`session-${i}`);
      }
      expect(mockGitCacheSizesForTest().repos).toBe(MAX_MOCK_GIT_REPOS);

      for (let i = 0; i < MAX_MOCK_GIT_REPLIES + 60; i += 1) {
        mockGitCommit("session-hot", { idempotency_key: `k-${i}`, message: `commit ${i}` });
      }
      expect(mockGitCacheSizesForTest().replies).toBe(MAX_MOCK_GIT_REPLIES);

      const replayed = mockGitCommit("session-hot", {
        idempotency_key: `k-${MAX_MOCK_GIT_REPLIES + 59}`,
        message: "ignored",
      }) as { replayed?: boolean };
      expect(replayed.replayed).toBe(true);
    } finally {
      resetMockGitCachesForTest();
    }
  });

  test("sessionPages sharedShapes evicts cold shapes via O(1) LRU instead of freezing at first 64", () => {
    resetSharedShapesCacheForTest();
    try {
      const hotModes = { current: "hot", all: ["hot", "plan"] };
      const hotFirst = withSharedShapes({ sessionId: "hot-1", modes: hotModes });
      for (let i = 0; i < MAX_SHARED_SHAPES + 40; i += 1) {
        if (i % 16 === 0) {
          const hotAgain = withSharedShapes({
            sessionId: `hot-touch-${i}`,
            modes: { current: "hot", all: ["hot", "plan"] },
          });
          expect(hotAgain.modes).toBe(hotFirst.modes);
        }
        withSharedShapes({ sessionId: `s-${i}`, modes: { current: `m-${i}` } });
      }
      expect(sharedShapesCacheSizeForTest()).toBe(MAX_SHARED_SHAPES);

      // A newly arriving shape past MAX_SHARED_SHAPES still deduplicates via LRU eviction.
      const recentA = withSharedShapes({ sessionId: "recent-a", modes: { current: "brand-new" } });
      const recentB = withSharedShapes({ sessionId: "recent-b", modes: { current: "brand-new" } });
      expect(recentB.modes).toBe(recentA.modes);
      expect(sharedShapesCacheSizeForTest()).toBe(MAX_SHARED_SHAPES);
    } finally {
      resetSharedShapesCacheForTest();
    }
  });

  test("useRenderDiff registeredCustomThemeNames caps theme names at MAX_REGISTERED_CUSTOM_THEME_NAMES", () => {
    resetRegisteredCustomThemeNamesForTest();
    try {
      const base = resolveDiffViewerAppearance();
      for (let i = 0; i < MAX_REGISTERED_CUSTOM_THEME_NAMES + 40; i += 1) {
        registerDiffViewerThemes({
          ...base,
          themes: {
            light: { ...base.themes.light, name: `custom-light-${i}` },
            dark: { ...base.themes.dark, name: `custom-dark-${i}` },
          },
        });
      }
      expect(registeredCustomThemeNamesCountForTest()).toBe(MAX_REGISTERED_CUSTOM_THEME_NAMES);
    } finally {
      resetRegisteredCustomThemeNamesForTest();
    }
  });

  test("PopupResize stores caps popup SizeStore pairs at MAX_POPUP_SIZE_STORES with O(1) LRU", () => {
    const hot = popupSizeStores("wave12.hot");
    const cold = popupSizeStores("wave12.cold");
    for (let i = 0; i < MAX_POPUP_SIZE_STORES + 40; i += 1) {
      if (i % 16 === 0) expect(popupSizeStores("wave12.hot")).toBe(hot);
      popupSizeStores(`wave12.dynamic.${i}`);
    }
    expect(popupSizeStores("wave12.hot")).toBe(hot);
    expect(popupSizeStores("wave12.cold")).not.toBe(cold);
  });

  test("static readonly lookup tables preserve language and settings section resolution", () => {
    expect(
      markdownFenceLanguages({
        additionLines: ["```ts\n", "const x = 1;\n", "```\n", "```zsh\n", "echo hi\n", "```\n", "```rust\n"],
      }),
    ).toEqual(["typescript", "shellscript", "rust"]);

    expect(visibleRowSection("nonexistent.setting.key")).toBeNull();
  });
});
