import { describe, expect, test } from "bun:test";
import {
  agentName,
  applyEvent,
  choiceIntent,
  fromSnapshot,
  statusGroups,
  visibleTasks,
  type Intent,
  type Mirror,
} from "../src/pages/tasks/model";
import type { Category, Session, Snapshot, Status, Task } from "../src/pages/tasks/types";
import {
  arriveProcesses,
  recentState,
  splitCommands,
  type BackgroundCommand,
  type SessionInfoProcess,
} from "../src/agent-session/acpmux/session-info/processes";
import {
  channelIds,
  chiefNamer,
  chronological,
  listOrder,
  pendingMessages,
  threadTree,
  withChiefNames,
  withThreadRoots,
} from "../src/pages/home-channels/model";
import { HomeOps, type HomeConversation, type HomeMessage } from "../src/pages/home-channels/types";
import { HomeChannelsStore, RecentPages } from "../src/pages/home-channels/store";
import {
  decorateTimes,
  resolveTimestamp,
  splitTimeTokens,
} from "../src/agent-session/acpmux/conversation/timeHoverModel";
import { SubagentFold } from "../src/agent-session/acpmux/subagents/subagentFold";
import {
  groupByInstall,
  oneRowPerInstall,
  sameInstall,
  type InstallRow,
} from "../src/agent-session/acpmux/harnessInstalls";
import { outdatedHarnesses } from "../src/agent-session/acpmux/harnessUpdateList";

function makeRng(seed: number): () => number {
  let s = seed >>> 0;
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
    return s / 0x1_0000_0000;
  };
}

describe("Wave 37A: tasks/model.ts parity", () => {
  const categories: Category[] = ["triage", "backlog", "unstarted", "started", "completed", "canceled"];

  function buildSnapshot(statusCount: number, taskCount: number): Snapshot {
    const statuses: Status[] = Array.from({ length: statusCount }, (_, i) => ({
      id: `st_${i}`,
      name: `Status ${i}`,
      category: categories[i % categories.length]!,
      position: statusCount - i,
      color: i % 16,
    }));
    const tasks: Task[] = Array.from({ length: taskCount }, (_, i) => ({
      id: `t_${i}`,
      number: i + 1,
      title: `Task ${i}`,
      status: i === taskCount - 1 ? "unknown_status" : `st_${i % statusCount}`,
      sort_key: String((i * 17) % taskCount).padStart(5, "0"),
      updated_at: 1000 + i,
      archived: i % 11 === 0,
      deleted: i % 19 === 0,
      assignee: i % 3 === 0 ? { kind: "user", id: "usr_me" } : null,
    }));
    const sessions: Session[] = Array.from({ length: 12 }, (_, i) => ({
      id: `asess_${i}`,
      task: `t_${i}`,
      status: i % 2 === 0 ? "working" : "done",
      agent: { principal: "agt_claude-me", harness: i % 3 === 0 ? "claude" : "codex", on_behalf_of: "usr_me" },
      plan: [],
    }));
    return {
      seq: 50,
      me: { kind: "user", id: "usr_me" },
      settings: { key_prefix: "CMX", next_number: taskCount + 1, default_status: "st_1" },
      projects: [],
      statuses,
      labels: [
        { id: "l1", name: "Bug", color: 1 },
        { id: "l2", name: "Old", color: 8, archived: true },
      ],
      tasks,
      sessions,
    };
  }

  test("fromSnapshot, renormalize identity preservation, and statusGroups across small and indexed status counts", () => {
    for (const statusCount of [3, 12]) {
      const mirror = fromSnapshot(buildSnapshot(statusCount, 60));
      expect(mirror.labels.size).toBe(1);
      expect(mirror.tasks.size).toBe(60);
      expect(mirror.tasks.get("t_59")?.category).toBe("backlog");
      expect(mirror.tasks.get("t_0")?.key).toBe("CMX-1");
      const s0 = mirror.statuses[0]!;
      const renamed = applyEvent(mirror, {
        seq: 51,
        tx: "tx1",
        kind: "status.updated",
        change: { type: "upsert", value: { entity: "status", ...s0, name: "Renamed" } },
      });
      expect(renamed.tasks.get("t_0")).toBe(mirror.tasks.get("t_0"));
      const nextCat = s0.category === "started" ? "backlog" : "started";
      const changed = applyEvent(mirror, {
        seq: 52,
        tx: "tx2",
        kind: "status.updated",
        change: { type: "upsert", value: { entity: "status", ...s0, category: nextCat } },
      });
      for (const [id, before] of mirror.tasks) {
        const after = changed.tasks.get(id)!;
        if (before.status === s0.id) {
          expect(after).not.toBe(before);
          expect(after.category).toBe(nextCat);
        } else {
          expect(after).toBe(before);
        }
      }
      const prefixed = applyEvent(mirror, {
        seq: 53,
        tx: "tx3",
        kind: "settings.updated",
        change: { type: "upsert", value: { entity: "settings", key_prefix: "OPS", next_number: 61 } },
      });
      expect(prefixed.tasks.get("t_0")?.key).toBe("OPS-1");
      expect(
        statusGroups(mirror.statuses, visibleTasks(mirror, [])).every((g) => g.status.category !== "canceled"),
      ).toBe(true);
    }
  });

  test("visibleTasks handles idle sorted/unsorted mirrors, unsent intents, mutations, and moves", () => {
    const mirror = fromSnapshot(buildSnapshot(10, 40));
    const baseVisible = visibleTasks(mirror, []);
    for (let i = 1; i < baseVisible.length; i += 1) {
      const a = baseVisible[i - 1]!;
      const b = baseVisible[i]!;
      expect(a.sort_key < b.sort_key ? -1 : a.sort_key > b.sort_key ? 1 : a.number - b.number).toBeLessThanOrEqual(0);
    }
    const sortedMirror: Mirror = { ...mirror, tasks: new Map(baseVisible.map((t) => [t.id, t])) };
    expect(visibleTasks(sortedMirror, []).map((t) => t.id)).toEqual(baseVisible.map((t) => t.id));
    const unsentOnly: Intent[] = [
      { key: "u1", unsent: true, kind: { type: "archive", task: baseVisible[0]!.id } },
      { key: "u2", unsent: true, kind: { type: "create", id: "t_unsent", title: "Nope" } },
    ];
    expect(visibleTasks(mirror, unsentOnly).map((t) => t.id)).toEqual(baseVisible.map((t) => t.id));
    const [first, second, third] = [baseVisible[0]!.id, baseVisible[1]!.id, baseVisible[2]!.id];
    const active: Intent[] = [
      { key: "k1", kind: { type: "create", id: "t_new", title: "New" } },
      { key: "k2", kind: { type: "archive", task: third } },
      { key: "k3", kind: { type: "setStatus", task: second, status: "st_3" } },
      { key: "k4", kind: { type: "move", task: "t_new", before: first } },
      { key: "k5", kind: { type: "move", task: first, after: second } },
    ];
    const result = visibleTasks(mirror, active);
    expect(result[0]!.id).toBe("t_new");
    expect(result[0]!.key).toBe("CMX-41");
    expect(result.some((t) => t.id === third)).toBe(false);
    expect(result.find((t) => t.id === second)?.status).toBe("st_3");
    expect(result.findIndex((t) => t.id === first)).toBe(result.findIndex((t) => t.id === second) + 1);
  });

  test("choiceIntent and agentName preserve exact semantics", () => {
    const mirror = fromSnapshot(buildSnapshot(6, 15));
    expect(
      choiceIntent(mirror, mirror.tasks.get("t_0")!, { type: "agent", harness: "claude" }, () => "s_new"),
    ).toBeUndefined();
    expect(choiceIntent(mirror, mirror.tasks.get("t_0")!, { type: "agent", harness: "codex" }, () => "s_new")).toEqual({
      type: "delegate",
      task: "t_0",
      session: "s_new",
      harness: "codex",
    });
    expect(agentName("claude")).toBe("Claude");
    expect(agentName("custom")).toBe("custom");
  });
});

describe("Wave 37A: session-info/processes.ts parity", () => {
  const proc = (
    id: string,
    state: SessionInfoProcess["state"],
    startedAt: number,
    endedAt?: number,
  ): SessionInfoProcess => ({
    id,
    command: `cmd ${id}`,
    state,
    startedAt,
    ...(endedAt !== undefined ? { endedAt } : {}),
  });

  test("arriveProcesses handles small batches, large indexed batches, duplicates, no-ops, and immutability", () => {
    const p0 = proc("p0", "running", 10);
    const p1 = proc("p1", "running", 20);
    const p2 = proc("p2", "exited", 30, 100);
    const p1Dup = proc("p1", "exited", 21, 90);
    const base = {
      sessionId: "s1",
      processes: [p0, p1, p2, p1Dup],
      listed: true,
      partial: true,
      omitted: 5,
      endedBefore: 500,
    };
    expect(arriveProcesses(base, [p0])).toBe(base);
    const p1Next = proc("p1", "exited", 21, 95);
    const pNew1 = proc("pNew", "exited", 40, 200);
    const pNew2 = proc("pNew", "exited", 40, 250);
    const small = arriveProcesses(base, [p1Next, pNew1, pNew2]);
    expect(small.processes[1]).toBe(p1);
    expect(small.processes[3]).toBe(p1Next);
    expect(small.processes[4]).toBe(pNew2);
    expect(small.omitted).toBe(4);
    const batch = Array.from({ length: 8 }, (_, i) => proc(`b_${i}`, "exited", 50 + i, 100 + i));
    const large1 = arriveProcesses(base, batch);
    const large2 = arriveProcesses(base, [proc("b_0", "running", 99)]);
    expect(large1.processes.length).toBe(12);
    expect(large2.processes.length).toBe(5);
    expect(large2.processes[4]!.id).toBe("b_0");
  });

  test("recentState and splitCommands preserve order and counts", () => {
    const raw = (p: SessionInfoProcess) => ({ ...p, sessionId: "s1" });
    const listed = [proc("a", "running", 10), proc("b", "exited", 20, 400)];
    const pending = new Map([
      ["b", proc("b", "exited", 20, 450)],
      ["c", proc("c", "exited", 25, 100)],
    ]);
    const held = [proc("b", "exited", 20, 400), proc("h", "exited", 5, 50)];
    const called = [proc("h", "exited", 5, 50), proc("k", "exited", 6, 60)];
    const st = recentState("s1", { processes: listed.map(raw), omitted: 10, endedBefore: 300 }, pending, held, called);
    expect(st.processes.map((p) => p.id)).toEqual(["a", "b", "c", "h", "k"]);
    expect(st.processes[1]!.endedAt).toBe(450);
    expect(st.omitted).toBe(7);
    const cmds: BackgroundCommand[] = [
      { id: "r1", command: "a", state: "running", startedAt: 500 },
      { id: "r2", command: "b", state: "running", startedAt: 300 },
      { id: "f1", command: "c", state: "completed", startedAt: 200 },
      { id: "f2", command: "d", state: "failed", startedAt: 400 },
      { id: "f3", command: "e", state: "stopped" },
    ];
    const split = splitCommands(cmds);
    expect(split.running.map((c) => c.id)).toEqual(["r1", "r2"]);
    expect(split.finished.map((c) => c.id)).toEqual(["f2", "f1", "f3"]);
  });
});

describe("Wave 37A: home-channels/model.ts & store.ts parity", () => {
  const conv = (id: string, extra: Partial<HomeConversation> = {}): HomeConversation => ({
    id,
    owner: "local",
    kind: "direct",
    title: "",
    lastSeq: 1,
    rev: 1,
    createdAt: 1000,
    updatedAt: 1000,
    lastAt: 1000,
    unread: 0,
    mentions: 0,
    muted: false,
    pinned: false,
    participants: [
      { id: "me", kind: "human", name: "Me", chief: false },
      { id: "u1", kind: "human", name: "User 1", chief: false },
    ],
    ...extra,
  });

  const msg = (id: string, seq: number, extra: Partial<HomeMessage> = {}): HomeMessage => ({
    id,
    conversation: "c1",
    seq,
    author: "me",
    createdAt: 1000 + seq,
    retracted: false,
    parts: [{ type: "text", text: `m${seq}`, mentions: [] }],
    reactions: [],
    ...extra,
  });

  test("channelIds, withChiefNames, threadTree, listOrder, withThreadRoots, and pendingMessages match oracles", () => {
    const convs = [
      conv("dm_newer", { createdAt: 200, title: "Room A" }),
      conv("dm_oldest", { createdAt: 100, title: "Chief" }),
      conv("dm_tie_b", { createdAt: 100, title: "Tie B" }),
      conv("dm_untitled", { createdAt: 300, title: "" }),
      conv("grp", { kind: "group", title: "Team" }),
    ];
    expect([...channelIds(convs, "me")].sort()).toEqual(["dm_newer", "dm_tie_b", "grp"]);
    const namer = chiefNamer();
    const chiefConv = conv("chief_dm", {
      title: "Old",
      participants: [
        { id: "me", kind: "human", name: "Me", chief: false },
        { id: "ch1", kind: "agent", name: "Old", chief: true },
      ],
    });
    const map1 = new Map([[chiefConv.id, chiefConv]]);
    const r1 = namer(map1, new Set(), "me", new Map([["ch1", { name: "New Chief" }]]));
    const r2 = namer(map1, new Set(), "me", new Map([["ch1", { name: "New Chief" }]]));
    expect(r1.get("chief_dm")?.title).toBe("New Chief");
    expect(r2.get("chief_dm")).toBe(r1.get("chief_dm"));
    expect(withChiefNames(r1, new Set(), "me", new Map([["ch1", { name: "New Chief" }]]))).toBe(r1);
    const rng = makeRng(3701);
    for (let trial = 0; trial < 30; trial += 1) {
      const sample: HomeConversation[] = Array.from({ length: 25 }, (_, i) =>
        conv(`c_${i}`, {
          lastAt: Math.floor(rng() * 10) * 100,
          updatedAt: Math.floor(rng() * 10) * 100,
          pinned: rng() < 0.35,
          pinPosition: rng() < 0.5 ? Math.floor(rng() * 4) : undefined,
        }),
      );
      const got = listOrder(sample);
      const allChrono = chronological(sample);
      const expPinned = allChrono.filter((c) => c.pinned).sort((a, b) => (a.pinPosition ?? 0) - (b.pinPosition ?? 0));
      const expRest = allChrono.filter((c) => !c.pinned);
      expect(got.pinned.map((c) => c.id)).toEqual(expPinned.map((c) => c.id));
      expect(got.rest.map((c) => c.id)).toEqual(expRest.map((c) => c.id));
    }
    const asc = [
      msg("a", 1),
      msg("b", 2, { replyTo: { message: "a", partIndex: 0 } }),
      msg("c", 3, { replyTo: { message: "a", partIndex: 0 } }),
      msg("d", 4),
    ];
    expect(threadTree(asc, "root").map((n) => `${n.message.id}:${n.depth}`)).toEqual(["a:1", "b:2", "c:2", "d:1"]);
    expect(threadTree([asc[3]!, asc[2]!, asc[1]!, asc[0]!], "root").map((n) => `${n.message.id}:${n.depth}`)).toEqual([
      "a:1",
      "b:2",
      "c:2",
      "d:1",
    ]);
    const chain = withThreadRoots([
      msg("root", 1),
      msg("r1", 2, { threadRoot: "root", replyTo: { message: "root", partIndex: 0 } }),
      msg("r2", 3, { replyTo: { message: "r1", partIndex: 0 } }),
      msg("r3", 4, { replyTo: { message: "r2", partIndex: 0 } }),
    ]);
    expect(chain[2]!.threadRoot).toBe("root");
    expect(chain[3]!.threadRoot).toBe("root");
    const pend = pendingMessages(
      [
        { key: "p1", conversation: "other", text: "skip", createdAt: 1 },
        { key: "p2", conversation: "c1", text: "hi", threadRoot: "root", createdAt: 2 },
      ],
      "c1",
      "me",
      10,
    );
    expect(pend.length).toBe(1);
    expect(pend[0]!.seq).toBe(11);
    expect(pend[0]!.threadRoot).toBe("root");
  });

  test("RecentPages.keep handles tail-all-match fast path and mixed-conversation fallback identically", () => {
    const rp = new RecentPages(2, 3);
    rp.keep("c1", [msg("m1", 1), msg("m2", 2), msg("m3", 3), msg("m4", 4), msg("m5", 5)]);
    expect(rp.seed("c1").map((m) => m.id)).toEqual(["m3", "m4", "m5"]);
    rp.keep("c2", [
      msg("a1", 1, { conversation: "c2" }),
      msg("x1", 2, { conversation: "other" }),
      msg("a2", 3, { conversation: "c2" }),
      msg("a3", 4, { conversation: "c2" }),
      msg("x2", 5, { conversation: "other" }),
      msg("a4", 6, { conversation: "c2" }),
    ]);
    expect(rp.seed("c2").map((m) => m.id)).toEqual(["a2", "a3", "a4"]);
    rp.keep("c3", [msg("z1", 1, { conversation: "c3" })]);
    expect(rp.seed("c1")).toEqual([]);
    expect(rp.seed("c2").map((m) => m.id)).toEqual(["a2", "a3", "a4"]);
    expect(rp.seed("c3").map((m) => m.id)).toEqual(["z1"]);
  });

  test("HomeChannelsStore defaultSelection and reloadPage joining/edited-event merge work cleanly", async () => {
    const [cOld, cNew, cTie] = [
      conv("c_old", { kind: "group", updatedAt: 100 }),
      conv("c_new", { kind: "group", updatedAt: 500 }),
      conv("c_tie", { kind: "group", updatedAt: 500 }),
    ];
    const pageMessages: HomeMessage[] = [
      msg("m5", 5, { conversation: "c_new", editedAt: 10 }),
      msg("m6", 6, { conversation: "c_new", editedAt: 10 }),
    ];
    const client = {
      call: async (op: string) => {
        if (op === HomeOps.inbox)
          return { me: { id: "me", kind: "human", name: "Me" }, conversations: [cOld, cNew, cTie], rev: 1 };
        if (op === HomeOps.page) return { conversation: cNew, messages: pageMessages, threads: [], hasOlder: false };
        return {};
      },
      subscribe: async () => () => {},
      handle: () => () => {},
    };
    const store = new HomeChannelsStore(client as never);
    await store.reloadInbox();
    expect(store.getSnapshot().selected).toBe("c_new");
    expect(store.getSnapshot().messages.map((m) => m.seq)).toEqual([5, 6]);
  });
});

describe("Wave 37A: timeHoverModel.ts parity", () => {
  const ref = Date.parse("2026-11-07T12:00:00Z");

  test("decorateTimes and resolveTimestamp handle single times, ISO, dates, clock lists, links, and false positives", () => {
    const decorated = decorateTimes(
      "Deploy at 14:30 UTC, ISO 2026-11-07T15:04:05Z, and range 10:00, 11:00 and 12:00 UTC. Won 21:15. See [log](https://example.com/14:30) and [doc](a/b(14:30).md) and `14:30 UTC`.",
      ref,
    );
    const resolved = splitTimeTokens(decorated).filter((t): t is Exclude<typeof t, string> => typeof t !== "string");
    expect(resolved.map((t) => t.source)).toEqual(["14:30 UTC", "2026-11-07T15:04:05Z", "10:00", "11:00", "12:00 UTC"]);
    expect(decorated).toContain("Won 21:15");
    expect(decorated).toContain("https://example.com/14:30");
    expect(decorated).toContain("a/b(14:30).md");
    expect(decorated).toContain("`14:30 UTC`");
    expect(resolveTimestamp("2026-11-07T15:04:05Z", ref)).toBe(Date.parse("2026-11-07T15:04:05Z"));
    expect(resolveTimestamp("Nov 7, 2026 3:22 PM UTC", ref)).toBe(Date.parse("2026-11-07T15:22:00Z"));
    expect(resolveTimestamp("14:30:15 UTC", ref)).toBe(Date.parse("2026-11-07T14:30:15Z"));
    expect(resolveTimestamp("9pm UTC", ref)).toBe(Date.parse("2026-11-07T21:00:00Z"));
  });
});

describe("Wave 37A: subagentFold.ts parity", () => {
  test("forget removes grouped subagents cleanly and parentCalls detects overlap & renames", () => {
    const fold = new SubagentFold();
    fold.harness = "claude";
    expect(fold.takeRows()).toEqual([]);
    const sendCall = (seq: number, id: string, cmd: string) => {
      const upd = {
        sessionUpdate: "tool_call",
        toolCallId: id,
        kind: "execute",
        status: "in_progress",
        rawInput: { command: cmd },
      };
      fold.reduce({ seq, at: 1000 + seq, msg: { params: { update: upd } } }, upd);
    };
    sendCall(1, "c1", `acpmux run --parent p -n alpha "task a"`);
    sendCall(2, "c2", `acpmux run --parent p -n alpha "task b"`);
    sendCall(3, "c3", `acpmux run --parent p -n beta "task c"`);
    expect(
      fold.reduceChild(
        { seq: 4, at: 1004, msg: {} },
        { event: "started", childSessionId: "ch_renamed", shortName: "beta-2", harness: "codex", prompt: "task c" },
      ),
    ).toBeUndefined();
    expect(fold.all().length).toBe(0);
    expect(
      fold.reduceChild(
        { seq: 5, at: 1005, msg: {} },
        { event: "started", childSessionId: "ch_beta", shortName: "beta", harness: "codex", prompt: "task c" },
      ),
    ).toBe("c3");
    expect(fold.all().length).toBe(1);
    expect(fold.takeRows().length).toBe(1);
    expect(fold.takeRows()).toEqual([]);
    fold.forget(new Set([fold.all()[0]!.id]));
    expect(fold.all()).toEqual([]);
  });
});

describe("Wave 37A: harnessInstalls.ts & harnessUpdateList.ts differential parity", () => {
  type HealthRow = InstallRow & {
    outdated?: boolean;
    version?: string | null;
    latest?: string | null;
    update?: { command: string; elevated?: boolean } | null;
  };

  function oracleSameInstall(a: InstallRow, b: InstallRow): boolean {
    const keysOf = (row: InstallRow) => {
      const out: string[] = [];
      if (row.path) out.push(`path:${row.path}\u0000${row.package ?? ""}`);
      if (row.update?.command) out.push(`update:${row.update.command}`);
      return out.length > 0 ? out : [`id:${row.id}`];
    };
    const ks = new Set(keysOf(a));
    return keysOf(b).some((k) => ks.has(k));
  }

  test("sameInstall, oneRowPerInstall, and outdatedHarnesses match reference oracle across randomized inputs", () => {
    const rng = makeRng(9937);
    const paths = [
      "/usr/local/bin/claude",
      "/usr/local/bin/claude/",
      "/opt/bin/codex",
      "/opt/bin/opencode",
      null,
      undefined,
    ];
    const pkgs = ["@anthropic/claude", "@openai/codex", null, undefined];
    const cmds = ["npm i -g claude", "npm i -g codex", "brew upgrade opencode", null, undefined];
    for (let trial = 0; trial < 25; trial += 1) {
      const rows: HealthRow[] = Array.from({ length: 24 }, (_, i) => {
        const cmd = cmds[Math.floor(rng() * cmds.length)];
        return {
          id: i % 5 === 0 ? "claude" : i % 5 === 1 ? "codex" : `profile-${i}`,
          path: paths[Math.floor(rng() * paths.length)],
          package: pkgs[Math.floor(rng() * pkgs.length)],
          outdated: rng() < 0.8,
          version: "1.0.0",
          latest: "2.0.0",
          update: cmd ? { command: cmd, elevated: rng() < 0.1 } : null,
        };
      });
      for (let i = 0; i < rows.length; i += 1) {
        for (let j = 0; j < rows.length; j += 1) {
          expect(sameInstall(rows[i]!, rows[j]!)).toBe(oracleSameInstall(rows[i]!, rows[j]!));
        }
      }
      const skipped: Record<string, string> = { "profile-2": "2.0.0", "profile-7": "1.9.0" };
      const except = rows[0]!.id;
      const offered = (id: string) => id !== "profile-3" && id !== "profile-9";
      const due = rows.filter((r) => r.outdated && !!r.version && !!r.latest && !!r.update && !r.update.elevated);
      const own = rows.find((r) => r.id === except);
      const oracleOut = oneRowPerInstall(due, (r) => offered(r.id)).filter((row) => {
        const profiles = due.filter((other) => oracleSameInstall(other, row));
        if (profiles.some((other) => other.id === except || (own && oracleSameInstall(other, own)))) return false;
        if (profiles.some((other) => skipped[other.id] === other.latest)) return false;
        return profiles.some((other) => offered(other.id));
      });
      expect(outdatedHarnesses(rows, skipped, except, offered).map((r) => r.id)).toEqual(oracleOut.map((r) => r.id));
      expect(groupByInstall(due).reduce((sum, g) => sum + g.length, 0)).toBe(due.length);
    }
  });
});
