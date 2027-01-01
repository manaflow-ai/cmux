// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "CustomEvent",
  "MutationObserver",
];

function saveGlobals(keys: readonly string[]): Array<[string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, key in scope, scope[key]]);
}

function createDomEnv() {
  const saved = saveGlobals(DOM_KEYS);
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis;
  Object.assign(globalThis, {
    window: win,
    document: dom.window.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    MutationObserver: win.MutationObserver,
  });
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 23Z", () => {
  test(
    "planBuild, chiefTasks, useSceneMotion, and useSentPrompts preserve exact behavior",
    async () => {
      const env = createDomEnv();
      try {
        const planBuild = await importWithDom(() => import("../src/agent-session/acpmux/planBuild/planBuild"));
        const chiefTasks = await importWithDom(() => import("../src/pages/home-channels/chiefTasks"));
        const sceneMotion = await importWithDom(() => import("../src/apps/scene/useSceneMotion"));
        const sentPrompts = await importWithDom(() => import("../src/agent-session/acpmux/list/useSentPrompts"));

        const started = planBuild.planBuildStarted({
          buildId: " b1 ",
          target: "worktree",
          builds: [{ sessionId: " s1 ", name: " Build 1 " }],
        });
        expect(started?.buildId).toBe("b1");
        expect(started?.builds[0]?.sessionId).toBe("s1");
        const ended = planBuild.planBuildChildEnded(started!, { event: "turn_ended", childSessionId: "s1" });
        expect(ended?.builds[0]?.state).toBe("done");
        expect(ended?.turnsEnded).toBe(1);
        const kept = planBuild.planBuildKept(ended!, { keptSessionId: "s1", archived: ["s2", 42] });
        expect(kept.archived).toEqual(["s2"]);

        expect(chiefTasks.chiefTasks([], 1000)).toEqual([]);

        expect(sceneMotion.filtersMatch("none", "blur(4px)")).toBe(true);
        expect(sceneMotion.filtersMatch("blur(2px) brightness(1)", "blur(6px) brightness(0.9)")).toBe(true);
        expect(sceneMotion.filtersMatch("blur(2px)", "contrast(1.2)")).toBe(false);

        const prev = [{ id: "u1", kind: "user", text: "first" }] as never;
        const rows = [
          { id: "u1", kind: "user", text: "first" },
          { id: "local-p2", kind: "user", text: "second" },
        ] as never;
        const init = sentPrompts.initialSentPromptsState(prev, 0);
        const next = sentPrompts.reconcileSentPrompts(init, rows, prev, 1, false);
        expect(next.ids.has("local-p2")).toBe(true);
        expect(next.unsettledCanonical.has("p2")).toBe(true);
        expect(next.pendingCount).toBe(0);
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
