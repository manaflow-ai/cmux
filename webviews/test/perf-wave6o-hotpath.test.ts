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

describe("perf wave 6O hot-path parity", () => {
  test("thoughts, valueTree, quickActions, cloudV2GitHubStatus, and frameOwners preserve exact output", async () => {
    const env = setupDom();
    try {
      const [
        { mergeThoughts },
        { valueTree, treeText },
        { withShown, withMoved, withMode, QUICK_ACTION_DEFAULTS },
        { cloudV2GitHubStatus },
        { startFrameOwners },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/conversation/thoughts"),
          import("../src/agent-session/acpmux/conversation/valueTree"),
          import("../src/agent-session/acpmux/header/quickActions"),
          import("../src/agent-session/acpmux/cloudV2GitHub"),
          import("../src/agent-session/acpmux/frameOwners"),
        ]),
      );

      const merged = mergeThoughts([
        { kind: "thought", text: "first", startedAt: 100, endedAt: 300 },
        { kind: "thought", text: "second", startedAt: 500, endedAt: 900 },
      ]);
      expect(merged).toHaveLength(1);
      expect(merged[0]!.text).toBe("first\n\nsecond");
      expect(merged[0]!.startedAt).toBe(100);
      expect(merged[0]!.endedAt).toBe(700);

      const lines = valueTree({ ok: true, count: 3, empty: "", nested: { a: null, b: [] } });
      expect(treeText(lines)).toContain("ok: true");
      expect(treeText(lines)).toContain("a: null");

      expect(withShown(QUICK_ACTION_DEFAULTS, "files", false)).toBe(QUICK_ACTION_DEFAULTS);
      const added = withShown(QUICK_ACTION_DEFAULTS, "files", true);
      expect(added.some((a) => a.id === "files")).toBe(true);
      const moved = withMoved(added, "files", -1);
      expect(moved.indexOf(moved.find((a) => a.id === "files")!)).toBe(added.length - 2);
      const moded = withMode(moved, "files", "open");
      expect(moded.find((a) => a.id === "files")?.mode).toBe("open");

      const readyStatus = cloudV2GitHubStatus({
        accounts: [{ host: "github.com", user: "alice", active: true }],
        carried: true,
        repos: [],
        truncated: false,
      });
      expect(readyStatus).toEqual({ state: "ready", repos_scope: "all", own_login: true, account: "alice" });

      const host = {
        requestAnimationFrame: (cb: FrameRequestCallback) => {
          void cb;
          return 1;
        },
        setTimeout: () => 1,
        setInterval: () => 1,
      };
      const origRaf = host.requestAnimationFrame;
      const owners = startFrameOwners({
        host,
        animations: () => [],
        loadSites: async () => null,
      });
      host.requestAnimationFrame(() => {});
      const rep = await owners.report(1);
      expect(rep.page_frames).toBe(1);
      expect(host.requestAnimationFrame).toBe(origRaf);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("BaseTransport, ByteStream, ChiefTranscript, and waitingAskStore single/multi-listener delivery", async () => {
    const env = setupDom();
    try {
      const [
        { BaseTransport },
        { ByteStream },
        { ChiefTranscript },
        { setAnswerState, subscribeAnswers, resetAnswerClaims },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/protocol/transport"),
          import("../src/protocol/stream"),
          import("../src/chief-web/transcript"),
          import("../src/agent-session/acpmux/conversation/waitingAskStore"),
        ]),
      );

      class DummyTransport extends BaseTransport {
        push(msg: string) {
          this.deliver(msg);
        }
        protected sendRaw(): void {}
        protected closeRaw(): void {}
      }
      const tr = new DummyTransport();
      let got = 0;
      const un1 = tr.onMessage(() => (got += 1));
      tr.push("a");
      expect(got).toBe(1);
      const un2 = tr.onMessage(() => (got += 10));
      tr.push("b");
      expect(got).toBe(12);
      un1();
      un2();
      tr.close();

      const chunks: number[] = [];
      const stream = new ByteStream(
        {
          sendFrame() {},
          sendCredit() {},
          sendEnd() {},
          forget() {},
        },
        1,
        "test.op",
        { window: 64 },
      );
      stream.start();
      const unD1 = stream.onData((c) => chunks.push(c.byteLength));
      stream.receiveData(new Uint8Array([1, 2, 3]), 0);
      const unD2 = stream.onData((c) => chunks.push(c.byteLength * 10));
      stream.receiveData(new Uint8Array([4, 5]), 0);
      unD1();
      unD2();
      expect(chunks).toEqual([3, 2, 20]);

      const ct = new ChiefTranscript();
      let ctHits = 0;
      const unCt = ct.subscribe(() => (ctHits += 1));
      ct.update([], [{ id: "r1", kind: "assistant", version: 1, at: 1, text: "hi", streaming: true }]);
      expect(ctHits).toBe(1);
      unCt();

      resetAnswerClaims();
      let askHits = 0;
      const unAsk = subscribeAnswers(() => (askHits += 1), "k1");
      setAnswerState("k1", { sending: "Yes" });
      expect(askHits).toBe(1);
      unAsk();
      resetAnswerClaims();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
