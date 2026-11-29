import { afterEach, expect, test } from "bun:test";
import type { AcpmuxDirectClient } from "../direct";
import { type EarlyClientDeps, resetEarlyClient, startEarlyClient, takeEarlyHandshake } from "./earlyClient";

type Connect = EarlyClientDeps["connect"];
type Args = Parameters<Connect>;

/// A page whose connect counts the sockets it opened and the clients it closed.
function page(answer: unknown, over: Partial<EarlyClientDeps> = {}) {
  const seen = {
    sockets: 0,
    closed: 0,
    readyAsks: 0,
    tails: [] as string[],
    connects: [] as Args[],
  };
  const client = { close: () => void (seen.closed += 1) } as unknown as AcpmuxDirectClient;
  const deps: EarlyClientDeps = {
    waits: () => true,
    ready: () => {
      seen.readyAsks += 1;
      return Promise.resolve(answer);
    },
    connect: ((...args: Args) => {
      seen.connects.push(args);
      args[3]?.(new URL("ws://bridge"), []);
      return Promise.resolve(client);
    }) as Connect,
    openSocket: () => {
      seen.sockets += 1;
      return {} as WebSocket;
    },
    readTail: (sessionId) => void seen.tails.push(sessionId),
    keepMs: 10_000,
    ...over,
  };
  return { seen, deps, client };
}

const plain = () => ({ transport: "acpmux-bridge", sessionId: "chat-1", port: 1 });
const turn = () => new Promise<void>((resolve) => setTimeout(resolve, 0));

afterEach(resetEarlyClient);

test("the effect adopts the early client: one handshake, one socket, one client", async () => {
  const host = plain();
  const { seen, deps, client } = page(host);
  startEarlyClient(deps);
  startEarlyClient(deps);
  await turn();
  expect(seen.readyAsks).toBe(1);
  expect(seen.sockets).toBe(1);
  expect(seen.tails).toEqual(["chat-1"]);

  // The client spoke before the pane was there: the newest snapshot is held for it.
  const early = seen.connects[0]!;
  early[1]({ n: 1 } as never);
  early[1]({ n: 2 } as never);

  const taken = takeEarlyHandshake()!;
  expect(await taken.ready).toBe(host);
  const got: unknown[] = [];
  let lost = 0;
  const adopted = await taken.clientFor(host)!.connect(
    host as never,
    (snapshot) => void got.push(snapshot),
    () => void (lost += 1),
  );
  expect(adopted).toBe(client);
  expect(got).toEqual([{ n: 2 }]);
  early[1]({ n: 3 } as never);
  expect(got).toEqual([{ n: 2 }, { n: 3 }]);
  early[2]!();
  expect(lost).toBe(1);

  taken.settle(false);
  await turn();
  expect(seen.sockets).toBe(1);
  expect(seen.connects.length).toBe(1);
  expect(seen.closed).toBe(0);
  // Every later connect is the pane's own.
  expect(takeEarlyHandshake()).toBeUndefined();
});

test("a double-invoked effect adopts the same client and opens no second socket", async () => {
  const host = plain();
  const { seen, deps, client } = page(host);
  startEarlyClient(deps);
  const first = takeEarlyHandshake()!;
  // Taken: a second effect running beside the first asks its own handshake.
  expect(takeEarlyHandshake()).toBeUndefined();
  await first.ready;
  // The first effect was cancelled before it connected; the remount takes the start in the same task.
  first.settle(true);
  const second = takeEarlyHandshake()!;
  await turn();
  expect(seen.closed).toBe(0);
  expect(await second.clientFor(host)!.connect(host as never, () => undefined)).toBe(client);
  second.settle(false);
  await turn();
  expect(seen.sockets).toBe(1);
  expect(seen.closed).toBe(0);
});

test("an early client is closed when the pane unmounts before it connects", async () => {
  const { seen, deps } = page(plain());
  startEarlyClient(deps);
  const taken = takeEarlyHandshake()!;
  await taken.ready;
  taken.settle(true);
  await turn();
  await turn();
  expect(seen.closed).toBe(1);
  expect(takeEarlyHandshake()).toBeUndefined();
});

test("an early client no pane ever takes is closed at its bound", async () => {
  const { seen, deps } = page(plain(), { keepMs: 0 });
  startEarlyClient(deps);
  await turn();
  await turn();
  expect(seen.sockets).toBe(1);
  expect(seen.closed).toBe(1);
  expect(takeEarlyHandshake()).toBeUndefined();
});

test("a connect the pane makes on another answer closes the early client", async () => {
  const host = plain();
  const { seen, deps } = page(host);
  startEarlyClient(deps);
  const taken = takeEarlyHandshake()!;
  await taken.ready;
  // The pane's host is not the handshake's own object (a handed cloud start replaced it).
  expect(taken.clientFor({ ...host })).toBeUndefined();
  taken.settle(false);
  await turn();
  expect(seen.closed).toBe(1);
});

test("an early client lost before the pane took it is not adopted", async () => {
  const host = plain();
  const { seen, deps } = page(host);
  startEarlyClient(deps);
  const taken = takeEarlyHandshake()!;
  await taken.ready;
  seen.connects[0]![2]!();
  expect(taken.clientFor(host)).toBeUndefined();
  taken.settle(false);
  await turn();
  expect(seen.closed).toBe(1);
});

test("fallback unchanged: no boot handshake, no early start", async () => {
  const { seen, deps } = page(plain(), { waits: () => false });
  startEarlyClient(deps);
  await turn();
  expect(seen.readyAsks).toBe(0);
  expect(seen.sockets).toBe(0);
  expect(takeEarlyHandshake()).toBeUndefined();
});

test("fallback unchanged: a daemon port, a new chat or a refused handshake builds no early client", async () => {
  for (const answer of [
    { transport: "websocket", sessionId: "chat-1", port: 1 },
    { transport: "acpmux-bridge", port: 1 },
    { transport: "acpmux-bridge", sessionId: "chat-1", newSession: true },
    { status: "connecting" },
  ]) {
    const { seen, deps } = page(answer);
    startEarlyClient(deps);
    const taken = takeEarlyHandshake()!;
    // The pane still gets the one handshake's answer, and connects as before.
    expect(await taken.ready).toBe(answer);
    expect(taken.clientFor(answer)).toBeUndefined();
    taken.settle(false);
    await turn();
    expect(seen.readyAsks).toBe(1);
    expect(seen.sockets).toBe(0);
    expect(seen.closed).toBe(0);
    resetEarlyClient();
  }
  const refused = page(undefined, { ready: () => Promise.reject(new Error("no host")) });
  startEarlyClient(refused.deps);
  const taken = takeEarlyHandshake()!;
  await expect(taken.ready).rejects.toThrow("no host");
  taken.settle(false);
  expect(refused.seen.sockets).toBe(0);
});
