// A chat the page hid and showed again lost its agent session: acpmux leaves a hidden pane's stream out
// (`quietHidden`, server/delivery.rs), and on a show the pane's wake check (`checkStall`, cause `wake`)
// asked acpmux for the first record after its own before `_acpmux/view` told acpmux it shows. The records
// left out answered as missed, written long ago, so the pane reconnected and rebuilt the chat on every
// show (cosmic-gray, 2026-12-16 03:48Z: "agent pane stall: ... pane at seq 1482779, acpmux at seq 1482782
// (written 65564 s ago); the page was shown again", then a reconnect in `gui-disconnects`). The view's
// `_acpmux/lagged {reason: "hidden"}` reads that hole on the same connection; the stall check must too.
//
// Synthetic, fast and repeated: hide and show the chat SHOWS times against an acpmux that leaves the
// stream out while hidden, and count the connections the pane opened. Goal: 1, the first.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import "./computerUse/computerUseState";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: "window" in scope, document: "document" in scope };
const before = { window: scope.window, document: scope.document };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (had[key]) scope[key] = before[key];
    else delete scope[key];
});

const SHOWS = 20;

const settle = async (done: () => boolean, ms = 2_000) => {
  const deadline = performance.now() + ms;
  while (!done()) {
    if (performance.now() > deadline) return false;
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
  return true;
};
const turns = async (n: number) => {
  for (let i = 0; i < n; i++) await new Promise((resolve) => setTimeout(resolve, 1));
};

type Hooks = { answer: (method: string, params: any) => Promise<unknown>; deliver: (message: any) => void };

test(`a chat hidden and shown ${SHOWS} times keeps its one connection while acpmux leaves its stream out when hidden`, async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { stallTiming } = await import("./stallLog");
  const timing = { ...stallTiming };
  // Every show checks (no 5 s grace between wakes): the harness shows faster than a person.
  Object.assign(stallTiming, { graceMs: 0 });
  const errors: string[] = [];
  const error = console.error;
  console.error = (...args: unknown[]) => void errors.push(args.map(String).join(" "));
  const visibility = Object.getOwnPropertyDescriptor(dom.window.document, "visibilityState");
  let state: "hidden" | "visible" = "visible";
  Object.defineProperty(dom.window.document, "visibilityState", { configurable: true, get: () => state });
  let sockets = 0;
  let stallReads = 0;
  let views = 0;
  class QuietHidden extends MockAcpmuxSocket {
    /// acpmux's view of the pane: hidden from `_acpmux/view {visible: false}` until `{visible: true}`.
    hidden = false;
    /// Where the stream was left out from: the first record the pane did not get.
    leftFrom = 0;
    constructor() {
      super(() => Promise.resolve());
      const self = this as unknown as Hooks;
      const answer = self.answer.bind(this);
      const deliver = self.deliver.bind(this);
      self.answer = async (method, params) => {
        if (method === "_acpmux/view") {
          views += 1;
          if (params.visible === false) {
            this.hidden = true;
            this.leftFrom = 0;
            return {};
          }
          // The show's reply comes after a busy daemon's turn, its catch-up marker first (server/view.rs).
          await turns(3);
          const from = this.leftFrom;
          this.hidden = false;
          if (from > 0)
            deliver({
              jsonrpc: "2.0",
              method: "_acpmux/lagged",
              params: { reason: "hidden", sessionIds: [params.sessionId], afterSeq: from - 1, dropped: 3 },
            });
          return {};
        }
        const transcript = Array.isArray(params?.kinds) && params.kinds.includes("transcript");
        if (method === "_acpmux/events" && params.limit === 1 && transcript) {
          stallReads += 1;
          // The agent wrote while the pane was hidden, and acpmux left those `session/update`s out.
          if (this.hidden || this.leftFrom > 0) {
            this.leftFrom ||= Number(params.afterSeq) + 1;
            return {
              events: [
                {
                  seq: Number(params.afterSeq) + 3,
                  sessionId: params.sessionId,
                  at: Date.now() - 60_000,
                  dir: "in",
                  kind: "agent_message_chunk",
                  msg: {},
                },
              ],
              hasMore: true,
            };
          }
          return { events: [], hasMore: false };
        }
        return answer(method, params);
      };
    }
    override close(): void {
      super.close();
      (this as unknown as { onclose: null | ((event?: unknown) => void) }).onclose?.({ code: 1000 });
    }
  }
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    () => undefined,
    undefined,
    () => {
      sockets += 1;
      return new QuietHidden() as unknown as WebSocket;
    },
  );
  const pane = client as unknown as {
    attachedGeneration?: number;
    selectionGeneration: number;
    selectedSessionId?: string;
  };
  try {
    void client.send("hello").catch(() => undefined);
    expect(
      await settle(
        () => Boolean(pane.selectedSessionId) && pane.attachedGeneration === pane.selectionGeneration,
        10_000,
      ),
    ).toBe(true);
    for (let show = 0; show < SHOWS; show++) {
      state = "hidden";
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      await turns(2);
      state = "visible";
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      // The wake's read, the view's reply, and a reconnect's attach if one happens.
      await settle(() => pane.attachedGeneration === pane.selectionGeneration, 2_000);
      await turns(6);
    }
    const disconnects = sockets - 1;
    console.log(
      `hidden-show harness: shows=${SHOWS} stall_reads=${stallReads} views=${views} disconnects=${disconnects}`,
    );
    expect(stallReads).toBeGreaterThan(0);
    expect(disconnects).toBe(0);
    expect(errors.filter((line) => line.includes("agent pane stall:"))).toEqual([]);
  } finally {
    console.error = error;
    Object.assign(stallTiming, timing);
    if (visibility) Object.defineProperty(dom.window.document, "visibilityState", visibility);
    else delete (dom.window.document as unknown as Record<string, unknown>).visibilityState;
    client.close?.();
  }
}, 60_000);
