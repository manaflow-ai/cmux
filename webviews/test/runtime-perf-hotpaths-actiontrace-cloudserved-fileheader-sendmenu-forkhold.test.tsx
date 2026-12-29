// Regression coverage for Wave 5N runtime performance fixes:
// - Hot-path conditional spread cuts (cloudServed, capacityWait, ThreadTitle, forkHold, composerRestore, InlinePreview, SendMenu, actionTrace, FileHeader)
// - Hot-path ??= removals (actionTrace, stableProps, snapshotCache, frameOwners, liveThought, thoughts, chatSource)
import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const scope = globalThis as Record<string, unknown>;
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    localStorage: dom.window.localStorage,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MouseEvent: dom.window.MouseEvent,
    PointerEvent: dom.window.PointerEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(globals)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = value;
  }
  return { dom, saved };
}

describe("Wave 5N: hot-path conditional spread cuts and ??= removals", () => {
  test("capacityWait, forkHold, composerRestore, InlinePreview, and actionTrace preserve exact shapes without spreads or ??=", async () => {
    const env = setupDom();
    try {
      const [capacityWait, forkHold, composerRestore, inlinePreview, actionTraceMod, cloudServed] = await importWithDom(
        () =>
          Promise.all([
            import("../src/agent-session/acpmux/capacityWait"),
            import("../src/agent-session/acpmux/forkHold"),
            import("../src/agent-session/acpmux/composerRestore"),
            import("../src/diff-viewer/InlinePreview"),
            import("../src/agent-session/acpmux/actionTrace"),
            import("../src/agent-session/acpmux/cloudServed"),
          ]),
      );

      const wait = capacityWait.readCapacityWait({ reason: "capacity", resumesAt: 5000, turnId: "t-1" });
      expect(wait).toEqual({ reason: "capacity", resumesAt: 5000, turnId: "t-1" });
      expect("since" in (wait ?? {})).toBe(false);
      expect("error" in (wait ?? {})).toBe(false);

      const receivedForkParams: Array<Record<string, unknown>> = [];
      forkHold.holdFork({ sessionId: "s-1", harness: "claude", model: "opus", fast: true });
      const target = await forkHold.sendHeldFork("s-1", {
        fork: async (params) => {
          receivedForkParams.push(params as Record<string, unknown>);
          return "s-2";
        },
      });
      expect(target).toBe("s-2");
      expect(receivedForkParams[0]).toEqual({
        expectedSessionId: "s-1",
        harness: "claude",
        model: "opus",
        fast: true,
      });
      expect("effort" in receivedForkParams[0]!).toBe(false);

      const heldBack: { current: Array<{ text: string; attachments: never[] }> | undefined } = { current: undefined };
      const heldQuotes: { current: string[] | undefined } = { current: undefined };
      composerRestore.restoreComposerDraft({ current: null }, heldBack, "draft", []);
      composerRestore.quoteIntoComposer({ current: null }, heldQuotes, "> q1");
      composerRestore.handBackQuotes({ current: null }, heldQuotes, ["> q0"]);
      expect(heldBack.current).toEqual([{ text: "draft", attachments: [] }]);
      expect(heldQuotes.current).toEqual(["> q0", "> q1"]);

      const previewItem = inlinePreview.previewItemFor(
        { id: "f1", fileDiff: { name: "a.png", prevName: "a.png" } as never, collapsed: false } as never,
        { richPreview: false, canRead: true },
      );
      expect(previewItem?.annotations[0]?.metadata).toEqual({
        kind: "rich-preview",
        preview: "image",
        path: "a.png",
      });
      expect("previousPath" in (previewItem?.annotations[0]?.metadata ?? {})).toBe(false);
      expect("version" in (previewItem ?? {})).toBe(false);

      const trace = new actionTraceMod.ActionTrace();
      const action = trace.begin("test", 100);
      expect(action?.traceId.length).toBe(32);
      expect("args" in (action ?? {})).toBe(false);
      expect(actionTraceMod.traceparentOf(action!.traceId)).toMatch(/^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/);

      expect(cloudServed.cloudPickerReason(undefined, "claude")).toBe("composer.envNotConnected");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
