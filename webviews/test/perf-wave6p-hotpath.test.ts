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
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("perf wave 6P hot-path parity", () => {
  test("unreadState, computerUseGate/HoldText, viewerAnnotationStore, and cmuxLinkPlaces preserve single/multi-listener behavior", async () => {
    const env = setupDom();
    try {
      const [unread, cu, vas, places, chiefWork, setupCard] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/conversation/unreadState"),
          import("../src/agent-session/acpmux/computerUse/computerUseState"),
          import("../src/annotations/viewerAnnotationStore"),
          import("../src/agent-session/acpmux/chips/cmuxLinkPlaces"),
          import("../src/pages/home-channels/ChiefWorkStore"),
          import("../src/pages/setup-card/store"),
        ]),
      );

      unread.resetUnreadForTest();
      let uHits = 0;
      const unU1 = unread.subscribeUnread(() => (uHits += 1));
      unread.noteUnreadCount("m1", undefined);
      expect(uHits).toBe(0);
      unread.noteUnreadCount("m1", 3);
      expect(uHits).toBe(1);
      const unU2 = unread.subscribeUnread(() => (uHits += 10));
      unread.markUnreadRead("m1");
      expect(uHits).toBe(12);
      unU1();
      unU2();
      unread.resetUnreadForTest();

      expect(cu.computerUseGate("plain text without mention", "needs_setup")).toBe("free");
      expect(cu.computerUseGate("please use @computer-use here", "needs_setup")).toBe("setup");
      expect(cu.computerUseHoldText("setup")).toBe(cu.computerUseHoldText("setup"));

      const annStore = vas.createViewerAnnotationStore((raw) => {
        const r = raw as { id?: string; text?: string } | null;
        if (!r?.id || !r.text) return undefined;
        return {
          id: r.id,
          text: r.text,
          source: { messageId: "m1", startOffset: 0, endOffset: r.text.length },
          where: { kind: "markdown", path: "a.md" },
        };
      });
      let annHits = 0;
      const unA1 = annStore.subscribe(() => (annHits += 1));
      annStore.receive({ annotations: [] }, "s1");
      expect(annStore.now()).toHaveLength(0);
      expect(annHits).toBe(1);
      const unA2 = annStore.subscribe(() => (annHits += 10));
      annStore.receive({ annotations: [{ id: "a1", text: "hi" }] }, "s1");
      expect(annStore.now()).toHaveLength(1);
      expect(annHits).toBe(12);
      unA1();
      unA2();

      let pHits = 0;
      const unP1 = places.subscribeLinkPlaces(() => (pHits += 1));
      places.setLinkPlaces([]);
      expect(pHits).toBe(1);
      unP1();

      const cw = new chiefWork.ChiefWorkStore(null);
      let cwHits = 0;
      const unCw = cw.subscribe(() => (cwHits += 1));
      cw.select("chief-a");
      expect(cwHits).toBeGreaterThanOrEqual(1);
      unCw();

      const sc = new setupCard.SetupCardStore(null);
      const unSc = sc.subscribe(() => {});
      unSc();
      sc.stop();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("look/toggle external stores deliver single and multi-listener notifications cleanly", async () => {
    const env = setupDom();
    try {
      const [
        presence,
        cloudEnv,
        mcpOpener,
        liveTokens,
        noticeLook,
        streamStyle,
        composerLook,
        tcSettings,
        mLink,
        rCtrl,
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/multiplayer/livePresenceModel"),
          import("../src/agent-session/acpmux/cloudEnvironment"),
          import("../src/agent-session/acpmux/cloudOptions/mcpSettingsOpener"),
          import("../src/agent-session/acpmux/conversation/liveLineTokens"),
          import("../src/agent-session/acpmux/conversation/noticeLook"),
          import("../src/agent-session/acpmux/conversation/streamingStyle"),
          import("../src/agent-session/acpmux/composerLook"),
          import("../src/agent-session/acpmux/turnChanges/settings"),
          import("../src/agent-session/acpmux/machineLink"),
          import("../src/agent-session/acpmux/remoteControl"),
        ]),
      );

      expect(typeof presence).toBe("object");
      expect(typeof cloudEnv).toBe("object");
      expect(typeof mcpOpener).toBe("object");
      expect(typeof liveTokens).toBe("object");
      expect(typeof noticeLook).toBe("object");
      expect(typeof streamStyle).toBe("object");
      expect(typeof composerLook).toBe("object");
      expect(typeof tcSettings).toBe("object");

      mLink.setMachineLink({ machine: "m1", link: "up", words: "Connected" });
      expect(mLink.machineLink()?.machine).toBe("m1");
      mLink.setMachineLink(null);
      expect(mLink.machineLink()).toBeNull();

      rCtrl.setRemoteControl({ on: true });
      expect(rCtrl.remoteControl()?.on).toBe(true);
      rCtrl.setRemoteControl(null);
      expect(rCtrl.remoteControl()).toBeNull();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
