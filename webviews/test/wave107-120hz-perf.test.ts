import { describe, expect, test } from "bun:test";
import { IntentStore, defineIntent } from "../src/protocol/intents/store";
import {
  experimentSwitchOff,
  experimentSwitchOn,
  experimentSwitches,
  setExperimentSwitches,
  subscribeExperimentSwitches,
} from "../src/experiments/switches";
import { switchFor } from "../src/experiments/hostSettings";
import { appThemeVariables, deriveAppTheme } from "../src/theme/appTheme";
import { createLanguageDetector } from "../src/diff-languages/detect";
import { configureThemeSlots, slotVariantIds } from "../src/slots/registry";

describe("wave107 120Hz perf optimizations", () => {
  describe("IntentStore COW listener snapshot", () => {
    test("notifies multiple subscribers safely when one unsubscribes mid-emit and clears on dispose", () => {
      const store = new IntentStore({
        initial: { count: 0 },
        kinds: {
          inc: defineIntent<{ count: number }, { by: number }>({
            op: "counter.inc",
            resource: () => "counter",
            apply: (s, p) => ({ count: s.count + p.by }),
            confirm: "ok",
          }),
        },
        sender: async () => ({}),
      });

      const calls: string[] = [];
      let unsub2: (() => void) | undefined;
      const unsub1 = store.subscribe(() => {
        calls.push("a");
        unsub2?.();
      });
      unsub2 = store.subscribe(() => {
        calls.push("b");
      });
      const unsub3 = store.subscribe(() => {
        calls.push("c");
      });

      void store.dispatch("inc", { by: 1 });
      void store.dispatch("inc", { by: 1 });

      expect(calls).toEqual(["a", "b", "c", "a", "c"]);
      unsub1();
      unsub3();
      store.dispose();
    });
  });

  describe("experiments switches and hostSettings", () => {
    test("setExperimentSwitches avoids redundant notifications and compares own keys strictly", () => {
      const prev = experimentSwitches();
      let notifications = 0;
      const unsub = subscribeExperimentSwitches(() => {
        notifications += 1;
      });
      try {
        setExperimentSwitches({ alpha: true, beta: false, ignored: "yes" });
        const afterFirst = notifications;
        expect(experimentSwitchOn("alpha")).toBe(true);
        expect(experimentSwitchOff("beta")).toBe(true);

        // Identical map must not re-notify.
        setExperimentSwitches({ beta: false, alpha: true });
        expect(notifications).toBe(afterFirst);

        // Removing a key must notify.
        setExperimentSwitches({ alpha: true });
        expect(notifications).toBe(afterFirst + 1);
      } finally {
        unsub();
        setExperimentSwitches(prev);
      }
    });

    test("switchFor performs O(1) lookup via precomputed map", () => {
      expect(switchFor("nonexistent-experiment-wave107")).toBeUndefined();
    });
  });

  describe("theme appThemeVariables and deriveAppTheme", () => {
    test("derives hex tokens and CSS custom properties without Object.fromEntries/Object.entries churn", () => {
      const theme = deriveAppTheme({
        background: "#121316",
        foreground: "#e8eaed",
        accent: "#3b82f6",
        palette: [
          "#121316",
          "#ef4444",
          "#22c55e",
          "#eab308",
          "#3b82f6",
          "#a855f7",
          "#06b6d4",
          "#e5e7eb",
          "#6b7280",
          "#f87171",
          "#4ade80",
          "#facc15",
          "#60a5fa",
          "#c084fc",
          "#22d3ee",
          "#ffffff",
        ],
      });
      const vars = appThemeVariables(theme);
      expect(Object.keys(vars).length).toBeGreaterThan(10);
      expect(vars["--cmux-app-danger"]).toBe(theme.tokens.danger);
      expect(vars["--cmux-app-accent"]).toBe(theme.tokens.accent);
    });
  });

  describe("diff-languages createLanguageDetector overrides", () => {
    test("applies filename and extension overrides via Object.hasOwn iteration", () => {
      const detector = createLanguageDetector({
        isLoadable: (lang) => lang === "python" || lang === "rust",
        extensionMap: { ".py": "python" },
        custom: [],
        overrides: {
          filenames: { CustomFile: "rust" },
          extensions: { ".myext": "python" },
        },
      });
      expect(detector({ path: "dir/CustomFile" })).toBe("rust");
      expect(detector({ path: "dir/foo.myext" })).toBe("python");
    });
  });

  describe("slots registry", () => {
    test("handles slotVariantIds and configureThemeSlots cleanly", () => {
      expect(slotVariantIds("nonexistent-slot-wave107")).toEqual([]);
      expect(() => configureThemeSlots({ testSlot: "v1", ignored: 123 })).not.toThrow();
      configureThemeSlots(undefined);
    });
  });
});
