import { describe, expect, test } from "bun:test";
import { latestFrameEvent, frameEvents, type ActivityEvent } from "../src/agent-activity/model";
import { queryTerms } from "../src/pages/settings/search";
import { ChiefWire, type ChiefIdentity, type SocketLike } from "../src/chief-web/wire";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("Wave 91 — agent-activity latestFrameEvent zero-alloc reverse scan", () => {
  test("finds newest displayable frame without allocating a filtered frames array", () => {
    const events: ActivityEvent[] = [
      { seq: 1, kind: "click" } as ActivityEvent,
      { seq: 2, kind: "frame", beforeFrame: { path: "/tmp/a.png" } } as unknown as ActivityEvent,
      { seq: 3, kind: "type" } as ActivityEvent,
      { seq: 4, kind: "frame", afterFrame: { path: "/tmp/b.png" } } as unknown as ActivityEvent,
      { seq: 5, kind: "click" } as ActivityEvent,
    ];
    expect(latestFrameEvent(events)?.seq).toBe(4);
    expect(latestFrameEvent(events)).toBe(frameEvents(events).at(-1));
    expect(latestFrameEvent([{ seq: 1, kind: "click" } as ActivityEvent])).toBeUndefined();
    expect(latestFrameEvent([])).toBeUndefined();
  });
});

describe("Wave 91 — settings search queryTerms fast path", () => {
  test("returns empty array for blank queries and splits trimmed terms without empty entries", () => {
    expect(queryTerms("")).toEqual([]);
    expect(queryTerms("   \t\n  ")).toEqual([]);
    expect(queryTerms("  Font   Size  ")).toEqual(["font", "size"]);
  });
});

describe("Wave 91 — ChiefWire single-pass participants, author, message, and live snapshot", () => {
  test("parses head participants, resolves chief/agent author, and applies live snapshots cleanly", async () => {
    let socket!: {
      onopen: (() => void) | null;
      onmessage: SocketLike["onmessage"];
      onclose: SocketLike["onclose"];
      send(data: string): void;
      close(): void;
    };
    let latestCommitted: AcpmuxRow[] = [];
    let latestLive: AcpmuxRow[] = [];
    const identity: ChiefIdentity = {
      handle: "sam",
      mainConversationId: "conv-1",
      chiefId: "agent_chief",
    };
    const wire = new ChiefWire(
      {
        identity,
        ticket: async () => ({ ticket: "tok", websocketUrl: "wss://example.invalid/ws" }),
        open: () => {
          socket = { onopen: null, onmessage: null, onclose: null, send: () => {}, close: () => {} };
          return socket;
        },
      },
      {
        rows: (committed, live) => {
          latestCommitted = committed;
          latestLive = live;
        },
        connection: () => {},
        machineLogin: () => {},
      },
    );
    wire.connect();
    await Promise.resolve();
    await Promise.resolve();
    socket.onopen?.();
    await socket.onmessage?.({
      data: JSON.stringify({ t: "welcome", principal: { user: "u-1" } }),
    });
    await socket.onmessage?.({
      data: JSON.stringify({
        t: "snapshot",
        stream: "conv:conv-1",
        seq: 1,
        state: {
          id: "conv-1",
          participants: [
            { id: "u-1", kind: "human", display_name: "Alice" },
            { id: "agent_helper", kind: "agent", display_name: "Helper" },
            { id: "agent_chief", kind: "agent", agent_class: "mux", display_name: "Chief" },
          ],
        },
        rows: {
          table: "msg",
          rows: [
            {
              key: "m-1",
              n: 1,
              row: {
                id: "m-1",
                conversation: "conv-1",
                seq: 1,
                author: "u-1",
                created_at: "2026-12-28T00:00:00Z",
                parts: [{ type: "text", text: "Hello" }, { type: "image", url: "https://example.com/a.png" }, null],
              },
            },
          ],
        },
      }),
    });
    expect(latestCommitted.length).toBe(1);
    expect(latestCommitted[0]!.text).toBe("Hello\n\nhttps://example.com/a.png");
    expect(latestCommitted[0]!.kind).toBe("user");
    expect(latestCommitted[0]!.author).toEqual({ id: "u-1", name: "Alice" });

    await socket.onmessage?.({
      data: JSON.stringify({
        type: "run.live",
        conversation: "conv-1",
        runs: [
          {
            run: "run-1",
            steps: [
              { step: "s-1", seq: 1, kind: "talk", text: "Working on it" },
              { step: "s-2", seq: 2, kind: "ignored", text: "skip me" },
            ],
          },
        ],
      }),
    });
    expect(latestLive.length).toBe(1);
    expect(latestLive[0]!.text).toBe("Working on it");
    wire.stop();
  });
});
