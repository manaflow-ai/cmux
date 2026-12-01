// After Leo's NIGHTLY restarted (2026-11-16 21:09Z), every chat drawn from the row store asked
// `_acpmux/attach {hold: true}` and the cmux host refused it as `transport.intent_invalid`: its
// params rule (AcpmuxPaneMethods+Params.swift, cmux-agent-pane-policy policy.json) did not know
// `hold`, so the chat said "Something went wrong, so that didn't go through." with Retry above the
// composer. Leo: "it said something went wrong with a retry button just above the composer (weird,
// unnecessary, idk what the root cause was)".
//
// The host now takes `hold` (#44842, whose attach-params contract holds the class). What this test
// holds is the page's side for a host that still refuses it (a web layer newer than its app): the
// plain attach follows at once, and the chat opens on v1 with no error line.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { unknownParamRefused } from "./relaySkew";
import { holdAttachRefused } from "./rows/holdKinds";
import { resetChatRowsReceiver } from "./rows/receiver";

test("a refused hold is told apart from any other failure", () => {
  expect(holdAttachRefused({ code: "transport.intent_invalid" })).toBe(true);
  expect(holdAttachRefused({ code: "transport.session_not_in_pane" })).toBe(false);
  expect(holdAttachRefused(new Error("socket closed"))).toBe(false);
  expect(holdAttachRefused(null)).toBe(false);
});

// An older relay names the key it refused (relaySkew.ts). The generic retry drops such a key, but not
// `hold`: the attach without it answers a plain page, which the page would take as the hold's (#44792 F1).
test("an unknown-param refusal of `hold` is never retried without it", () => {
  const refusal = { code: "transport.intent_invalid", detail: 'unknown param "hold"' };
  expect(unknownParamRefused(refusal, { sessionId: "a", hold: true })).toBeUndefined();
  expect(holdAttachRefused(refusal)).toBe(true);
  expect(
    unknownParamRefused({ ...refusal, detail: 'unknown param "attending"' }, { sessionId: "a", attending: true }),
  ).toBe("attending");
});

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const had = { window: "window" in scope, document: "document" in scope };
const before = { window: scope.window, document: scope.document };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.cmuxAcpmuxMockCapabilities = ["attach-hold-v1"];
});
afterAll(async () => {
  delete scope.cmuxAcpmuxMockCapabilities;
  (await import("../../chat/transcript/native")).setNativeHost(undefined);
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (had[key]) scope[key] = before[key];
    else delete scope[key];
});

const settle = async (done: () => boolean) => {
  // timeout: a mock daemon and host answer in microtasks; past 2 s a wait names what it waited on, not a hang.
  const deadline = performance.now() + 2_000;
  while (!done()) {
    if (performance.now() > deadline) throw new Error(`timed out waiting for ${done.toString()}`);
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
};

type Hooks = { answer: (method: string, params: any) => Promise<unknown> };

// The refusal two ways: the cmux host's bare one (AcpmuxPaneMethods.refusal), and an older relay's that
// names the key (relaySkew.ts), which the generic retry must not answer with a plain page (#44792 F1).
const refusals: [string, Record<string, unknown>][] = [
  ["bare", { code: "transport.intent_invalid" }],
  ["naming the key", { code: "transport.intent_invalid", detail: 'unknown param "hold"' }],
];

test.each(refusals)(
  "a host that refuses the hold (%s): the chat leaves the store and opens on the plain attach",
  async (_name, refusal) => {
    const { AcpmuxDirectClient } = await import("./direct");
    const { MockAcpmuxSocket, mockHost } = await import("./mock");
    const { mockSessions } = await import("./mockFixture");
    const { setNativeHost } = await import("../../chat/transcript/native");
    const { resetChatRowsState } = await import("./rows/chatSource");
    resetChatRowsState();
    const a = mockSessions[0]!.sessionId;
    const asked: { to: string; method: string; params: any }[] = [];
    setNativeHost(async (method, params) => {
      asked.push({ to: "host", method, params });
      return method === "chat.rows.open" ? { sid: params.sid } : null;
    });
    // The host's refusal of a frame its params rule does not take (AcpmuxPaneMethods.refusal).
    class OldHost extends MockAcpmuxSocket {
      constructor() {
        super(() => Promise.resolve());
        const hooks = this as unknown as Hooks;
        const answer = hooks.answer.bind(this);
        hooks.answer = async (method, params) => {
          asked.push({ to: "daemon", method, params });
          if (method === "_acpmux/attach" && "hold" in params)
            throw Object.assign(new Error("Refused by the cmux host"), {
              ...refusal,
              data: { origin: "native", ...refusal },
            });
          return answer(method, params);
        };
      }
    }
    let rows = 0;
    const client = await AcpmuxDirectClient.connect(
      { ...mockHost, sessionId: a },
      (snapshot) => {
        rows = snapshot.rows.length;
      },
      undefined,
      () => new OldHost() as unknown as WebSocket,
    );
    try {
      const attaches = () => asked.filter((ask) => ask.method === "_acpmux/attach" && ask.params.sessionId === a);
      // A fresh page sends its first attach with initialize, before the handshake says whether the
      // daemon holds (#55175, the 0-RTT open): that one is plain. The hold is the first that asks it.
      const holdAt = () => attaches().findIndex((ask) => ask.params.hold === true);
      await settle(() => holdAt() >= 0 && attaches().length > holdAt() + 1 && rows > 0);
      const hold = attaches()[holdAt()];
      const plain = attaches()[holdAt() + 1];
      expect(hold!.params.hold).toBe(true);
      // The plain attach follows at once: a page, not the hold.
      expect("hold" in plain!.params).toBe(false);
      expect(plain!.params.kinds).toContain("transcript");
      // The chat left the store: its open is closed, and it is v1 until another chat is chosen.
      const sid = asked.find((ask) => ask.method === "chat.rows.open" && ask.params.chat === a)?.params.sid;
      expect(asked.some((ask) => ask.method === "chat.rows.close" && ask.params.sid === sid)).toBe(true);
      expect((client as any).chatRows.holds(a)).toBe(false);
      // Exactly the hold and its plain fall: no stripped-`hold` retry answered as the hold.
      expect(attaches().filter((ask) => !("hold" in ask.params)).length).toBe(attaches().length - 1);
    } finally {
      client.close?.();
      resetChatRowsReceiver();
    }
  },
);
