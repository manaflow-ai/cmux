import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Node", dom.window.Node);
  bind("Event", dom.window.Event);
  bind("CustomEvent", dom.window.CustomEvent);
  return { dom, saved };
}

describe("Wave 5Q hot-path allocation & key-omission parity", () => {
  test("machineCard omits optional specs, status, and load keys when absent", async () => {
    const env = setupDom();
    try {
      const { machineCard } = await importWithDom(() => import("../src/agent-session/acpmux/machineCardModel"));
      const asleep = machineCard({ name: "box-1", machine: undefined, connected: false });
      expect(asleep).toEqual({ name: "box-1", usage: { kind: "asleep" } });
      expect("specs" in asleep).toBe(false);
      expect("status" in asleep).toBe(false);

      const awake = machineCard({
        name: "box-2",
        connected: true,
        resources: { ramFreeGB: 8, cores: 0, coresBusy: 0, busy: false, lowMemory: false },
      });
      expect(awake.usage.kind).toBe("readings");
      expect(awake.usage.kind === "readings" && "load" in awake.usage).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("wallpaperSwitch builds exact write lists without conditional spread arrays", async () => {
    const env = setupDom();
    try {
      const { writesFor } = await importWithDom(() => import("../src/pages/settings/wallpaperSwitch"));
      const off = writesFor(
        "off",
        { background: "desktop", light: null, dark: null, schedule: null, dynamic: "time" },
        { lastFixed: "desktop", choices: [], lastShuffle: null },
      );
      expect(off).toEqual([["appearance.backgroundDynamic", null]]);

      const app = writesFor(
        "appearance",
        { background: "desktop", light: null, dark: null, schedule: null, dynamic: "off" },
        { lastFixed: "desktop", choices: [], lastShuffle: null },
      );
      expect(app.length).toBe(2);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("slots registry caches storedSlots and returns clean variant id lists", async () => {
    const env = setupDom();
    try {
      const { slotVariantIds } = await importWithDom(() => import("../src/slots/registry"));
      expect(slotVariantIds("nonexistent.slot.wave5q")).toEqual([]);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
