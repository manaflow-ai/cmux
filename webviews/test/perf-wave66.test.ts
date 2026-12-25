import { describe, expect, test } from "bun:test";
import { AcpWireLog, MAX_ENTRIES, MAX_PAYLOAD_CHARS, MAX_TEXT_CHARS } from "../src/agent-session/acpmux/wire";
import { toolImages, MAX_TOOL_IMAGES } from "../src/agent-session/acpmux/toolImages";
import {
  createViewerAnnotationStore,
  sameViewerAnnotation,
  type ViewerAnnotation,
} from "../src/annotations/viewerAnnotationStore";
import {
  expandHome,
  folderMatches,
  launchIntent,
  launchRows,
  listingWanted,
  omnibarFolders,
} from "../src/agent-session/acpmux/newtab/launchRows";
import { actorLabel, keepUnchangedKeys, keyDate, keyRequestRows, keyRows } from "../src/pages/settings/keys";
import {
  foldsToHold,
  oneKeyPerMessageRun,
  rowsToHold,
  withoutHeldCalls,
  withoutHeldRows,
} from "../src/agent-session/acpmux/conversation/turnEndHold";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("perf-wave66: wire.AcpWireLog ring buffer", () => {
  test("preserves exact FIFO ordering, eviction by count and bytes, latency ring, and clear", () => {
    let t = 1000;
    let clk = 0;
    const log = new AcpWireLog(
      () => ++t,
      () => (clk += 5),
    );
    // Push more than MAX_ENTRIES frames and verify wrap-around & latency stats
    const total = MAX_ENTRIES + 50;
    for (let i = 0; i < total; i += 1) {
      const req = JSON.stringify({ jsonrpc: "2.0", id: i, method: "ping" });
      log.sent(req, "ping", i);
      const res = JSON.stringify({ jsonrpc: "2.0", id: i, result: { ok: true } });
      log.received(res, { jsonrpc: "2.0", id: i, result: { ok: true } });
    }
    const entries = log.entries();
    const stats = log.stats();
    expect(entries.length).toBe(MAX_ENTRIES);
    expect(stats.entries).toBe(MAX_ENTRIES);
    expect(stats.dropped).toBe(total * 2 - MAX_ENTRIES);
    expect(stats.oldestSeq).toBe(entries[0]!.seq);
    expect(entries[entries.length - 1]!.seq).toBe(total * 2);
    expect(stats.latencyP50Ms).toBe(5);
    expect(stats.latencyMaxMs).toBe(5);

    // Byte-cap eviction before ring reaches MAX_ENTRIES (tests head > 0 grow path)
    log.clear();
    expect(log.entries()).toEqual([]);
    const chunk = "a".repeat(MAX_PAYLOAD_CHARS);
    const needed = Math.ceil(MAX_TEXT_CHARS / MAX_PAYLOAD_CHARS) + 3;
    for (let i = 0; i < needed; i += 1) log.received(chunk, null);
    expect(log.stats().textChars).toBeLessThanOrEqual(MAX_TEXT_CHARS);
    expect(log.stats().dropped).toBeGreaterThan(0);
    // Now push small entries to grow past the post-eviction head > 0 ring
    for (let i = 0; i < 20; i += 1) log.received('{"method":"x"}', { method: "x" });
    const afterGrow = log.entries();
    for (let i = 1; i < afterGrow.length; i += 1) {
      expect(afterGrow[i]!.seq).toBe(afterGrow[i - 1]!.seq + 1);
    }
  });

  test("handles byte-cap wrap back to logHead === 0 while logSize < logRing.length and matches shift oracle", () => {
    let now = 1000;
    const log = new AcpWireLog(
      () => ++now,
      () => now,
    );
    const oracle: { seq: number; len: number }[] = [];
    let oracleBytes = 0;
    let oracleDropped = 0;
    let oracleSeq = 1;

    const pushBoth = (text: string) => {
      log.received(text, null);
      const len = Math.min(text.length, MAX_PAYLOAD_CHARS);
      oracle.push({ seq: oracleSeq++, len });
      oracleBytes += len;
      while (oracle.length > MAX_ENTRIES || (oracleBytes > MAX_TEXT_CHARS && oracle.length > 1)) {
        const dropped = oracle.shift()!;
        oracleBytes -= dropped.len;
        oracleDropped += 1;
      }
    };

    // Phase 1: Fill past byte cap (128 * 16KB = 2MB -> ring capacity ~129), then keep pushing
    // 16KB frames so logHead wraps all the way around back to 0 while logSize < logRing.length.
    const big = "x".repeat(MAX_PAYLOAD_CHARS);
    for (let i = 0; i < 300; i += 1) {
      pushBoth(big);
      if (i % 13 === 0) {
        // Push a small entry right when logHead may be 0 and logSize < logRing.length
        pushBoth("tiny");
      }
    }
    // Phase 2: Mixed-size pseudo-random fuzz pushing across byte-cap evictions, ring growth, and count cap
    let seed = 0x1234567;
    for (let i = 0; i < 1200; i += 1) {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      const mode = seed % 5;
      const payload = mode === 0 ? big : mode === 1 ? "m".repeat(4096) : mode === 2 ? "s".repeat(256) : "ok";
      pushBoth(payload);
      if (i % 100 === 99) {
        const entries = log.entries();
        const stats = log.stats();
        expect(entries.length).toBe(oracle.length);
        expect(entries.every((e) => e !== undefined)).toBe(true);
        expect(entries.map((e) => e.seq)).toEqual(oracle.map((o) => o.seq));
        expect(stats.entries).toBe(oracle.length);
        expect(stats.textChars).toBe(oracleBytes);
        expect(stats.dropped).toBe(oracleDropped);
        expect(stats.oldestSeq).toBe(oracle[0]?.seq);
      }
    }
  });
});

describe("perf-wave66: viewerAnnotationStore", () => {
  type DiffAnn = ViewerAnnotation<{ kind: "diff"; path: string; line?: number; number?: number; extra?: unknown }>;

  test("sameViewerAnnotation matches canonical JSON across key order, empty annotation, Date/boxed/NaN, BigInt", () => {
    const a: DiffAnn = {
      id: "1",
      text: "hello",
      annotation: "",
      number: 1,
      source: { messageId: "m1", startOffset: 0, endOffset: 5 },
      where: { kind: "diff", path: "a.ts", line: 10, number: 7 },
    };
    const b: DiffAnn = {
      where: { number: 7, line: 10, path: "a.ts", kind: "diff" },
      source: { endOffset: 5, startOffset: 0, messageId: "m1" },
      number: 99,
      text: "hello",
      id: "1",
    };
    expect(sameViewerAnnotation(a, b)).toBe(true);
    // Nested `number` IS compared (only top-level `number` is ignored)
    expect(sameViewerAnnotation(a, { ...b, where: { ...b.where, number: 8 } })).toBe(false);
    // Date vs ISO string and NaN vs null match JSON.stringify semantics
    const d = new Date(1700000000000);
    expect(
      sameViewerAnnotation(
        { ...a, where: { ...a.where, extra: [d, Number.NaN, undefined] } },
        { ...b, where: { ...b.where, extra: [d.toISOString(), null, null] } },
      ),
    ).toBe(true);
    // BigInt throws TypeError matching JSON.stringify
    expect(() =>
      sameViewerAnnotation({ ...a, where: { ...a.where, extra: 1n } }, { ...b, where: { ...b.where, extra: 2n } }),
    ).toThrow(TypeError);

    // Store receive settles matching pending edits and keeps non-matching pending edits
    const store = createViewerAnnotationStore<DiffAnn, string>((v) => v as DiffAnn);
    store.change("1", { ...a, annotation: "comment" });
    store.receive(
      {
        annotations: [
          { ...b, annotation: "comment" },
          { ...b, id: "2", text: "second" },
        ],
      },
      "scope-a",
    );
    expect(store.now().map((item) => item.id)).toEqual(["1", "2"]);
    // Scope switch clears pending
    store.change("3", { ...a, id: "3" });
    store.receive({ annotations: [] }, "scope-b");
    expect(store.now()).toEqual([]);
  });
});

describe("perf-wave66: toolImages", () => {
  test("fast-guards non-media logs, caps at MAX_TOOL_IMAGES, and strips trailing punctuation", () => {
    const plain = toolImages({
      id: "t1",
      title: "test",
      kind: "execute",
      command: "cargo test",
      status: "completed",
      output: "compiling /src/main.rs\npassed 100 tests\n",
    });
    expect(plain).toEqual([]);

    const many = toolImages({
      id: "t2",
      title: "shots",
      kind: "execute",
      command: "shots",
      status: "completed",
      output: Array.from({ length: MAX_TOOL_IMAGES + 4 }, (_, i) => `saved /tmp/shot_${i}.png.`).join("\n"),
    });
    expect(many.length).toBe(MAX_TOOL_IMAGES);
    expect(many[0]).toBe("/tmp/shot_0.png");

    // Repeated calls do not leak IMAGE_PATH.lastIndex
    const repeat = toolImages({
      id: "t3",
      title: "shot",
      kind: "execute",
      command: "shot",
      status: "completed",
      output: "wrote /tmp/single.webp!",
    });
    expect(repeat).toEqual(["/tmp/single.webp"]);
  });
});

describe("perf-wave66: launchRows", () => {
  test("preserves path folding, root slash, listing completion, and agent matching", () => {
    const agents = [
      { id: "claude", name: "Claude Code" },
      { id: "codex", name: "Codex" },
    ];
    expect(expandHome("~/app", "/Users/me/")).toBe("/Users/me/app");
    expect(launchIntent("claude code ~/app", agents)?.agents.map((a) => a.id)).toEqual(["claude"]);
    expect(listingWanted("/model", agents, "/Users/me")).toBeUndefined();
    expect(listingWanted("/Users/me/ap", agents, "/Users/me")).toBe("/Users/me");

    const known = ["/Users/me/Projects/Alpha/", "/Users/me/Projects/Beta"];
    const matches = folderMatches("~/Projects/a", known, {
      home: "/Users/me",
      listing: { parent: "/Users/me/Projects", folders: ["alpha-2", "alpha"] },
    });
    expect(matches).toEqual(["/Users/me/Projects/Alpha", "/Users/me/Projects/alpha-2", "/Users/me/Projects/alpha"]);
    const exactMatch = folderMatches("~/Projects/alpha", known, {
      home: "/Users/me",
      listing: { parent: "/Users/me/Projects", folders: ["alpha-2", "alpha"] },
    });
    expect(exactMatch).toEqual(["/Users/me/Projects/alpha", "/Users/me/Projects/Alpha", "/Users/me/Projects/alpha-2"]);

    const rows = launchRows("codex ~/Projects/Beta", {
      agents,
      folders: known,
      defaultAgent: "claude",
      home: "/Users/me",
    });
    expect(rows.named).toBe(true);
    expect(rows.rows[0]?.folder).toBe("/Users/me/Projects/Beta");
    expect(omnibarFolders([{ cwd: "/Users/me" }, { cwd: "/Users/me/code/app//" }], [])).toEqual(["/Users/me/code/app"]);
  });
});

describe("perf-wave66: settings/keys", () => {
  test("sorts deterministically with intl.Collator, keeps unchanged rows, and formats keyDate", () => {
    const now = new Date(2026, 5, 15, 14, 30, 0).getTime();
    const sameDay = new Date(2026, 5, 15, 9, 15, 0).getTime();
    const earlierDay = new Date(2026, 5, 10, 9, 15, 0).getTime();
    const state = {
      keys: [
        {
          id: "k-b",
          name: "B",
          state: "live" as const,
          created_at: new Date(now).toISOString(),
          stores: ["keychain"],
          uses: [
            { target: "keychain", count: 1 },
            { target: "worker", count: 2 },
          ],
          by: "CLAUDE_CODE_SESSION_ID=1234567890",
        },
        {
          id: "k-a",
          name: "A",
          state: "live" as const,
          created_at: new Date(now).toISOString(),
        },
        {
          id: "k-exp",
          name: "E",
          state: "expired" as const,
          created_at: new Date(now + 1000).toISOString(),
        },
      ],
      requests: [
        {
          id: "r-2",
          name: "R2",
          purpose: "deploy",
          hosts: [],
          requester: "user=leo",
          asked_at: new Date(now).toISOString(),
        },
        {
          id: "r-1",
          name: "R1",
          purpose: "deploy",
          hosts: [],
          requester: "user=leo",
          asked_at: new Date(now).toISOString(),
        },
      ],
    };
    const rows1 = keyRows(state, now);
    expect(rows1.map((r) => r.id)).toEqual(["k-a", "k-b", "k-exp"]);
    expect(rows1[1]!.places).toEqual(["keychain", "worker ×2"]);
    expect(rows1[1]!.by).toBe("Claude Code · 12345678");
    const rows2 = keepUnchangedKeys(rows1, keyRows(state, now));
    expect(rows2[0]).toBe(rows1[0]);
    expect(keyRequestRows(state).map((r) => r.id)).toEqual(["r-1", "r-2"]);
    expect(actorLabel("user=leo")).toBe("leo");
    expect(keyDate(sameDay, now, "en-US")).toContain("9:15");
    expect(keyDate(earlierDay, now, "en-US")).toContain("Jun");
  });
});

describe("perf-wave66: turnEndHold", () => {
  test("fast-exits when viewport rows remain present and preserves returning-run hold behavior", () => {
    const r0: AcpmuxRow = { id: "u0", kind: "user", at: 1, version: 1 };
    const r1: AcpmuxRow = { id: "a1", kind: "assistant", at: 2, version: 1 };
    const r2: AcpmuxRow = { id: "act1", kind: "activity", at: 3, version: 1, items: [] };
    const r3: AcpmuxRow = { id: "a2", kind: "assistant", at: 4, version: 1 };
    const rows = [r0, r1, r2, r3];
    const before = [r0, r1, r3];
    const drawn = [r0, r1, r2, r3];
    expect(foldsToHold(rows, drawn, before, 0, ["a1", "a2"], new Set())).toEqual([]);
    expect(rowsToHold(rows, drawn, before, 0, ["a1", "a2"])).toEqual(["act1"]);
    expect(withoutHeldRows(rows, new Set(["act1"])).map((r) => r.id)).toEqual(["u0", "a1", "a2"]);
    expect(withoutHeldCalls(rows, new Set(["missing"]))).toBe(rows);
    expect(oneKeyPerMessageRun(["k1"], drawn, 0)).toEqual(["k1"]);
  });
});
