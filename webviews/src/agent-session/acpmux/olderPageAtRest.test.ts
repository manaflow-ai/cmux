// An older-history ask the reader is not scrolling up for reads one short page and nothing ahead; one
// made while they scroll up reads the big page and pages ahead (#42298's fast scrub). After a chat
// switch the transcript asks at rest (the open fills the view, or sits within its margin of the loaded
// top). With #42298 that ask read a 1 MiB page plus four more ahead, and drawing them was the switch's
// settle: chat_switch.god.unread.settled 152 -> 464 ms (bench/chat-switch.bench.ts, perf issue 24569).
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

const TURNS = 2000;

/// Reads started after an ask settle once the client has had a few turns of the event loop.
const drain = async () => {
  // fixed-wait: the read-ahead chain runs on the mock's immediate answers; a few ticks end it.
  for (let tick = 0; tick < 20; tick++) await new Promise((resolve) => setTimeout(resolve, 5));
};

async function openChat() {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  /// Each older read, including both cursor bounds when finishing a cut turn.
  const reads: { beforeSeq: number; afterSeq?: number; maxBytes: number; limit: number }[] = [];
  class Host extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as {
        answer: (method: string, params: Record<string, unknown>) => Promise<unknown>;
      };
      const answer = hooks.answer.bind(this);
      hooks.answer = async (method, params) => {
        if (method === "_acpmux/events" && params.beforeSeq !== undefined && params.promptIndex !== true)
          reads.push({
            beforeSeq: Number(params.beforeSeq),
            afterSeq: typeof params.afterSeq === "number" ? params.afterSeq : undefined,
            maxBytes: Number(params.maxBytes),
            limit: Number(params.limit),
          });
        return answer(method, params);
      };
    }
  }
  let socket: Host | undefined;
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    () => {},
    undefined,
    () => {
      socket = new Host();
      return socket as unknown as WebSocket;
    },
  );
  await client.select(socket!.seedLoadSession(TURNS));
  // The open's own backfill (one rest page after first paint) is not the ask under test.
  await drain();
  reads.length = 0;
  return { client, reads };
}

test("an older ask at rest reads one short page and none ahead", async () => {
  const { client, reads } = await openChat();
  try {
    await client.loadOlder(undefined, false, false);
    await drain();
    expect(reads).toHaveLength(1);
    expect(reads[0]?.afterSeq).toBeUndefined();
    expect(reads[0]?.maxBytes).toBe(256 * 1024);
    expect(reads[0]?.limit).toBe(400);
  } finally {
    client.close();
  }
}, 60_000);

test("an older ask while the reader scrolls up reads the big page and pages ahead", async () => {
  const { client, reads } = await openChat();
  try {
    await client.loadOlder(undefined, false, true);
    await drain();
    const pages = reads.filter((read) => read.afterSeq === undefined);
    expect(pages[0]?.maxBytes).toBe(2 * 1024 * 1024);
    expect(pages[0]?.limit).toBe(4000);
    expect(pages.length).toBeGreaterThan(1);
    const asked = reads.length;
    await client.loadOlder(undefined, false, true);
    await drain();
    const next = reads.slice(asked);
    // Completing a cut turn has its own budget and is bounded to the same prompt throughout.
    const cutTurn = next.filter((read) => read.afterSeq !== undefined);
    expect(cutTurn.length).toBeLessThanOrEqual(8);
    const cutAfter = cutTurn[0]?.afterSeq;
    if (cutAfter !== undefined) {
      expect(cutTurn.every((read) => read.afterSeq === cutAfter && read.beforeSeq > cutAfter)).toBe(true);
    }
    // Ordinary reads reuse the cached pages and extend their chain by at most four new pages.
    const nextPages = next.filter((read) => read.afterSeq === undefined);
    expect(nextPages.length).toBeLessThanOrEqual(4);
    const previousCursors = new Set(pages.map((read) => read.beforeSeq));
    expect(nextPages.filter((read) => previousCursors.has(read.beforeSeq))).toEqual([]);
  } finally {
    client.close();
  }
}, 60_000);
