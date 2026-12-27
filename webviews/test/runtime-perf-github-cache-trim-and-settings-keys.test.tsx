import { afterEach, describe, expect, test } from "bun:test";
import { trimConversationCachesForHidden } from "../src/agent-session/acpmux/conversation/hiddenStringCache";
import { createSessionInfoStore } from "../src/agent-session/acpmux/session-info/sessionInfoState";
import { setHatHeight } from "../src/agent-session/acpmux/subagents/trayResize";
import { mentionedRepository, trimGithubReferencesForHidden } from "../src/githubReferences";

function makeCountingStorage(): { store: Storage; sets: number; removes: number } {
  const map = new Map<string, string>();
  const box = { sets: 0, removes: 0 };
  const store: Storage = {
    get length() {
      return map.size;
    },
    clear() {
      map.clear();
    },
    getItem(key: string) {
      return map.get(key) ?? null;
    },
    key(index: number) {
      return Array.from(map.keys())[index] ?? null;
    },
    removeItem(key: string) {
      box.removes += 1;
      map.delete(key);
    },
    setItem(key: string, value: string) {
      box.sets += 1;
      map.set(key, String(value));
    },
  };
  return {
    store,
    get sets() {
      return box.sets;
    },
    get removes() {
      return box.removes;
    },
  };
}

const origLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

afterEach(() => {
  trimGithubReferencesForHidden();
  if (origLocalStorage) Object.defineProperty(globalThis, "localStorage", origLocalStorage);
  else delete (globalThis as Record<string, unknown>).localStorage;
});

describe("githubReferences hidden-tab cache trim", () => {
  test("trimGithubReferencesForHidden and trimConversationCachesForHidden drop retained prose entries", () => {
    trimGithubReferencesForHidden();
    expect(trimGithubReferencesForHidden()).toBe(0);

    expect(mentionedRepository("See manaflow-ai/cmux#1234 for context")).toBe("manaflow-ai/cmux");
    expect(mentionedRepository("Check https://github.com/org/repo/pull/55")).toBe("org/repo");
    expect(mentionedRepository("No repo reference #999 here")).toBeUndefined();

    // Wired into trimConversationCachesForHidden so parked chat pages release up to 16 MB of strings.
    const dropped = trimConversationCachesForHidden();
    expect(dropped).toBeGreaterThanOrEqual(3);
    expect(trimGithubReferencesForHidden()).toBe(0);

    // Recomputes cleanly on demand after trim.
    expect(mentionedRepository("See manaflow-ai/cmux#1234 for context")).toBe("manaflow-ai/cmux");
  });
});

describe("live localStorage write-skip for sessionInfoState and trayResize", () => {
  test("createSessionInfoStore skips redundant setItem/removeItem writes and recovers after clear()", () => {
    const mock = makeCountingStorage();
    const store = createSessionInfoStore(() => mock.store);
    store.bind("chat-1");

    store.setOpen(true);
    const setsAfterFirst = mock.sets;
    expect(setsAfterFirst).toBeGreaterThan(0);

    // Identical write skips setItem.
    store.setOpen(true);
    expect(mock.sets).toBe(setsAfterFirst);

    // External clear + next state change restores storage cleanly.
    mock.store.clear();
    store.setOpen(false);
    expect(mock.sets).toBeGreaterThan(setsAfterFirst);
  });

  test("trayResize setHatHeight skips unchanged writes and redundant removes", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });

    setHatHeight(undefined, true);
    expect(mock.removes).toBe(0);

    setHatHeight(220, true);
    expect(mock.sets).toBe(1);
    setHatHeight(220, true);
    expect(mock.sets).toBe(1);

    mock.store.clear();
    setHatHeight(220, true);
    expect(mock.sets).toBe(2);

    setHatHeight(undefined, true);
    expect(mock.removes).toBe(1);
    setHatHeight(undefined, true);
    expect(mock.removes).toBe(1);
  });
});
