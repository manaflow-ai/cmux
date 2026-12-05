import { expect, test } from "bun:test";
import { codexAdapter, codexSessionForTest, codexSetSharedServerForTest } from "../adapters/codex";

// Leo, 2026-12-04: "i heard codex's app server stuff and thread unloading we can do more there".
test("closing a Codex chat unsubscribes its thread so the shared app-server can unload it", () => {
  const h = codexSessionForTest();
  h.sess.internal.threadId = "thread-parity";
  const requests: { method: string; params: unknown }[] = [];
  const sessionsByThread = new Map([["thread-parity", h.sess]]);
  codexSetSharedServerForTest({
    sessionsByThread,
    write() {},
    request(method: string, params: unknown) {
      requests.push({ method, params });
      return Promise.resolve({ status: "unsubscribed" });
    },
  });
  try {
    codexAdapter.dispose(h.sess);
    expect(sessionsByThread.has("thread-parity")).toBe(false);
    expect(requests).toEqual([{ method: "thread/unsubscribe", params: { threadId: "thread-parity" } }]);
  } finally {
    codexSetSharedServerForTest(null);
  }
});

test("a refused unsubscribe never throws out of dispose", async () => {
  const h = codexSessionForTest();
  h.sess.internal.threadId = "thread-parity";
  codexSetSharedServerForTest({
    sessionsByThread: new Map([["thread-parity", h.sess]]),
    write() {},
    request() {
      return Promise.reject(new Error("codex app-server exited"));
    },
  });
  try {
    expect(() => codexAdapter.dispose(h.sess)).not.toThrow();
    await new Promise((r) => setTimeout(r, 0));
  } finally {
    codexSetSharedServerForTest(null);
  }
});
