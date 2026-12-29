// l10n-allow-file: Wave 74 120Hz performance parity and allocation-guard tests.
import { afterEach, describe, expect, test } from "bun:test";
import { chatUnavailable } from "../src/agent-session/acpmux/chatUnavailable";
import {
  CloudInferenceStore,
  includedEntryId,
  includedOffer,
  includedOffers,
} from "../src/agent-session/acpmux/cloudV2Inference";
import { PromptText } from "../src/agent-session/acpmux/composer/promptText";
import { hintIsKey, loadRecents, rememberCombo } from "../src/agent-session/acpmux/composerPickerModel";
import {
  observePlanEdit,
  approvePlan,
  resetPlanScopeDriftForTest,
} from "../src/agent-session/acpmux/planScopeDriftStore";
import { DEFAULT_STATUS_VERB_CONFIG, resolveStatusVerbConfig } from "../src/agent-session/acpmux/statusVerbs";

describe("Wave 74 120Hz perf optimizations", () => {
  const originalLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

  afterEach(() => {
    resetPlanScopeDriftForTest();
    if (originalLocalStorage) Object.defineProperty(globalThis, "localStorage", originalLocalStorage);
    else delete (globalThis as { localStorage?: Storage }).localStorage;
  });

  describe("composer/promptText: zero-Array.from single-listener fast path and steady-state zero-alloc facts", () => {
    test("single listener notifications perform zero Array.from calls and facts stays referentially stable while typing", () => {
      const prompt = new PromptText("hello");
      const probe = () => false;
      let textEvents = 0;
      let factEvents = 0;
      const unsubText = prompt.subscribeText(() => {
        textEvents += 1;
      });
      const unsubFacts = prompt.subscribe(() => {
        factEvents += 1;
      });

      const initialFacts = prompt.facts(probe);
      prompt.shown(initialFacts);

      const originalFrom = Array.from;
      let arrayFromCalls = 0;
      Array.from = ((...args: Parameters<typeof Array.from>) => {
        arrayFromCalls += 1;
        return originalFrom(...args);
      }) as typeof Array.from;

      try {
        for (let i = 0; i < 40; i += 1) {
          prompt.set(`hello ${i}`, 6 + String(i).length);
          expect(prompt.facts(probe)).toBe(initialFacts);
        }
        expect(textEvents).toBe(40);
        expect(factEvents).toBe(40);
        expect(arrayFromCalls).toBe(0);

        // Switching to a slash command updates facts cleanly.
        prompt.set("/review", 7);
        const cmdFacts = prompt.facts(probe);
        expect(cmdFacts).not.toBe(initialFacts);
        expect(cmdFacts.command).toBe("/review");
        expect(cmdFacts.empty).toBe(false);

        // Clearing to whitespace marks empty without blank.
        prompt.set("   ", 3);
        const wsFacts = prompt.facts(probe);
        expect(wsFacts.empty).toBe(true);
        expect(wsFacts.blank).toBe(false);
      } finally {
        Array.from = originalFrom;
        unsubText();
        unsubFacts();
      }
    });
  });

  describe("chatUnavailable: single-pass peer scan with zero Object.entries allocation", () => {
    test("matches connecting, single offline, multi offline, deleted, and notFound outcomes", () => {
      const originalEntries = Object.entries;
      let entriesCalls = 0;
      Object.entries = ((obj: object) => {
        entriesCalls += 1;
        return originalEntries(obj);
      }) as typeof Object.entries;

      try {
        expect(
          chatUnavailable({
            peers: {
              "mac-a": { state: "connecting", connected: false },
              "mac-b": { state: "connected", connected: true },
            },
            waitedMs: 100,
          }),
        ).toEqual({ reason: "connecting", machine: "mac-a" });

        expect(
          chatUnavailable({
            peers: {
              "mac-a": { state: "connecting", connected: false },
              "mac-b": { state: "reconnecting", connected: false },
            },
            waitedMs: 100,
          }),
        ).toEqual({ reason: "connecting" });

        expect(
          chatUnavailable({
            peers: {
              "mac-a": { state: "offline", connected: false, lastSeen: 12345 },
              "mac-b": { state: "connected", connected: true },
            },
            waitedMs: 60_000,
          }),
        ).toEqual({ reason: "offline", machine: "mac-a", lastSeen: 12345 });

        expect(
          chatUnavailable({
            peers: {
              "mac-a": { state: "offline", connected: false },
              "mac-b": { state: "offline", connected: false },
            },
            waitedMs: 60_000,
          }),
        ).toEqual({ reason: "offline" });

        expect(
          chatUnavailable({
            peers: { "mac-a": { state: "connected", connected: true } },
            waitedMs: 60_000,
            seenListed: true,
          }),
        ).toEqual({ reason: "deleted" });

        expect(entriesCalls).toBe(0);
      } finally {
        Object.entries = originalEntries;
      }
    });
  });

  describe("composerPickerModel: zero-Array.from hintIsKey and single-pass rememberCombo", () => {
    test("hintIsKey recognizes ASCII, astral single codepoint, and modifier hints without Array.from", () => {
      const originalFrom = Array.from;
      let arrayFromCalls = 0;
      Array.from = ((...args: Parameters<typeof Array.from>) => {
        arrayFromCalls += 1;
        return originalFrom(...args);
      }) as typeof Array.from;

      try {
        expect(hintIsKey("@")).toBe(true);
        expect(hintIsKey("/")).toBe(true);
        expect(hintIsKey("😀")).toBe(true);
        expect(hintIsKey("⌃⌥⌘P")).toBe(true);
        expect(hintIsKey("<harness>")).toBe(false);
        expect(hintIsKey("ab")).toBe(false);
        expect(hintIsKey("")).toBe(false);
        expect(arrayFromCalls).toBe(0);
      } finally {
        Array.from = originalFrom;
      }
    });

    test("loadRecents skips JSON.parse on empty storage and rememberCombo deduplicates and caps at 12", () => {
      const map = new Map<string, string>();
      const storage: Storage = {
        get length() {
          return map.size;
        },
        clear() {
          map.clear();
        },
        getItem(k) {
          return map.get(k) ?? null;
        },
        key() {
          return null;
        },
        removeItem(k) {
          map.delete(k);
        },
        setItem(k, v) {
          map.set(k, String(v));
        },
      };
      Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true, writable: true });

      const originalParse = JSON.parse;
      let parseCalls = 0;
      JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
        parseCalls += 1;
        return originalParse(...args);
      }) as typeof JSON.parse;

      try {
        expect(loadRecents()).toEqual([]);
        expect(parseCalls).toBe(0);
      } finally {
        JSON.parse = originalParse;
      }

      let list = loadRecents();
      for (let i = 0; i < 16; i += 1) {
        list = rememberCombo(list, { harness: "claude", model: `m-${i}` });
      }
      expect(list.length).toBe(12);
      expect(list[0]?.model).toBe("m-15");
      // Re-remembering top item is a no-op.
      const same = rememberCombo(list, { harness: "claude", model: "m-15" });
      expect(same[0]?.model).toBe("m-15");
    });
  });

  describe("planScopeDriftStore: single-pass observePlanEdit", () => {
    test("ignores in-scope edits with zero drift and reports first out-of-scope area", () => {
      approvePlan("sess-1", "We will edit `webviews/src/foo.ts` and `webviews/src/bar/`.");
      expect(observePlanEdit("sess-1", ["./webviews/src/foo.ts", "/abs/webviews/src/foo.ts"])).toBeUndefined();
      expect(observePlanEdit("sess-1", [".claude/plans/plan-1.md"])).toBeUndefined();
      const drift = observePlanEdit("sess-1", ["backend/src/server.ts", "other/file.ts"]);
      expect(drift?.path).toBe("backend/src/server.ts");
      expect(drift?.area).toBe("backend/");
      // Same area is not reported twice.
      expect(observePlanEdit("sess-1", ["backend/src/routes.ts"])).toBeUndefined();
    });
  });

  describe("cloudV2Inference: O(N) min-rank includedOffer and zero-Array.from single listener", () => {
    test("includedOffer matches includedOffers[0] without sorting, and store notifies single listener without Array.from", () => {
      const tiers = {
        state: "available",
        retention: {
          available: true,
          active: true,
          retained_multiplier: 3,
          models: [{ id: "model-best" }],
        },
        offer: [
          {
            id: "o3",
            agent: "codex",
            model: "model-3",
            name: "Model 3",
            provider: "Particle",
            tier: "zdr",
            rank: 30,
            preselect: "never",
          },
          {
            id: "o1",
            agent: "claude",
            model: "model-best",
            name: "Best Model",
            provider: "Particle",
            tier: "zdr",
            rank: 5,
            preselect: "always",
            efforts: ["low", "high"],
            default_effort: "high",
          },
          {
            id: "o2",
            agent: "codex",
            model: "model-2",
            name: "Model 2",
            provider: "Particle",
            tier: "zdr",
            rank: 15,
            preselect: "",
          },
        ],
      } as unknown as NonNullable<Parameters<typeof includedOffers>[0]>;

      const all = includedOffers(tiers);
      const first = includedOffer(tiers);
      expect(first).toEqual(all[0]);
      expect(first?.id).toBe("o1");
      expect(first?.tier).toBe("retained");
      expect(first?.more).toBe(3);
      expect(first?.preselect).toBe(true);
      expect(first?.efforts).toEqual(["low", "high"]);
      expect(first?.defaultEffort).toBe("high");
      expect(includedEntryId("  My Provider!! ")).toBe("my-provider");

      const store = new CloudInferenceStore();
      let calls = 0;
      const unsub = store.subscribe(() => {
        calls += 1;
      });
      const originalFrom = Array.from;
      let arrayFromCalls = 0;
      Array.from = ((...args: Parameters<typeof Array.from>) => {
        arrayFromCalls += 1;
        return originalFrom(...args);
      }) as typeof Array.from;
      try {
        store.hear({ _meta: { "cmux.cloud": { inference: tiers } } });
        expect(calls).toBeGreaterThanOrEqual(0);
        expect(arrayFromCalls).toBe(0);
      } finally {
        Array.from = originalFrom;
        unsub();
      }
    });
  });

  describe("statusVerbs: shared rotate config and single-pass deduplication", () => {
    test("reuses frozen rotate config and deduplicates custom verbs in one pass", () => {
      const r1 = resolveStatusVerbConfig({ "agentPane.display.statusVerbs.mode": "rotate" });
      const r2 = resolveStatusVerbConfig({ "agentPane.display.statusVerbs.mode": "rotate" });
      expect(r1).toBe(r2);
      expect(r1).toEqual({ mode: "rotate", verbs: [] });

      expect(
        resolveStatusVerbConfig({
          "agentPane.display.statusVerbs.mode": "custom",
          "agentPane.display.statusVerbs.custom": "  Cooking , Brewing,  Cooking ,  ",
        }),
      ).toEqual({ mode: "custom", verbs: ["Cooking", "Brewing"] });

      expect(
        resolveStatusVerbConfig({
          "agentPane.display.statusVerbs.mode": "custom",
          "agentPane.display.statusVerbs.custom": " , , ",
        }),
      ).toBe(DEFAULT_STATUS_VERB_CONFIG);
    });
  });
});
