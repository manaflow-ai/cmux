import { expect, test } from "bun:test";
import { EARLY_RPC_ID, type EarlyWire } from "./earlyOpen";
import { EarlyFrames } from "./earlyWire";
import { OPEN_PAGE_BYTES, plainAttach } from "../attachParams";

test("EarlyFrames reuses an early non-settled attach when the bundle guesses settled: true on a daemon without settled-attach-v1", async () => {
  const earlyParams = plainAttach("s-1", {
    settled: false,
    visible: true,
    local: true,
    maxBytes: OPEN_PAGE_BYTES,
  });
  const guessedParams = plainAttach("s-1", {
    settled: true,
    visible: true,
    attending: true,
    local: true,
    maxBytes: OPEN_PAGE_BYTES,
    limit: 400,
  });
  const wire: EarlyWire = {
    connection: 1,
    session: "s-1",
    settledCapable: false,
    asks: [
      {
        id: EARLY_RPC_ID + 1,
        method: "_acpmux/attach",
        params: JSON.stringify(earlyParams),
        at: 100,
      },
    ],
    inbox: [],
    now: () => 200,
  };
  const delivered: string[] = [];
  const frames = new EarlyFrames(wire, (frame) => delivered.push(frame));

  // Early reply arrives before the bundle sends its guessed attach.
  frames.incoming(JSON.stringify({ jsonrpc: "2.0", id: EARLY_RPC_ID + 1, result: { events: [], lastSeq: 12 } }));
  expect(delivered).toHaveLength(0);

  // Bundle sends guessed settled: true attach — must claim the early reply instead of re-sending.
  const claimed = frames.outgoing(
    JSON.stringify({ jsonrpc: "2.0", id: 42, method: "_acpmux/attach", params: guessedParams }),
  );
  expect(claimed).toBe(true);
  await Promise.resolve();
  expect(delivered).toHaveLength(1);
  expect(JSON.parse(delivered[0]!)).toEqual({
    jsonrpc: "2.0",
    id: 42,
    result: { events: [], lastSeq: 12 },
  });
});

test("EarlyFrames does not match guessed settled: true attach when sessionId or visible differs or settledCapable is true", () => {
  const earlyParams = plainAttach("s-1", {
    settled: false,
    visible: true,
    local: true,
    maxBytes: OPEN_PAGE_BYTES,
  });
  const wrongSession = plainAttach("s-2", {
    settled: true,
    visible: true,
    local: true,
    maxBytes: OPEN_PAGE_BYTES,
  });
  const sameSessionSettled = plainAttach("s-1", {
    settled: true,
    visible: true,
    local: true,
    maxBytes: OPEN_PAGE_BYTES,
  });

  const make = (settledCapable: boolean) =>
    new EarlyFrames(
      {
        connection: 1,
        session: "s-1",
        settledCapable,
        asks: [{ id: EARLY_RPC_ID + 1, method: "_acpmux/attach", params: JSON.stringify(earlyParams), at: 100 }],
        inbox: [],
        now: () => 200,
      },
      () => undefined,
    );

  expect(
    make(false).outgoing(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "_acpmux/attach", params: wrongSession })),
  ).toBe(false);
  expect(
    make(true).outgoing(
      JSON.stringify({ jsonrpc: "2.0", id: 2, method: "_acpmux/attach", params: sameSessionSettled }),
    ),
  ).toBe(false);
});
