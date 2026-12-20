import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = (["window", "document"] as const).map((key) => [key, key in scope, scope[key]] as const);

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
}, 120_000);
afterAll(async () => {
  await teardownDom(saved, { window: dom.window });
}, 120_000);

const drain = async () => {
  for (let tick = 0; tick < 20; tick++) await new Promise((resolve) => setTimeout(resolve, 5));
};

test("warmOlderAhead prefetches one 2 MiB page silently and loadOlder hits it without a repeat RPC", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const olderReads: Record<string, unknown>[] = [];
  class Host extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as {
        answer: (method: string, params: Record<string, unknown>) => Promise<unknown>;
      };
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        if (
          method === "_acpmux/events" &&
          params.beforeSeq !== undefined &&
          Number(params.limit) > 1 &&
          params.promptIndex !== true
        ) {
          olderReads.push({ ...params });
        }
        return answer(method, params);
      };
    }
  }
  let socket: Host | undefined;
  let snapshot: any;
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (next: unknown) => {
      snapshot = next;
    },
    undefined,
    () => {
      socket = new Host();
      return socket as unknown as WebSocket;
    },
  );
  try {
    await client.select(socket!.seedLoadSession(2000));
    await drain();
    const beforeRows = snapshot.rows.length;
    const beforeFrom = snapshot.historyFrom;
    const readsAfterOpen = olderReads.length;

    // Silent warm-up fetches 1 full 2 MiB page into olderAhead without changing committed rows.
    client.warmOlderAhead(1);
    client.warmOlderAhead(1); // idempotent
    await drain();
    expect(olderReads.length).toBe(readsAfterOpen + 1);
    const warmReq = olderReads.at(-1)!;
    const warmBefore = Number(warmReq.beforeSeq);
    expect(warmBefore).toBeLessThanOrEqual(beforeFrom);
    expect(warmReq.maxBytes).toBe(2 * 1024 * 1024);
    expect(snapshot.rows.length).toBe(beforeRows);
    expect(snapshot.historyFrom).toBe(beforeFrom);

    // First upward loadOlder consumes the warmed page without re-requesting `warmBefore`.
    await client.loadOlder(undefined, false, true, true);
    expect(snapshot.historyFrom).toBeLessThan(beforeFrom);
    expect(snapshot.rows.length).toBeGreaterThan(beforeRows);
    const readsForWarmBefore = olderReads.filter((req) => req.beforeSeq === warmBefore);
    expect(readsForWarmBefore).toHaveLength(1);
  } finally {
    client.close();
  }
}, 60_000);
