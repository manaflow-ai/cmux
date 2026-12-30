import { describe, expect, test } from "bun:test";
import type { DiffViewerAppearance } from "../src/appearance";
import { bindMarkdownLook } from "../src/pages/markdown/settings";

describe("Wave 172 — bindMarkdownLook zero-JSON structural appearance equality", () => {
  test("skips codeTheme callback for structurally equal appearance clones and fires on real changes", () => {
    type Look = ReturnType<Parameters<typeof bindMarkdownLook>[0]["getState"]>["look"];
    let state: { phase: "ready"; look: Look } = {
      phase: "ready",
      look: {
        settings: {},
        themeCSS: undefined,
        appearance: { theme: "dark", palette: ["#111", "#222"], extra: undefined } as unknown as DiffViewerAppearance,
      },
    };
    const listeners = new Set<() => void>();
    const store = {
      getState: () => state,
      subscribe: (listener: () => void) => {
        listeners.add(listener);
        return () => {
          listeners.delete(listener);
        };
      },
    };
    const codeThemeCalls: number[] = [];
    const doc = {
      documentElement: {
        dataset: {},
        style: {
          setProperty: () => {},
          removeProperty: () => {},
        },
      },
      getElementById: () => null,
      createElement: () => ({ id: "", textContent: "", dataset: {}, remove: () => {} }),
      head: { append: () => {}, appendChild: () => {} },
    } as unknown as Document;

    const unsub = bindMarkdownLook(
      store,
      {
        codeTheme: () => {
          codeThemeCalls.push(1);
        },
      },
      doc,
    );

    // Emit a new look with structurally identical appearance (omitting undefined key)
    state = {
      phase: "ready",
      look: {
        settings: {},
        themeCSS: undefined,
        appearance: { theme: "dark", palette: ["#111", "#222"] } as unknown as DiffViewerAppearance,
      },
    };
    for (const listener of listeners) listener();
    expect(codeThemeCalls.length).toBe(0);

    // Emit a real nested change in palette
    state = {
      phase: "ready",
      look: {
        settings: {},
        themeCSS: undefined,
        appearance: { theme: "dark", palette: ["#111", "#333"] } as unknown as DiffViewerAppearance,
      },
    };
    for (const listener of listeners) listener();
    expect(codeThemeCalls.length).toBe(1);

    // Emit identical again — should stay at 1
    state = {
      phase: "ready",
      look: {
        settings: {},
        themeCSS: undefined,
        appearance: { theme: "dark", palette: ["#111", "#333"] } as unknown as DiffViewerAppearance,
      },
    };
    for (const listener of listeners) listener();
    expect(codeThemeCalls.length).toBe(1);

    unsub();
  });
});
