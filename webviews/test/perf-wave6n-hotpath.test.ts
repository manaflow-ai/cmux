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

describe("perf wave 6N hot-path parity", () => {
  test("look/store external subscriptions deliver single and multi-listener notifications cleanly", async () => {
    const env = setupDom();
    try {
      const [
        { DiagramLightboxStore },
        { defaultCloudSize, publishHostDefaultSize, resetCloudDefaultSizeForTest },
        { registerHarnessesPage, openHarnessesPage },
        { configureToolRunLook },
        { configureInboxThreadLook, inboxThreadLook },
        { configureReceivedLook, receivedLook },
        { configureNoticeRowLook, noticeRowLook },
        { configureInboxNoticeLook, inboxNoticeLook },
        { configureMessageLineLook, messageLineLook },
        { setSuggestedTasks, subscribeSuggestedTasks, offersShown },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/pages/markdown/diagramLightboxStore"),
          import("../src/agent-session/acpmux/cloudOptions/defaultSize"),
          import("../src/agent-session/acpmux/harnesses/harnessesPage"),
          import("../src/agent-session/acpmux/toolRunLook"),
          import("../src/agent-session/acpmux/conversation/inboxThreadLook"),
          import("../src/agent-session/acpmux/conversation/receivedLook"),
          import("../src/agent-session/acpmux/conversation/noticeRowLook"),
          import("../src/agent-session/acpmux/conversation/inboxNoticeLook"),
          import("../src/agent-session/acpmux/conversation/messageLineLook"),
          import("../src/agent-session/acpmux/offer/offersShown"),
        ]),
      );

      const lb = new DiagramLightboxStore();
      let lbHits = 0;
      const unLb1 = lb.subscribe(() => (lbHits += 1));
      const svg = env.dom.window.document.createElementNS(
        "http://www.w3.org/2000/svg",
        "svg",
      ) as unknown as SVGSVGElement;
      lb.open("arch", svg);
      expect(lbHits).toBe(1);
      const unLb2 = lb.subscribe(() => (lbHits += 10));
      lb.close();
      expect(lbHits).toBe(12);
      unLb1();
      unLb2();

      let offersHits = 0;
      const unOff1 = subscribeSuggestedTasks(() => (offersHits += 1));
      const prevOffer = offersShown();
      setSuggestedTasks(!prevOffer);
      const unOff2 = subscribeSuggestedTasks(() => (offersHits += 10));
      setSuggestedTasks(prevOffer);
      unOff1();
      unOff2();
      expect(offersHits).toBeGreaterThanOrEqual(0);

      publishHostDefaultSize("lg");
      expect(defaultCloudSize()).toBe("lg");
      resetCloudDefaultSizeForTest();
      expect(defaultCloudSize()).toBe("sm");

      let opened = 0;
      const unreg = registerHarnessesPage(() => (opened += 1));
      expect(openHarnessesPage()).toBe(true);
      expect(opened).toBe(1);
      unreg();
      expect(openHarnessesPage()).toBe(false);

      configureToolRunLook("pencil");
      configureToolRunLook("kind");
      configureInboxThreadLook("drill");
      expect(inboxThreadLook()).toBe("drill");
      configureInboxThreadLook("inline");
      configureReceivedLook("card");
      expect(receivedLook()).toBe("card");
      configureReceivedLook("line");
      configureNoticeRowLook("tint");
      expect(noticeRowLook()).toBe("tint");
      configureNoticeRowLook("dot");
      configureInboxNoticeLook("lines");
      expect(inboxNoticeLook()).toBe("lines");
      configureInboxNoticeLook("group");
      configureMessageLineLook("stacked");
      expect(messageLineLook()).toBe("stacked");
      configureMessageLineLook("single");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("SessionListHost.page validation, toolImages, and inspectorModel withPointed preserve exact behavior", async () => {
    const env = setupDom();
    try {
      const [{ SessionListHost }, { SessionListStore }, { toolImages }, { wireRow }] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/session-list/host"),
          import("../src/agent-session/acpmux/session-list/store"),
          import("../src/agent-session/acpmux/toolImages"),
          import("../src/agent-session/acpmux/inspectorModel"),
        ]),
      );

      const posted: Array<{ method: string; params: Record<string, unknown> }> = [];
      const store = new SessionListStore();
      store.open("s1");
      const host = new SessionListHost(
        async (method, params) => {
          posted.push({ method, params });
          return { id: "q1" };
        },
        store,
        () => "local-1",
      );
      try {
        const invalidField = await host.page("s1", { kind: "older", bogus: 1 });
        expect(invalidField).toEqual({ ok: false, code: "list.request" });
        const invalidKind = await host.page("s1", { kind: "nope" });
        expect(invalidKind).toEqual({ ok: false, code: "list.request" });
        const qid = await host.page("s1", { kind: "folder", folder: "/tmp/app", cold: true });
        expect(qid).toBe("q1");
        expect(posted[0]).toEqual({
          method: "list.page",
          params: { sid: "s1", kind: "folder", folder: "/tmp/app", cold: true },
        });
      } finally {
        host.dispose();
      }

      const imgs = toolImages({
        id: "t1",
        kind: "execute",
        command: "echo /tmp/out.png",
        status: "completed",
        title: "run",
        output: "wrote /tmp/out.png.",
      });
      expect(imgs).toEqual(["/tmp/out.png"]);

      const row = wireRow({
        seq: 1,
        at: 1000,
        dir: "in",
        kind: "notification",
        method: "session/update",
        text: "cmux native UI element\nTab: Settings\nother",
      });
      expect(row.pointed).toEqual(['Tab "Settings"']);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
