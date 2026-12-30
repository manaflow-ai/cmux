import { describe, expect, test } from "bun:test";
import { inboxMessages } from "../src/agent-session/acpmux/conversation/inboxNotice";
import { messageRunSummary } from "../src/agent-session/acpmux/conversation/messageRuns";
import { zipRetarget } from "../src/agent-session/acpmux/threadMinimap/model";
import { verifiedLooks } from "../src/pages/settings/customizeChecklist";

describe("wave 194 120Hz perf parity", () => {
  test("messageRunSummary preserves explicit order and fallback sent/work/received ordering", () => {
    const t = ((key: string, params?: Record<string, unknown>) => {
      if (key === "toolRun.separator") return ", ";
      if (key === "messageRun.sent.one") return "sent 1 message";
      if (key === "messageRun.sent.other") return `sent ${String(params?.n)} messages`;
      if (key === "messageRun.received.one") return "received 1 message";
      if (key === "messageRun.received.other") return `received ${String(params?.n)} messages`;
      return key;
    }) as never;

    const ordered = messageRunSummary(t, {
      sent: 2,
      received: 1,
      work: [],
      failed: 0,
      running: false,
      order: ["received", "sent"],
      rows: [],
      messages: [],
    });
    expect(ordered).toBe("Received 1 message, sent 2 messages");

    const fallback = messageRunSummary(t, {
      sent: 1,
      received: 3,
      work: [],
      failed: 0,
      running: false,
      order: [],
      rows: [],
      messages: [],
    });
    expect(fallback).toBe("Sent 1 message, received 3 messages");
  });

  test("inboxMessages filters non-string records and preserves fields", () => {
    const rows = inboxMessages([
      null,
      { from: "alice", text: "hello", promptId: "p1", at: 42 },
      { from: "bob", text: 123 },
      { from: "carol", fromName: "Carol", text: "world" },
    ]);
    expect(rows.length).toBe(2);
    expect(rows[0]).toMatchObject({ from: "alice", text: "hello", promptId: "p1", at: 42 });
    expect(rows[1]).toMatchObject({ from: "Carol", text: "world" });
  });

  test("zipRetarget updates existing motions, inserts new targets, and prunes settled zeroes", () => {
    const motions = new Map<number, { from: number; to: number; start: number; ms: number }>();
    zipRetarget(motions, 2, 6, 100);
    expect(motions.get(2)?.to).toBeGreaterThan(0);
    expect(motions.get(2)?.from).toBe(0);

    // Move hover away and verify old motion retargets toward 0 while new hover rises.
    zipRetarget(motions, 4, 6, 150);
    expect(motions.get(4)?.to).toBeGreaterThan(0);

    // A motion starting at 0 that retargets back to 0 at its start time is pruned cleanly.
    motions.set(0, { from: 0, to: 0.5, start: 5000, ms: 200 });
    zipRetarget(motions, undefined, 6, 5000);
    expect(motions.has(0)).toBe(false);
    for (const m of motions.values()) {
      expect(m.to).toBe(0);
    }
  });

  test("verifiedLooks skips waiting entries, non-look folders, and malformed JSON in sorted folder order", () => {
    const index = {
      repository: "manaflow-ai/cmux",
      root: "examples",
      ref: "main",
      entries: [{ path: "looks/waiting", needs: "pending" }, { path: "looks/ember" }],
    } as never;
    const setups = new Map<string, string>([
      ["looks/zebra", '{"id":"z","name":"Zebra","tagline":"Stripes"}'],
      ["looks/waiting", '{"id":"w","name":"Waiting"}'],
      ["looks/broken", "{not-json"],
      ["other/ignored", '{"id":"o","name":"Other"}'],
      ["looks/ember", '{"id":"e","name":"Ember"}'],
    ]);
    const looks = verifiedLooks(index, setups);
    expect(looks.map((l) => l.id)).toEqual(["e", "z"]);
    expect(looks[0]?.reference).toBe("manaflow-ai/cmux/examples/looks/ember@main");
    expect(looks[1]?.tagline).toBe("Stripes");
  });
});
