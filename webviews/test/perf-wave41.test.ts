import { describe, expect, test } from "bun:test";
import {
  dashboardBuckets,
  dashboardRows,
  dashboardTally,
  failedRuns,
  keepRows,
  withRollup,
  type RollupCheck,
} from "../src/pages/github/checksModel";
import type { DashboardChecks, DashboardJob } from "../src/pages/github/types";
import { finishedTrayItems, trayItems, withSubagentLines } from "../src/agent-session/acpmux/subagents/runningTray";
import { SUBAGENTS, type Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import { SUBAGENT_DONE } from "../src/agent-session/acpmux/subagents/subagentRows";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { BackgroundCommand } from "../src/agent-session/acpmux/session-info/processes";
import type { StartedSession } from "../src/agent-session/acpmux/started/startedSessions";
import {
  buildQuickDirectoryPatch,
  buildQuickDirectoryRenamePatch,
  buildQuickDraftPatch,
  quickChanged,
} from "../src/agent-session/acpmux/cloudOptions/envQuick";
import type { CloudEnvironment } from "../src/pages/cloud/environmentModel";
import {
  channelIds,
  keepUnchanged,
  mergeMessages,
  replyCount,
  threadMessages,
  threadSummaries,
  timelineRows,
  withThreadRoots,
} from "../src/pages/home-channels/model";
import type { HomeConversation, HomeMessage } from "../src/pages/home-channels/types";

function makeJob(overrides: Partial<DashboardJob> = {}): DashboardJob {
  return {
    id: 100,
    name: "test",
    workflow: "ci",
    state: "passed",
    startedAt: "2026-12-20T00:00:00Z",
    completedAt: "2026-12-20T00:01:00Z",
    ...overrides,
  };
}

function makeSubagent(overrides: Partial<Subagent> = {}): Subagent {
  return {
    id: "sub-1",
    name: "worker",
    state: "completed",
    parent: null,
    startedAt: 1_000,
    endedAt: 2_000,
    ...overrides,
  } as Subagent;
}

function makeHomeMessage(overrides: Partial<HomeMessage> = {}): HomeMessage {
  return {
    id: "m-1",
    conversation: "c-1",
    seq: 1,
    author: "u-1",
    createdAt: new Date(2026, 5, 10, 12, 0, 0).getTime(),
    retracted: false,
    parts: [{ type: "text", text: "hi", mentions: [] }],
    reactions: [],
    ...overrides,
  };
}

function makeConversation(overrides: Partial<HomeConversation> = {}): HomeConversation {
  return {
    id: "c-1",
    kind: "direct",
    title: "",
    participants: [
      { id: "me", name: "Me" },
      { id: "peer", name: "Peer" },
    ],
    createdAt: 1_000,
    updatedAt: 1_000,
    unread: 0,
    muted: false,
    ...overrides,
  } as HomeConversation;
}

describe("Wave 41: github/checksModel", () => {
  test("dashboardRows, dashboardBuckets, dashboardTally, keepRows, and failedRuns parity", () => {
    const jobs: DashboardJob[] = [
      makeJob({ id: 1, name: "unit (0)", workflow: "ci", event: "pull_request", state: "passed", run: 10 }),
      makeJob({
        id: 2,
        name: "unit (1)",
        workflow: "ci",
        event: "pull_request",
        state: "failed",
        run: 10,
        failure: { step: "run", excerpt: "err" },
      }),
      makeJob({ id: 3, name: "unit (0)", workflow: "ci", event: "push", state: "running", run: 11 }),
      makeJob({ id: 4, name: "lint", workflow: "ci", state: "queued", run: 12 }),
      makeJob({ id: 5, name: "docs", workflow: "ci", state: "skipped", run: 13 }),
      makeJob({ id: 6, name: "e2e", workflow: "ci", state: "failed", run: 10 }),
      makeJob({ id: 7, name: "build", workflow: "ci", state: "failed", run: 14 }),
    ];
    const rows = dashboardRows(jobs);
    expect(rows.map((r) => ({ name: r.name, state: r.state, matrix: r.matrix, count: r.jobs.length }))).toEqual([
      { name: "unit", state: "failed", matrix: true, count: 2 },
      { name: "unit (0)", state: "running", matrix: false, count: 1 },
      { name: "lint", state: "queued", matrix: false, count: 1 },
      { name: "docs", state: "skipped", matrix: false, count: 1 },
      { name: "e2e", state: "failed", matrix: false, count: 1 },
      { name: "build", state: "failed", matrix: false, count: 1 },
    ]);

    const buckets = dashboardBuckets(rows);
    expect(buckets.failed.map((r) => r.name)).toEqual(["unit", "e2e", "build"]);
    expect(buckets.running.map((r) => r.name)).toEqual(["unit (0)"]);
    expect(buckets.queued.map((r) => r.name)).toEqual(["lint"]);
    expect(buckets.passed.map((r) => r.name)).toEqual(["docs"]);

    const tally = dashboardTally(jobs);
    expect(tally).toEqual({ passed: 2, failed: 3, running: 1, queued: 1, total: 7, progress: 5 / 7 });
    expect(failedRuns(jobs)).toEqual([10, 14]);

    // keepRows preserves object identity when unchanged and updates when failure excerpt or keys differ
    expect(keepRows([], rows)).toEqual(rows);
    const cloned = dashboardRows(jobs.map((j) => ({ ...j, ...(j.failure ? { failure: { ...j.failure } } : {}) })));
    const kept = keepRows(rows, cloned);
    for (let i = 0; i < rows.length; i += 1) expect(kept[i]).toBe(rows[i]);

    const changedJobs = jobs.map((j) =>
      j.id === 2 ? { ...j, failure: { step: "run", excerpt: "new-err" } } : { ...j },
    );
    const afterChange = keepRows(rows, dashboardRows(changedJobs));
    expect(afterChange[0]).not.toBe(rows[0]);
    expect(afterChange[1]).toBe(rows[1]);
  });

  test("withRollup matches all 3 check classes (bare name, /job/<id> with id===0 vs id!==0, non-job url)", () => {
    const jobUrl42 = "https://github.com/o/r/actions/runs/1/job/42";
    const jobUrl77 = "https://github.com/o/r/actions/runs/1/job/77";
    const extUrl = "https://ci.example.com/build/9";

    const checks: DashboardChecks = {
      head: "abc123",
      settled: false,
      truncated: true,
      jobs: [
        // Non-zero id whose URL mentions job/42, but id is 99 -> must NOT match rollup check for /job/42
        makeJob({ id: 99, name: "mismatch-id", state: "failed", url: jobUrl42 }),
        // Non-zero id matching /job/77 even with different url
        makeJob({ id: 77, name: "match-id", state: "failed", url: "https://other.example/x" }),
        // Zero id matching /job/42 via exact URL fallback
        makeJob({ id: 0, name: "zero-id-url", state: "failed", url: jobUrl42 }),
        // Bare commit status matched by name
        makeJob({ id: 5, name: "bare-status", state: "failed" }),
        // External URL without /job/<id>
        makeJob({ id: 6, name: "ext", state: "failed", url: extUrl }),
        // Passing job matching onBase check must NOT be marked onBase
        makeJob({ id: 88, name: "passing", state: "passed", url: "https://github.com/o/r/actions/runs/1/job/88" }),
      ],
    };

    const rollup: RollupCheck[] = [
      { name: "rollup-42", state: "failed", url: jobUrl42, onBase: true },
      { name: "rollup-77", state: "failed", url: jobUrl77, onBase: true },
      { name: "bare-status", state: "failed", onBase: true },
      { name: "ext-rollup", state: "failed", url: extUrl, onBase: true },
      { name: "passing", state: "failed", url: "https://github.com/o/r/actions/runs/1/job/88", onBase: true },
      // Missing from checks.jobs -> should be appended because truncated=true
      { name: "missing-failed", state: "failed", url: "https://github.com/o/r/actions/runs/2/job/500", onBase: true },
      { name: "missing-pending", state: "pending", url: "https://ci.example.com/build/501" },
      { name: "missing-bare", state: "pending" },
      // Passed rollup check -> must not be appended
      { name: "missing-passed", state: "passed", url: "https://ci.example.com/build/502" },
    ];

    const out = withRollup(checks, rollup);
    // Original 6 jobs
    expect(out.jobs[0]!.onBase).toBeUndefined(); // id=99 !== 42
    expect(out.jobs[1]!.onBase).toBe(true); // id=77 === 77
    expect(out.jobs[2]!.onBase).toBe(true); // id=0 && url === jobUrl42
    expect(out.jobs[3]!.onBase).toBe(true); // bare name
    expect(out.jobs[4]!.onBase).toBe(true); // non-job url
    expect(out.jobs[5]!.onBase).toBeUndefined(); // state === "passed"

    // Appended truncated jobs (jobUrl42 matched id=0 job[2], jobUrl77 matched id=77 job[1], bare-status matched job[3], extUrl matched job[4], job/88 matched job[5])
    const appended = out.jobs.slice(6);
    expect(appended.map((j) => ({ name: j.name, state: j.state, onBase: j.onBase, url: j.url }))).toEqual([
      { name: "missing-failed", state: "failed", onBase: true, url: "https://github.com/o/r/actions/runs/2/job/500" },
      { name: "missing-pending", state: "running", onBase: undefined, url: "https://ci.example.com/build/501" },
      { name: "missing-bare", state: "running", onBase: undefined, url: undefined },
    ]);
  });
});

describe("Wave 41: subagents/runningTray", () => {
  test("trayItems, finishedTrayItems, and withSubagentLines preserve ordering, owner lookup, and done lines", () => {
    const agents: Subagent[] = [
      makeSubagent({ id: "b", state: "running", startedAt: 100, background: true }),
      makeSubagent({ id: "a", state: "running", startedAt: 100, background: true }),
      makeSubagent({ id: "c", state: "running", parent: "a", startedAt: 150, background: true }),
      makeSubagent({ id: "d", state: "completed", startedAt: 50, endedAt: 300 }),
      makeSubagent({ id: "e", state: "completed", parent: "d", startedAt: 60, endedAt: 500 }),
      makeSubagent({ id: "f", state: "completed", startedAt: 70, endedAt: 400 }),
    ];
    const commands: BackgroundCommand[] = [
      {
        id: "cmd-1",
        callId: "call-1",
        state: "running",
        startedAt: 200,
        processId: "p1",
        subagent: "a",
      } as unknown as BackgroundCommand,
    ];
    const sessions: StartedSession[] = [
      { sessionId: "s-run", subsession: true, state: "running", createdAt: 250 } as unknown as StartedSession,
      { sessionId: "s-done-1", subsession: true, state: "completed", createdAt: 100 } as unknown as StartedSession,
      { sessionId: "s-done-2", subsession: true, state: "completed" } as unknown as StartedSession,
    ];

    const live = trayItems(agents, commands, sessions, true);
    const cmdItem = live.find((item) => item.kind === "command");
    expect(cmdItem && cmdItem.kind === "command" ? cmdItem.owner?.id : undefined).toBe("a");
    // Child "c" stays directly under parent "a"
    const aIdx = live.findIndex((item) => item.kind === "agent" && item.id === "a");
    expect(live[aIdx + 1]?.id).toBe("c");

    const finished = finishedTrayItems(agents, sessions);
    // Parent "d" has subtree end 500 > "f" end 400 -> "d", "e", "f", then sessions with createdAt before undefined
    expect(finished.map((item) => item.id)).toEqual(["d", "e", "f", "s-done-1", "s-done-2"]);

    // Multiple done lines inserted at the same mark stay sorted by at then id
    const rows: AcpmuxRow[] = [
      {
        id: "grp",
        kind: SUBAGENTS,
        at: 100,
        version: 1,
        subagents: [
          makeSubagent({ id: "z-done", state: "completed", startedAt: 100, endedAt: 200 }),
          makeSubagent({ id: "a-done", state: "completed", startedAt: 100, endedAt: 200 }),
          makeSubagent({ id: "m-done", state: "completed", startedAt: 100, endedAt: 150 }),
        ],
      } as AcpmuxRow,
      { id: "after", kind: "assistant", at: 300, version: 1, text: "next" } as AcpmuxRow,
    ];
    const out = withSubagentLines(rows, new Map(), false);
    const doneIds = out.filter((r) => r.kind === SUBAGENT_DONE).map((r) => r.id);
    expect(doneIds).toEqual(["subagentDone:m-done", "subagentDone:a-done", "subagentDone:z-done"]);
  });
});

describe("Wave 41: cloudOptions/envQuick", () => {
  test("quickChanged, buildQuickDraftPatch, buildQuickDirectoryPatch, and buildQuickDirectoryRenamePatch parity", () => {
    const env: CloudEnvironment = {
      id: "e1",
      name: "Prod",
      env_vars: [
        { name: "FOO", value: "1" },
        { name: "BAR", value: "2" },
      ],
      secrets: [],
      files: [{ path: "apps/api/config.json" }, { path: "apps/web/.env", content: "PORT=3000\n" }],
    } as unknown as CloudEnvironment;

    // Identical env vars (even with extra property on draft object) -> unchanged
    expect(
      quickChanged(env, [
        { name: "FOO", value: "1", extra: "ignored" } as { name: string; value: string },
        { name: "BAR", value: "2" },
      ]),
    ).toBe(false);
    expect(
      quickChanged(env, [
        { name: "FOO", value: "1" },
        { name: "BAR", value: "3" },
      ]),
    ).toBe(true);
    expect(quickChanged(env, [{ name: "FOO", value: "1" }])).toBe(true);

    const sameRoot = buildQuickDraftPatch(env, [
      { id: "1", name: "FOO", value: "1" },
      { id: "2", name: "BAR", value: "2" },
    ]);
    expect(sameRoot.hasChanges).toBe(false);
    expect(sameRoot.patch).toEqual({});

    const diffRoot = buildQuickDraftPatch(env, [
      { id: "1", name: "FOO", value: "1" },
      { id: "2", name: "BAR", value: "99" },
    ]);
    expect(diffRoot.hasChanges).toBe(true);
    expect(diffRoot.patch.env_vars).toEqual([
      { name: "FOO", value: "1" },
      { name: "BAR", value: "99" },
    ]);

    // Directory patch: unchanged content vs updated content (preserving undefined-content sibling file)
    const dirSame = buildQuickDirectoryPatch(env, "apps/web", [{ id: "1", name: "PORT", value: "3000" }]);
    expect(dirSame.hasChanges).toBe(false);
    expect(dirSame.patch).toEqual({});

    const dirChanged = buildQuickDirectoryPatch(env, "apps/web", [{ id: "1", name: "PORT", value: "4000" }]);
    expect(dirChanged.hasChanges).toBe(true);
    expect(dirChanged.patch.files).toEqual([
      { path: "apps/api/config.json" },
      { path: "apps/web/.env", content: "PORT=4000\n" },
    ]);

    const renamed = buildQuickDirectoryRenamePatch(env, "apps/web", "apps/mobile");
    expect(renamed.hasChanges).toBe(true);
    expect(renamed.patch.files).toEqual([
      { path: "apps/api/config.json" },
      { path: "apps/mobile/.env", content: "PORT=3000\n" },
    ]);
  });
});

describe("Wave 41: home-channels/model", () => {
  test("timelineRows day boundaries, DST dates, year<100, and NaN timestamps match Date getters", () => {
    const times = [
      new Date(2026, 2, 7, 23, 30, 0).getTime(),
      new Date(2026, 2, 8, 1, 30, 0).getTime(), // US spring-forward day
      new Date(2026, 2, 8, 3, 30, 0).getTime(),
      new Date(2026, 2, 9, 0, 10, 0).getTime(),
      new Date(2026, 10, 1, 0, 30, 0).getTime(), // US fall-back day
      new Date(2026, 10, 1, 2, 30, 0).getTime(),
      new Date(2026, 10, 2, 0, 10, 0).getTime(),
      new Date(2026, 10, 2, 12, 0, 0).getTime(),
      Date.UTC(50, 0, 1, 12, 0, 0), // year < 100
      Number.NaN,
    ];
    const msgs = times.map((t, i) => makeHomeMessage({ id: `m-${i}`, seq: i + 1, createdAt: t, author: "u-1" }));
    const rows = timelineRows(msgs);
    const dayRows = rows.filter((r) => r.kind === "day").map((r) => r.key);

    const expectedDays: string[] = [];
    let prev: string | undefined;
    for (const t of times) {
      const d = new Date(t);
      const k = `day-${d.getFullYear()}-${d.getMonth()}-${d.getDate()}`;
      if (k !== prev) expectedDays.push(k);
      prev = k;
    }
    expect(dayRows).toEqual(expectedDays);
  });

  test("mergeMessages fast paths (append, in-place replace, in-order insert) and fallback (unsorted/dups/NaN) + withThreadRoots", () => {
    const m1 = makeHomeMessage({ id: "m-1", seq: 1 });
    const m2 = makeHomeMessage({ id: "m-2", seq: 2, threadRoot: "m-1" });
    const m3 = makeHomeMessage({ id: "m-3", seq: 3, replyTo: { message: "m-2", partIndex: 0 } });
    const m4 = makeHomeMessage({ id: "m-4", seq: 4 });

    // Append fast path + derived threadRoot via withThreadRoots
    const appended = mergeMessages([m1, m2], [m3, m4], 10);
    expect(appended.map((m) => m.id)).toEqual(["m-1", "m-2", "m-3", "m-4"]);
    expect(appended[2]!.threadRoot).toBe("m-1");

    // In-place replacement fast path (single incoming with existing seq)
    const m2Edited = makeHomeMessage({
      id: "m-2",
      seq: 2,
      threadRoot: "m-1",
      parts: [{ type: "text", text: "edited", mentions: [] }],
    });
    const replaced = mergeMessages([m1, m2, m4], [m2Edited], 10);
    expect(replaced.map((m) => m.seq)).toEqual([1, 2, 4]);
    expect(replaced[1]).toBe(m2Edited);

    // Mid-window single insert fast path
    const inserted = mergeMessages([m1, m4], [m2], 10);
    expect(inserted.map((m) => m.seq)).toEqual([1, 2, 4]);

    // Unsorted + duplicate fallback + limit trimming
    const unsorted = mergeMessages([m4, m1], [m2, m4], 2);
    expect(unsorted.map((m) => m.seq)).toEqual([2, 4]);

    // No-reply fast path returns identical array reference from withThreadRoots
    const plain = [m1, m4];
    expect(withThreadRoots(plain)).toBe(plain);

    // threadSummaries, threadMessages, replyCount
    const summaries = threadSummaries(appended, { after: 1, through: 3 }, "other");
    expect(summaries.get("m-1")?.count).toBe(2);
    expect(summaries.get("m-1")?.unread).toBe(2);
    const tm = threadMessages(appended, "m-1");
    expect(tm.root?.id).toBe("m-1");
    expect(tm.replies.map((r) => r.id)).toEqual(["m-2", "m-3"]);
    expect(replyCount(tm.replies, undefined)).toBe(2);
    expect(replyCount(tm.replies, { root: "m-1", replyCount: 5, lastReplySeq: 2, authors: ["u-1"] })).toBe(6);
  });

  test("channelIds and keepUnchanged preserve identity and handle nested arrays", () => {
    const c1 = makeConversation({ id: "dm-old", createdAt: 100, title: "Old" });
    const c2 = makeConversation({ id: "dm-new-titled", createdAt: 200, title: "Channel" });
    const c3 = makeConversation({ id: "dm-new-untitled", createdAt: 300, title: "" });
    const c4 = makeConversation({ id: "grp", kind: "group", title: "Team" });
    expect([...channelIds([c2, c1, c3, c4], "me")].sort()).toEqual(["dm-new-titled", "grp"]);

    const prev = new Map([
      [c1.id, c1],
      [c4.id, c4],
    ]);
    const c1Clone = makeConversation({ id: "dm-old", createdAt: 100, title: "Old" });
    const c4Changed = makeConversation({ id: "grp", kind: "group", title: "Team 2" });
    const kept = keepUnchanged(prev, [c1Clone, c4Changed]);
    expect(kept[0]).toBe(c1);
    expect(kept[1]).toBe(c4Changed);
    expect(keepUnchanged(new Map(), [c1Clone])[0]).toBe(c1Clone);
  });
});
