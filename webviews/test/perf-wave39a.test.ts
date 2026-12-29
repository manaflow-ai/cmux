import { describe, expect, test } from "bun:test";
import { Schema } from "@milkdown/kit/prose/model";
import {
  environmentDigit,
  environmentForDigit,
  environmentSections,
  knownMachines,
  numberedEnvironments,
  orderEnvironments,
  peerCloudRegistriesFromStatus,
  savedEnvironmentLabel,
  savedEnvironmentReady,
  withSavedEnvironment,
  type Environment,
  type SavedEnvironment,
} from "../src/agent-session/acpmux/environments";
import { AskTracker, type PendingEntry } from "../src/agent-session/acpmux/needsYou/asks";
import {
  queuedStartingSends,
  startingIn,
  StartingSends,
  withStartingPrompt,
  withWakingPrompts,
  type StartingSend,
} from "../src/agent-session/acpmux/startingSends";
import {
  findSession,
  noteReplaced,
  replacedFrom,
  replacedSince,
  SessionIndex,
  sessionIndex,
  STEPS,
} from "../src/agent-session/acpmux/sessionIndex";
import { ChiefRanking, SteerQueueReader, chiefRankedBySort } from "../src/agent-session/acpmux/sessionReaders";
import { STALLED_MS, steerQueue } from "../src/agent-session/acpmux/steerQueue/model";
import type { SteerAct } from "../src/agent-session/acpmux/steerQueue/log";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import { parseDiffLanguagePack, textMateGrammarProblem } from "../src/diff-languages/pack";
import {
  callIds,
  descendants,
  subagentProcesses,
  withChatEnds,
  worktreeOfRows,
} from "../src/agent-session/acpmux/session-info/subagentScope";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import type { SummaryBackgroundTask } from "../src/agent-session/acpmux/summary/sessionSummary";
import type { SessionInfoProcess } from "../src/agent-session/acpmux/session-info/processes";
import { BlockIndex, type IndexScheme } from "../src/pages/markdown/headingIndex";

describe("wave 39A: environments.ts parity & edge cases", () => {
  test("environmentSections classifies local, autocloud, explicit groups, and SSH pools", () => {
    const envs: Environment[] = [
      { id: "local", label: "This Mac", kind: "local" },
      {
        id: "auto",
        label: "mac-auto-1",
        kind: "ssh",
        autoCloud: { tier: "pro" } as unknown as Environment["autoCloud"],
      },
      { id: "p1", label: "gcp-lane-1", kind: "ssh" },
      { id: "p2", label: "gcp-lane-2", kind: "ssh", state: "offline" },
      { id: "p3", label: "gcp-lane-10", kind: "ssh" },
      { id: "pair1", label: "mini_1", kind: "ssh" },
      { id: "pair2", label: "mini_2", kind: "ssh" },
      { id: "forcedOwn", label: "gcp-lane-4", kind: "ssh", group: "own" },
      { id: "forcedAgent", label: "solo", kind: "ssh", group: "agent" },
      { id: "digitsOnly", label: "12345", kind: "ssh" },
      { id: "dashDigit", label: "-1", kind: "ssh" },
      { id: "doubleSep1", label: "box--1", kind: "ssh" },
      { id: "doubleSep2", label: "box--2", kind: "ssh" },
      { id: "doubleSep3", label: "box--3", kind: "ssh" },
      { id: "multiline", label: "line1\nline2-1", kind: "ssh" },
      { id: "cloud1", label: "vm-a", kind: "cloud" },
    ];
    const sections = environmentSections(envs);
    expect(sections.get("local")).toBe("local");
    expect(sections.get("auto")).toBe("autocloud");
    expect(sections.get("p1")).toBe("fleet");
    expect(sections.get("p2")).toBe("fleet");
    expect(sections.get("p3")).toBe("fleet");
    expect(sections.get("pair1")).toBe("mine");
    expect(sections.get("pair2")).toBe("mine");
    expect(sections.get("forcedOwn")).toBe("mine");
    expect(sections.get("forcedAgent")).toBe("fleet");
    expect(sections.get("digitsOnly")).toBe("mine");
    expect(sections.get("dashDigit")).toBe("mine");
    expect(sections.get("doubleSep1")).toBe("fleet");
    expect(sections.get("doubleSep2")).toBe("fleet");
    expect(sections.get("doubleSep3")).toBe("fleet");
    expect(sections.get("multiline")).toBe("mine");
    expect(sections.get("cloud1")).toBe("fleet");
  });

  test("orderEnvironments and numberedEnvironments preserve section, ready, and numeric collation order", () => {
    const envs: Environment[] = [
      { id: "c2", label: "cloud-10", kind: "cloud", state: "connected" },
      { id: "c1", label: "cloud-2", kind: "cloud", state: "offline" },
      { id: "c3", label: "cloud-2-ok", kind: "cloud", state: "connected" },
      { id: "m2", label: "box-10", kind: "ssh", state: "connected" },
      { id: "m1", label: "box-2", kind: "ssh", state: "connected" },
      { id: "m3", label: "studio-1", kind: "ssh", state: "offline" },
      { id: "pool1", label: "lane-10", kind: "ssh", state: "connected" },
      { id: "pool2", label: "lane-2", kind: "ssh", state: "offline" },
      { id: "pool3", label: "lane-3", kind: "ssh", state: "offline" },
      { id: "local", label: "This Mac", kind: "local" },
    ];
    const ordered = orderEnvironments(envs);
    expect(ordered.map((e) => e.id)).toEqual(["local", "m1", "m2", "m3", "c3", "c2", "pool1", "c1", "pool2", "pool3"]);
    // Unready pool2/pool3 still count toward POOL_MIN so pool1 stays in fleet (after mine).
    const numbered = numberedEnvironments(envs);
    expect(numbered.map((e) => e.id)).toEqual(["local", "m1", "m2", "c3", "c2", "pool1"]);
    expect(environmentForDigit(envs, 1)?.id).toBe("local");
    expect(environmentForDigit(envs, 6)?.id).toBe("pool1");
    expect(environmentForDigit(envs, 0)).toBeUndefined();
    expect(environmentForDigit(envs, 10)).toBeUndefined();
    expect(environmentForDigit(envs, 1.5)).toBeUndefined();

    // Caps at 9 ready environments even when >9 ready exist across sections
    const manyReady: Environment[] = Array.from({ length: 15 }, (_, i) => ({
      id: `m-${i}`,
      label: `dev-${i}`,
      kind: "ssh" as const,
      group: "own" as const,
      state: "connected",
    }));
    expect(numberedEnvironments(manyReady)).toHaveLength(9);
  });

  test("peerCloudRegistriesFromStatus, environmentDigit, savedEnvironment helpers, and knownMachines", () => {
    expect(peerCloudRegistriesFromStatus(null)).toEqual({});
    expect(
      peerCloudRegistriesFromStatus({
        peers: [
          null,
          { name: "vm1", cloudRegistryId: "reg1" },
          { name: "", cloudRegistryId: "reg2" },
          { name: "vm3", cloudRegistryId: "" },
          { name: "vm4", cloudRegistryId: 42 },
        ],
      }),
    ).toEqual({ vm1: "reg1" });

    expect(environmentDigit({ altKey: true, metaKey: true, ctrlKey: false, shiftKey: false, code: "Digit1" })).toBe(1);
    expect(environmentDigit({ altKey: true, metaKey: true, ctrlKey: false, shiftKey: false, code: "Digit9" })).toBe(9);
    expect(
      environmentDigit({ altKey: true, metaKey: true, ctrlKey: false, shiftKey: false, code: "Digit0" }),
    ).toBeUndefined();
    expect(
      environmentDigit({ altKey: true, metaKey: true, ctrlKey: false, shiftKey: true, code: "Digit2" }),
    ).toBeUndefined();

    expect(
      savedEnvironmentLabel({ name: "devbox1", kind: "ssh", host: "DEVBOX1", folder: "/Users/leo/Projects///" }),
    ).toBe("devbox1 · Projects");
    expect(savedEnvironmentLabel({ name: "devbox1", kind: "ssh", host: "devbox1", folder: "///" })).toBe("devbox1");
    expect(savedEnvironmentLabel({ name: "My devbox1 box", kind: "ssh", host: "devbox1" })).toBe("My devbox1 box");
    expect(savedEnvironmentLabel({ name: "work", kind: "ssh", host: "devbox1" })).toBe("work · devbox1");

    expect(savedEnvironmentReady({ name: "ok", kind: "local", folder: "~" })).toBe(true);
    expect(savedEnvironmentReady({ name: "ok", kind: "local", folder: "~/src" })).toBe(true);
    expect(savedEnvironmentReady({ name: "ok", kind: "local", folder: "/tmp" })).toBe(true);
    expect(savedEnvironmentReady({ name: "ok", kind: "local", folder: "~user" })).toBe(false);
    expect(savedEnvironmentReady({ name: "ok", kind: "local", folder: "relative/path" })).toBe(false);
    expect(savedEnvironmentReady({ name: "  ", kind: "local" })).toBe(false);
    expect(savedEnvironmentReady({ name: "x".repeat(81), kind: "local" })).toBe(false);
    expect(savedEnvironmentReady({ name: "ok", kind: "ssh" })).toBe(false);

    const saved: SavedEnvironment[] = [
      { id: "a", name: "A", kind: "local", updatedAt: 1 },
      { id: "b", name: "B", kind: "local", updatedAt: 2 },
    ];
    expect(
      withSavedEnvironment(saved, { id: "b", name: "B2", kind: "local", updatedAt: 3 }).map((x) => x.name),
    ).toEqual(["B2", "A"]);

    const machines = knownMachines(
      ["local", "devbox1", "vm-1"],
      [
        { peer: "devbox1-mesh", host: "DEVBOX1" },
        { host: "cloud-only", hostKind: "cloud" },
      ],
      { devbox1: "ssh", "devbox1-mesh": "ssh" },
      [{ peer: "extra-peer", host: "extra-host" }],
      { devbox1: true, "vm-1": false },
      { devbox1: "connected", "vm-1": "offline" },
    );
    expect(machines.map((m) => [m.id, m.label, m.kind, m.connected, m.state])).toEqual([
      ["devbox1", "devbox1", "ssh", true, "connected"],
      ["vm-1", "vm-1", "cloud", false, "offline"],
      ["devbox1-mesh", "DEVBOX1 (devbox1-mesh)", "ssh", false, undefined],
      ["cloud-only", "cloud-only", "cloud", undefined, undefined],
      ["extra-peer", "extra-host", "cloud", false, undefined],
    ]);
  });
});

describe("wave 39A: needsYou/asks.ts parity & edge cases", () => {
  const parsePerm = (message: unknown, sessionId: string) => {
    const m = message as { permissionId?: unknown; request?: { title?: unknown }; turnId?: unknown } | null;
    if (typeof m?.permissionId !== "string") return undefined;
    return {
      permissionId: m.permissionId,
      sessionId,
      title: typeof m.request?.title === "string" ? m.request.title : m.permissionId,
      ...(typeof m.turnId === "string" ? { turnId: m.turnId } : {}),
    } as never;
  };

  test("bySession index keeps list/listGrouped, forget, heldFor, reconcile, and resync exact", async () => {
    const replies = new Map<string, PendingEntry[]>();
    let now = 1000;
    let changes = 0;
    const tracker = new AskTracker(
      async (sid) => replies.get(sid),
      parsePerm,
      () => {
        changes += 1;
      },
      () => now,
    );

    tracker.pending({ sessionId: "s1", permissionId: "p1" });
    tracker.pending({ sessionId: "s1", permissionId: "p2", groupId: "g1" });
    tracker.pending({ sessionId: "s2", permissionId: "p3" });
    // Peer message is ignored
    tracker.pending({ sessionId: "s3", permissionId: "p-peer", peer: "remote-mac" });

    const list1 = tracker.list();
    const grouped1 = tracker.listGrouped();
    expect(list1.map((a) => a.permission.permissionId)).toEqual(["p1", "p3"]);
    expect(grouped1.map((a) => a.permission.permissionId)).toEqual(["p2"]);

    // Adding a grouped ask preserves ungrouped list array identity
    tracker.pending({ sessionId: "s2", permissionId: "p4", groupId: "g2" });
    expect(tracker.list()).toBe(list1);
    expect(tracker.listGrouped().map((a) => a.permission.permissionId)).toEqual(["p2", "p4"]);

    // Zero pending clears s1 asks immediately
    tracker.session({ sessionId: "s1", pendingPermissions: 0 });
    expect(tracker.list().map((a) => a.permission.permissionId)).toEqual(["p3"]);
    expect(tracker.listGrouped().map((a) => a.permission.permissionId)).toEqual(["p4"]);

    // Reconcile drops answered ask p3 and promotes p5 to grouped while preserving asks arrived mid-read
    let resolveRead!: (v: PendingEntry[]) => void;
    const tracker2 = new AskTracker(
      () =>
        new Promise<PendingEntry[]>((resolve) => {
          resolveRead = resolve;
        }),
      parsePerm,
      () => {},
      () => now,
    );
    tracker2.pending({ sessionId: "s1", permissionId: "old-ask" });
    tracker2.pending({ sessionId: "s1", permissionId: "kept-ask" });
    tracker2.session({ sessionId: "s1", pendingPermissions: 2, updatedAt: 900 });
    // Arrives while read is in flight
    now = 2000;
    tracker2.pending({ sessionId: "s1", permissionId: "mid-read-ask" });
    resolveRead([{ permissionId: "kept-ask", groupId: "g-reissued" }, { permissionId: "found-by-read" }]);
    await Promise.resolve();
    await Promise.resolve();
    expect(tracker2.list().map((a) => a.permission.permissionId)).toEqual(["mid-read-ask", "found-by-read"]);
    expect(tracker2.listGrouped().map((a) => a.permission.permissionId)).toEqual(["kept-ask"]);
    expect(tracker2.list().find((a) => a.permission.permissionId === "found-by-read")?.at).toBe(900);

    // Scoped resync (`only`) does not drop other sessions
    tracker.resync([{ sessionId: "s2", pendingPermissions: 0 }], new Set(["other"]));
    expect(tracker.list().map((a) => a.permission.permissionId)).toEqual(["p3"]);

    // Full resync drops sessions missing from list
    tracker.resync([]);
    expect(tracker.list()).toEqual([]);
    expect(tracker.listGrouped()).toEqual([]);
    expect(changes).toBeGreaterThan(0);
  });
});

describe("wave 39A: startingSends.ts parity & edge cases", () => {
  const mkRow = (id: string, kind: AcpmuxRow["kind"] = "assistant"): AcpmuxRow => ({
    id,
    version: 1,
    at: 1000,
    kind,
    text: id,
  });
  const mkSend = (id: string, extra: Partial<StartingSend> = {}): StartingSend => ({
    id,
    text: `msg-${id}`,
    attachments: [],
    at: 2000,
    sentIn: { chat: "c1", visit: 1 },
    ...extra,
  });

  test("withStartingPrompt, withWakingPrompts, queuedStartingSends, and startingIn handle all edge cases", () => {
    const emptySnap = { rows: [] } as unknown as AcpmuxSnapshot;
    const s1 = mkSend("p1");
    const s2 = mkSend("p2", { steer: true });
    const s3 = mkSend("p3", { asSent: true });

    // Empty chat: first prompt opens transcript + steered prompt also shows
    const opened = withStartingPrompt(emptySnap, [s1, s2]);
    expect(opened.rows.map((r) => r.id)).toEqual(["local-p1", "local-p2"]);

    // Already drawn: returns exact same snapshot reference
    const withDrawn = {
      rows: [mkRow("r0"), mkRow("local-p1", "user"), mkRow("local-p2", "user")],
    } as unknown as AcpmuxSnapshot;
    expect(withStartingPrompt(withDrawn, [s1, s2])).toBe(withDrawn);

    // Single asSent undrawn vs drawn
    const hasUser = { rows: [mkRow("u0", "user"), mkRow("a0", "assistant")] } as unknown as AcpmuxSnapshot;
    expect(withStartingPrompt(hasUser, [s1])).toBe(hasUser);
    expect(withStartingPrompt(hasUser, [s3]).rows.map((r) => r.id)).toEqual(["u0", "a0", "local-p3"]);

    // Waking prompts single and multi
    const waking1 = withWakingPrompts(hasUser, [s1]);
    expect(waking1.rows.at(-1)?.id).toBe("local-p1");
    expect(waking1.rows.at(-1)?.delivery?.waitingForMachine).toBe(true);
    expect(withWakingPrompts(waking1, [s1])).toBe(waking1);
    const wakingMulti = withWakingPrompts(waking1, [s1, s2]);
    expect(wakingMulti.rows.map((r) => r.id)).toEqual(["u0", "a0", "local-p1", "local-p2"]);

    // queuedStartingSends preserves reference when none drawn, filters drawn, handles duplicates
    const q1 = [s1];
    expect(queuedStartingSends(q1, [mkRow("r0")])).toBe(q1);
    expect(queuedStartingSends(q1, [mkRow("local-p1")])).toEqual([]);
    const qMulti = [s1, s2, s3];
    expect(queuedStartingSends(qMulti, [mkRow("r0")])).toBe(qMulti);
    expect(queuedStartingSends(qMulti, [mkRow("local-p2")]).map((s) => s.id)).toEqual(["p1", "p3"]);
    expect(queuedStartingSends([s1, s1], [mkRow("local-p1")])).toEqual([]);

    // startingIn preserves reference when all match
    expect(startingIn(qMulti, { chat: "c1", visit: 1 }, undefined)).toBe(qMulti);
    expect(
      startingIn([s1, mkSend("other", { sentIn: { chat: "c2", visit: 2 } })], { chat: "c1", visit: 1 }, undefined).map(
        (s) => s.id,
      ),
    ).toEqual(["p1"]);

    // StartingSends rows getter omits falsy optional fields
    const ss = new StartingSends(
      () => {},
      () => {},
      () => ({ chat: "c1", visit: 1 }),
    );
    ss.add("hi", [], async () => {}, undefined, "id1", { asSent: true });
    expect("steer" in ss.rows[0]!).toBe(false);
    expect(ss.rows[0]!.asSent).toBe(true);
  });
});

describe("wave 39A: sessionIndex.ts parity & edge cases", () => {
  const mkSess = (id: string, extra: Partial<AcpmuxSessionEntry> = {}): AcpmuxSessionEntry =>
    ({ sessionId: id, ...extra }) as AcpmuxSessionEntry;

  test("build, derive, of, findSession, and replacedFrom match full rebuild across edge cases", () => {
    const base = [
      mkSess("s0", { indicator: "working" }),
      mkSess("s1", { pendingPermissions: 1 }),
      mkSess("s2", { archived: true, pendingPermissions: 1 }),
      mkSess("s3", { indicator: "lost", pendingPermissions: 2 }),
      mkSess("s4", { pullRequest: { state: "draft" } as AcpmuxSessionEntry["pullRequest"], startedBy: "p" }),
      mkSess("s5", { parentId: "p", forkSeq: 2, settled: "merged" as AcpmuxSessionEntry["settled"] }),
      mkSess("s6", { indicator: "input", peer: "mac2" }),
    ];
    const idx = SessionIndex.build(base);
    expect(idx.of("waiting").map((s) => s.sessionId)).toEqual(["s1", "s6"]);
    expect(idx.of("openPullRequest").map((s) => s.sessionId)).toEqual(["s4"]);
    expect(idx.of("working").map((s) => s.sessionId)).toEqual(["s0", "s6"]);
    expect(idx.of("started").map((s) => s.sessionId)).toEqual(["s4"]);
    expect(idx.of("forked").map((s) => s.sessionId)).toEqual(["s5"]);
    expect(idx.of("settled").map((s) => s.sessionId)).toEqual(["s5"]);

    // Derive with unsorted multi-index toggles matches full rebuild
    const next = base.slice();
    next[6] = mkSess("s6", { indicator: "done", status: "idle" });
    next[0] = mkSess("s0", {
      indicator: "done",
      pendingPermissions: 1,
      settled: "merged" as AcpmuxSessionEntry["settled"],
    });
    next[4] = mkSess("s4", { startedBy: "p" });
    const derived = idx.derive(next, [6, 0, 4])!;
    const fresh = SessionIndex.build(next);
    for (const mark of ["waiting", "openPullRequest", "working", "started", "forked", "settled"] as const) {
      expect(derived.of(mark).map((s) => s.sessionId)).toEqual(fresh.of(mark).map((s) => s.sessionId));
    }
    // Mismatch returns undefined
    const bad = next.slice();
    bad[0] = mkSess("different");
    expect(idx.derive(bad, [0])).toBeUndefined();

    // Duplicate IDs: unique is false, findSession returns first entry
    const dup = [mkSess("dup", { displayTitle: "first" }), mkSess("dup", { displayTitle: "second" })];
    expect(sessionIndex(dup).unique).toBe(false);
    expect(findSession(dup, "dup")?.displayTitle).toBe("first");

    // noteReplaced + replacedFrom dedup across steps (2, 5, >8 indices)
    const a = [1, 2, 3];
    const b = [1, 2, 3];
    const c = [1, 2, 3];
    noteReplaced(a, b, [2, 0]);
    noteReplaced(b, c, [0, 2, 1]);
    expect(replacedSince(a, c)).toEqual([0, 2, 1]);
    expect(replacedFrom(c, (l) => l === c)).toEqual({ from: c, at: [] });
    // Chain cut at STEPS
    let cur = a;
    for (let i = 0; i <= STEPS + 2; i++) {
      const nxt = cur.slice();
      noteReplaced(cur, nxt, [0]);
      cur = nxt;
    }
    expect(replacedSince(a, cur)).toBeUndefined();
  });
});

describe("wave 39A: sessionReaders.ts parity & edge cases", () => {
  test("SteerQueueReader and ChiefRanking match oracles with empty/large logs, duplicate IDs, and unread selection", () => {
    const now = Date.UTC(2026, 10, 27, 12, 0);
    const sessions: AcpmuxSessionEntry[] = [
      {
        sessionId: "a",
        displayTitle: "A",
        indicator: "input",
        status: "waiting",
        updatedAt: now - 10_000,
      } as AcpmuxSessionEntry,
      {
        sessionId: "b",
        displayTitle: "B",
        indicator: "working",
        status: "running",
        updatedAt: now - STALLED_MS - 5000,
      } as AcpmuxSessionEntry,
      {
        sessionId: "c",
        displayTitle: "C",
        indicator: "done",
        status: "idle",
        unread: true,
        updatedAt: now - 1000,
      } as AcpmuxSessionEntry,
      {
        sessionId: "d",
        displayTitle: "D",
        indicator: "done",
        status: "idle",
        unread: false,
        updatedAt: now - 500,
      } as AcpmuxSessionEntry,
      {
        sessionId: "e",
        displayTitle: "E",
        indicator: "failed",
        status: "idle",
        updatedAt: now - 20_000,
      } as AcpmuxSessionEntry,
      // Duplicate id
      {
        sessionId: "c",
        displayTitle: "C2",
        indicator: "done",
        status: "idle",
        unread: true,
        updatedAt: now - 2000,
      } as AcpmuxSessionEntry,
    ];
    const log: SteerAct[] = [
      { sessionId: "a", at: now - 5000, kind: "nudged" } as unknown as SteerAct,
      { sessionId: "unrelated", at: now - 4000, kind: "nudged" } as unknown as SteerAct,
      { sessionId: "a", at: now - 1000, kind: "nudged" } as unknown as SteerAct,
      { sessionId: "b", at: now - 2000, kind: "nudged" } as unknown as SteerAct,
    ];
    const sr = new SteerQueueReader();
    expect(sr.read({ sessions, now, log })).toEqual(steerQueue({ sessions, now, log }));
    expect(sr.read({ sessions, now, log: [] })).toEqual(steerQueue({ sessions, now, log: [] }));

    const cr = new ChiefRanking();
    for (const currentId of [undefined, "a", "c", "d", "missing"]) {
      for (const cards of [0, 1, 3, 6]) {
        expect(cr.read(sessions, currentId, cards)).toEqual(chiefRankedBySort(sessions, currentId, cards));
      }
    }
  });
});

describe("wave 39A: diff-languages/pack.ts parity & edge cases", () => {
  function refFnv1a(text: string): string {
    let hash = 0x811c9dc5;
    for (let i = 0; i < text.length; i++) {
      hash ^= text.charCodeAt(i);
      hash = Math.imul(hash, 0x01000193);
    }
    return (hash >>> 0).toString(16).padStart(8, "0");
  }

  test("parseDiffLanguagePack matches canonical fingerprint, normalizes paths, and reports warnings", () => {
    const grammar = {
      scopeName: "source.demo",
      patterns: [
        { match: "\\bfoo\\b", name: "keyword.demo" },
        { begin: "/\\*", end: "\\*/", patterns: [{ match: "TODO", name: "comment.todo" }] },
      ],
      repository: {
        strings: { patterns: [{ match: '".*?"', name: "string.quoted" }] },
      },
    };
    const result = parseDiffLanguagePack({
      files: [
        {
          path: "./sub\\demo.language.json",
          text: JSON.stringify({
            id: "demo+1",
            grammar: "../grammars/demo.tmLanguage.json",
            extensions: [" dm ", "", 123, "demo"],
            filenames: ["Demofile"],
            aliases: ["Demo Lang"],
            embeddedLanguages: ["json", "yaml"],
          }),
        },
        { path: "grammars//demo.tmLanguage.json", text: JSON.stringify(grammar) },
        {
          path: "dup.language.json",
          text: JSON.stringify({ id: "DEMO+1", grammar }),
        },
        {
          path: "bad-id.language.json",
          text: JSON.stringify({ id: "text", grammar }),
        },
        {
          path: "overrides.json",
          text: JSON.stringify({
            extensions: { " h ": " c ", "": "bad", x: 123 },
            filenames: { BUILD: "python" },
          }),
        },
      ],
    });

    expect(result.languages).toHaveLength(1);
    const lang = result.languages[0]!;
    expect(lang.id).toBe("demo+1");
    expect(lang.extensions).toEqual(["dm", "demo"]);
    expect(lang.fingerprint).toBe(refFnv1a(`source.demo\njson,yaml\n${JSON.stringify(grammar)}`));
    expect(result.overrides).toEqual({ extensions: { h: "c" }, filenames: { BUILD: "python" } });
    expect(result.warnings.some((w) => w.includes("defined twice"))).toBe(true);
    expect(result.warnings.some((w) => w.includes("not text or ansi"))).toBe(true);
    expect(result.warnings.some((w) => w.includes("extensions."))).toBe(true);
  });

  test("textMateGrammarProblem validates rules, nested patterns, and repository entries", () => {
    expect(textMateGrammarProblem(null)).toBe("is not a JSON object");
    expect(textMateGrammarProblem({ scopeName: "  ", patterns: [] })).toBe("has no `scopeName`");
    expect(textMateGrammarProblem({ scopeName: "source.x" })).toBe("has neither `patterns` nor `injections`");
    expect(textMateGrammarProblem({ scopeName: "source.x", patterns: [{ match: 123 }] })).toBe(
      "has a pattern whose `match` is not a string",
    );
    expect(textMateGrammarProblem({ scopeName: "source.x", patterns: [{ begin: "a" }] })).toBe(
      "has a `begin` pattern without `end` or `while`",
    );
    expect(
      textMateGrammarProblem({
        scopeName: "source.x",
        patterns: [],
        repository: { bad: { patterns: [{ while: 9 }] } },
      }),
    ).toBe("has a pattern whose `while` is not a string");
    expect(
      textMateGrammarProblem({
        scopeName: "source.x",
        patterns: [{ begin: "a", while: "b" }],
        repository: { ok: { patterns: [{ match: "c" }] } },
      }),
    ).toBeNull();
  });
});

describe("wave 39A: session-info/subagentScope.ts parity & edge cases", () => {
  test("worktreeOfRows matches Claude worktree paths and rejects edge cases", () => {
    const mkActivity = (diffs: string[], locations: string[]): AcpmuxRow =>
      ({
        id: "r",
        kind: "activity",
        items: [
          {
            tool: {
              id: "t1",
              diffs: diffs.map((path) => ({ path })),
              locations: locations.map((path) => ({ path })),
            },
          },
        ],
      }) as unknown as AcpmuxRow;

    expect(worktreeOfRows([mkActivity(["/repo/.claude/worktrees/wt-1/src/a.ts"], [])])).toBe(
      "/repo/.claude/worktrees/wt-1",
    );
    expect(worktreeOfRows([mkActivity([], ["/repo/.claude/worktrees/wt-2"])])).toBe("/repo/.claude/worktrees/wt-2");
    expect(worktreeOfRows([mkActivity(["/.claude/worktrees/wt-root/a"], [])])).toBeUndefined();
    expect(worktreeOfRows([mkActivity(["//.claude/worktrees/wt-double/a"], [])])).toBe("//.claude/worktrees/wt-double");
    expect(worktreeOfRows([mkActivity(["/repo/.claude/worktrees/"], [])])).toBeUndefined();
    expect(worktreeOfRows([mkActivity(["/repo/.claude/worktrees//empty"], [])])).toBeUndefined();
    expect(worktreeOfRows([mkActivity(["rel/.claude/worktrees/wt/a"], [])])).toBeUndefined();
    expect(worktreeOfRows([mkActivity(["/a\nb/.claude/worktrees/wt/a"], [])])).toBeUndefined();
  });

  test("descendants handles deep trees, cycles, self-cycles, and iterables", () => {
    const mk = (id: string, parent: string | null): Subagent =>
      ({ id, parent, state: "completed", startedAt: 1 }) as unknown as Subagent;

    const tree = [mk("root", null), mk("c1", "root"), mk("c2", "c1"), mk("c3", "c2"), mk("other", null)];
    expect(descendants(new Set(tree), "root").map((a) => a.id)).toEqual(["c1", "c2", "c3"]);

    // Cycles including target and cycles excluding target
    const cyc = [mk("a", "b"), mk("b", "a"), mk("x", "y"), mk("y", "x"), mk("self", "self")];
    expect(descendants(cyc, "a").map((a) => a.id)).toEqual(["a", "b"]);
    expect(descendants(cyc, "self").map((a) => a.id)).toEqual(["self"]);
    expect(descendants(cyc, "missing")).toEqual([]);
  });

  test("withChatEnds and subagentProcesses preserve exact filtering and reference identity", () => {
    const tasks: SummaryBackgroundTask[] = [
      { id: "t1", state: "completed" } as SummaryBackgroundTask,
      { id: "t2", state: "running" } as SummaryBackgroundTask,
    ];
    const noMatchRows = [{ id: "r0", kind: "assistant" }] as unknown as AcpmuxRow[];
    expect(withChatEnds(tasks, noMatchRows)).toBe(tasks);

    // Last backgroundTask row wins for single running task
    const matchRows = [
      { id: "r1", kind: "activity", backgroundTask: { toolCallId: "t2", state: "failed" } },
      { id: "r2", kind: "activity", backgroundTask: { toolCallId: "t2", state: "completed" } },
    ] as unknown as AcpmuxRow[];
    expect(withChatEnds(tasks, matchRows).map((t) => t.state)).toEqual(["completed", "completed"]);

    // Multiple running tasks
    const multiTasks: SummaryBackgroundTask[] = [
      { id: "t1", state: "running" } as SummaryBackgroundTask,
      { id: "t2", state: "running" } as SummaryBackgroundTask,
    ];
    expect(withChatEnds(multiTasks, matchRows).map((t) => t.state)).toEqual(["running", "completed"]);

    // subagentProcesses: 0, 1, <=16, >16 processes
    const rows: AcpmuxRow[] = Array.from({ length: 25 }, (_, i) => ({
      id: `r-${i}`,
      kind: "activity",
      items: [{ tool: { id: `call-${i}` } }],
    })) as unknown as AcpmuxRow[];
    expect(callIds(rows).size).toBe(25);
    expect(subagentProcesses([], rows)).toEqual([]);
    expect(subagentProcesses([{ id: "p0" } as SessionInfoProcess], rows)).toEqual([]);
    expect(
      subagentProcesses([{ id: "p1", toolCallId: "call-10" } as SessionInfoProcess], rows).map((p) => p.id),
    ).toEqual(["p1"]);
    expect(
      subagentProcesses(
        [
          { id: "p1", toolCallId: "call-2" } as SessionInfoProcess,
          { id: "p2", toolCallId: "missing" } as SessionInfoProcess,
          { id: "p3", toolCallId: "call-20" } as SessionInfoProcess,
        ],
        rows,
      ).map((p) => p.id),
    ).toEqual(["p1", "p3"]);
    const manyProcs = Array.from({ length: 20 }, (_, i) => ({
      id: `mp-${i}`,
      toolCallId: i % 2 === 0 ? `call-${i}` : `miss-${i}`,
    })) as SessionInfoProcess[];
    expect(subagentProcesses(manyProcs, rows)).toHaveLength(10);
  });
});

describe("wave 39A: pages/markdown/headingIndex.ts parity & edge cases", () => {
  const schema = new Schema({
    nodes: {
      doc: { content: "block+" },
      paragraph: { group: "block", content: "text*" },
      heading: { group: "block", attrs: { level: { default: 1 } }, content: "text*" },
      text: { inline: true },
    },
  });
  const ghScheme: IndexScheme<string> = {
    find: (block) =>
      block.type.name === "heading"
        ? [{ offset: 0, key: block.textContent.toLowerCase().replace(/\s+/g, "-"), value: block.textContent }]
        : [],
    ids: (keys) => {
      const seen = new Set<string>();
      return keys.map((k) => {
        if (!seen.has(k)) {
          seen.add(k);
          return k;
        }
        let n = 1;
        while (seen.has(`${k}-${n}`)) n += 1;
        const id = `${k}-${n}`;
        seen.add(id);
        return id;
      });
    },
    parent: (k) => {
      const m = /^(.*)-\d+$/.exec(k);
      return m ? m[1]! : null;
    },
  };

  const h = (text: string) => schema.nodes.heading!.create({ level: 2 }, schema.text(text));
  const p = (text: string) => schema.nodes.paragraph!.create(null, schema.text(text));

  test("BlockIndex initial build and incremental steps match fresh index on duplicate and parent-child headings", () => {
    const doc1 = schema.nodes.doc!.create(null, [h("Intro"), p("body"), h("Intro"), h("Intro 1"), h("Outro")]);
    const idx = new BlockIndex(ghScheme);
    expect(idx.entries(doc1).map((e) => e.id)).toEqual(["intro", "intro-1", "intro-1-1", "outro"]);
    expect(idx.byId(doc1, "intro-1")?.value).toBe("Intro");
    const v1 = idx.structureVersion(doc1);

    // Pos-only prose edit: structureVersion unchanged, positions updated
    const doc2 = schema.nodes.doc!.create(null, [
      h("Intro"),
      p("body longer text"),
      h("Intro"),
      h("Intro 1"),
      h("Outro"),
    ]);
    const change2 = idx.step(doc1, doc2);
    expect(change2?.regrouped).toEqual([]);
    expect(idx.structureVersion(doc2)).toBe(v1);

    // Heading rename + multi-heading edit matches fresh BlockIndex
    const doc3 = schema.nodes.doc!.create(null, [
      h("Intro"),
      p("body longer text"),
      h("Intro 1"),
      h("Intro"),
      h("Intro"),
      h("Outro"),
    ]);
    idx.step(doc2, doc3);
    const fresh3 = new BlockIndex(ghScheme);
    expect(idx.entries(doc3).map((e) => [e.pos, e.key, e.id])).toEqual(
      fresh3.entries(doc3).map((e) => [e.pos, e.key, e.id]),
    );
    expect(idx.byId(doc3, "intro-2")?.pos).toBe(fresh3.byId(doc3, "intro-2")?.pos);
  });
});
