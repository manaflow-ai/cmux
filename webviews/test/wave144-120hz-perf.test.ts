import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { stillWatch } from "../src/agent-session/acpmux/loadDebug";

describe("Wave 144 120Hz perf optimizations", () => {
  test("stillWatch tracks movement, missing frames, and mutations without per-frame entries allocations", async () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    const doc = dom.window.document;
    const scope = globalThis as Record<string, unknown>;
    const saved = (["window", "document", "Element", "MutationObserver"] as const).map(
      (k) => [k, k in scope, scope[k]] as const,
    );
    const origNow = performance.now.bind(performance);
    let clock = 0;

    try {
      const observers: Array<{ callback: MutationCallback; target: Node }> = [];
      class FakeMutationObserver {
        callback: MutationCallback;
        target: Node | null = null;
        constructor(callback: MutationCallback) {
          this.callback = callback;
        }
        observe(target: Node) {
          this.target = target;
          observers.push({ callback: this.callback, target });
        }
        takeRecords(): MutationRecord[] {
          return [];
        }
        disconnect() {}
      }
      scope.window = dom.window;
      scope.document = doc;
      scope.Element = dom.window.Element;
      scope.MutationObserver = FakeMutationObserver;
      performance.now = () => clock;

      const box = doc.createElement("div");
      box.className = "part-a";
      let top = 10;
      box.getBoundingClientRect = () =>
        ({ x: 0, y: top, width: 100, height: 20, left: 0, top, right: 100, bottom: top + 20 }) as DOMRect;
      doc.body.append(box);

      const watch = stillWatch({ header: ".part-a" }, 0, 1, 10);
      // Frame 1: sets shownAt=0
      watch.frame();
      // Frame 2: settles at t=20 -> opens window and records initial box (y=10)
      clock = 20;
      watch.frame();
      // Frame 3: moves box to y=16 (moved_px = 6)
      clock = 30;
      top = 16;
      watch.frame();
      // Simulate mutations on the watched element
      for (const obs of observers) {
        obs.callback(
          [
            { type: "characterData", target: box, attributeName: null } as unknown as MutationRecord,
            { type: "attributes", target: box, attributeName: "data-state" } as unknown as MutationRecord,
          ],
          {} as MutationObserver,
        );
      }
      // Frame 4: element temporarily removed -> missing_frames = 1
      clock = 40;
      box.remove();
      watch.frame();

      clock = 120;
      const report = watch.report() as {
        frames: number;
        parts: Record<
          string,
          { moved_px: number; missing_frames: number; text_mutations: number; structure_mutations: number }
        >;
      };

      expect(report.frames).toBe(3);
      expect(report.parts.header?.moved_px).toBe(6);
      expect(report.parts.header?.missing_frames).toBe(1);
      expect(report.parts.header?.text_mutations).toBe(1);
      expect(report.parts.header?.structure_mutations).toBe(1);
    } finally {
      performance.now = origNow;
      await teardownDom(saved, { window: dom.window });
    }
  });
});
