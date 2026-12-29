import { describe, expect, test } from "bun:test";
import { sameProjectPalettePage, type ProjectPalettePage } from "../src/agent-session/acpmux/projectPaletteHost";
import {
  dissipateUnread,
  hideUnreadBanner,
  markUnreadRead,
  noteUnreadCount,
  noteUnreadNews,
  noteUnreadSide,
  readUnread,
  resetUnreadForTest,
  sinceDone,
  subscribeUnread,
} from "../src/agent-session/acpmux/conversation/unreadState";
import { setDictationApps } from "../src/agent-session/acpmux/dictationSources";
import { bindMarkdownLook, type LookSource } from "../src/pages/markdown/settings";

describe("Wave 137 120Hz perf optimizations", () => {
  test("sameProjectPalettePage compares structural page fields without JSON.stringify", () => {
    const base: ProjectPalettePage = {
      page: "github",
      title: "GitHub",
      placeholder: "Search repos",
      scope: { label: "Org", icon: "github" },
      query: "cmux",
      rows: [{ id: "r1", label: "manaflow-ai/cmux", icon: "github", status: "ready", enabled: true }],
    };
    expect(sameProjectPalettePage(base, base)).toBe(true);
    expect(sameProjectPalettePage(base, null)).toBe(false);
    expect(
      sameProjectPalettePage(base, {
        ...base,
        scope: { label: "Org", icon: "github" },
        rows: [{ id: "r1", label: "manaflow-ai/cmux", icon: "github", status: "ready", enabled: true }],
      }),
    ).toBe(true);
    expect(
      sameProjectPalettePage(base, {
        ...base,
        rows: [{ id: "r1", label: "manaflow-ai/cmux", icon: "github", status: "ready", enabled: false }],
      }),
    ).toBe(false);
    expect(sameProjectPalettePage(base, { ...base, query: "other" })).toBe(false);
  });

  test("unreadState early no-op guards and COW listeners skip redundant object allocations and notifications", () => {
    resetUnreadForTest();
    let calls = 0;
    let secondCalls = 0;
    let unsub2: (() => void) | undefined;
    const unsub1 = subscribeUnread(() => {
      calls += 1;
      unsub2?.();
    });
    unsub2 = subscribeUnread(() => {
      secondCalls += 1;
    });

    noteUnreadSide("m1", "above");
    const snap1 = readUnread();
    expect(calls).toBe(1);
    expect(secondCalls).toBe(1);

    // Identical state transitions should not notify or allocate a new object
    noteUnreadSide("m1", "above");
    expect(readUnread()).toBe(snap1);
    expect(calls).toBe(1);

    noteUnreadCount("m1", 5);
    const snap2 = readUnread();
    expect(snap2?.count).toBe(5);
    expect(calls).toBe(2);
    noteUnreadCount("m1", 5);
    expect(readUnread()).toBe(snap2);
    expect(calls).toBe(2);

    noteUnreadNews("m1", false);
    const snap3 = readUnread();
    expect(snap3?.quiet).toBe(true);
    noteUnreadNews("m1", false);
    expect(readUnread()).toBe(snap3);

    sinceDone("m1", false);
    dissipateUnread("m1");
    hideUnreadBanner("m1");
    markUnreadRead("m1");
    const snapFinal = readUnread();
    markUnreadRead("m1");
    expect(readUnread()).toBe(snapFinal);

    unsub1();
    resetUnreadForTest();
  });

  test("dictationSources setDictationApps emits cleanly without throwing", () => {
    setDictationApps([{ id: "claude", bundleId: "com.anthropic.claudefordesktop" }]);
    setDictationApps([]);
  });

  test("bindMarkdownLook skips redundant codeTheme callbacks when appearance reference is unchanged", () => {
    const sharedAppearance = { fontSize: 13 };
    let state = {
      phase: "ready",
      look: { settings: {}, themeCSS: "", appearance: sharedAppearance },
    };
    const listeners = new Set<() => void>();
    const store: LookSource = {
      subscribe(fn) {
        listeners.add(fn);
        return () => void listeners.delete(fn);
      },
      getState: () => state,
    };
    const fakeDoc = {
      head: { append() {} },
      documentElement: { dataset: {} as Record<string, string> },
      getElementById: () => ({ id: "s", textContent: "", dataset: {} as Record<string, string> }),
      createElement: () => ({ id: "s", textContent: "", dataset: {} as Record<string, string> }),
    } as unknown as Document;

    let codeThemeCalls = 0;
    const unsub = bindMarkdownLook(
      store,
      {
        codeTheme() {
          codeThemeCalls += 1;
        },
      },
      fakeDoc,
    );
    expect(codeThemeCalls).toBe(0);

    // Same appearance reference and same code theme settings -> no codeTheme callback
    state = { phase: "ready", look: { settings: { fontSize: 16 }, themeCSS: "", appearance: sharedAppearance } };
    for (const fn of listeners) fn();
    expect(codeThemeCalls).toBe(0);

    // Structurally equal new appearance object -> still no codeTheme callback
    state = { phase: "ready", look: { settings: { fontSize: 16 }, themeCSS: "", appearance: { fontSize: 13 } } };
    for (const fn of listeners) fn();
    expect(codeThemeCalls).toBe(0);

    // Actually changed appearance -> triggers codeTheme callback once
    state = { phase: "ready", look: { settings: { fontSize: 16 }, themeCSS: "", appearance: { fontSize: 15 } } };
    for (const fn of listeners) fn();
    expect(codeThemeCalls).toBe(1);

    unsub();
  });
});
