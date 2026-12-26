import { expect, test } from "bun:test";
import { noteKeptPrefix, noteKeptSuffix } from "../conversation/prefixFlatMap";
import type { AcpmuxRow } from "../model";
import { sessionSummary, transcriptBackground, type SummarySourceKind } from "./sessionSummary";
import { transcriptPullRequests } from "./transcriptPullRequests";

const fresh = (rows: readonly AcpmuxRow[]): AcpmuxRow[] =>
  rows.map((row) => JSON.parse(JSON.stringify(row)) as AcpmuxRow);

function makeReply(id: string, at: number, text: string, streaming = false): AcpmuxRow {
  return { id, version: 1, at, kind: "assistant", text, ...(streaming ? { streaming: true } : {}) } as AcpmuxRow;
}

function makeToolRow(
  id: string,
  at: number,
  tool: Record<string, unknown>,
  extra: Record<string, unknown> = {},
): AcpmuxRow {
  return {
    id,
    version: 1,
    at,
    kind: "activity",
    items: [{ kind: "tool", tool }],
    ...extra,
  } as unknown as AcpmuxRow;
}

test("link scanner matches URL boundaries, punctuation, cmux schemes, Unicode whitespace, and GitHub links", () => {
  const cases: { text: string; expectedUrls: string[]; expectedKinds?: SummarySourceKind[] }[] = [
    { text: "plain text with no links at all", expectedUrls: [] },
    { text: "http:// alone and https:// followed by space", expectedUrls: [] },
    {
      text: "blocked foohttps://a.com x.http://b.com a-https://c.com a+http://d.com a_https://e.com",
      expectedUrls: [],
    },
    {
      text: "ok (https://www.example.com/path/.) \"http://a.io:8080/x,\" 'https://b.io?k=1#f!' <https://c.io;>",
      expectedUrls: ["https://www.example.com/path/", "http://a.io:8080/x", "https://b.io?k=1#f", "https://c.io"],
    },
    {
      text: "foo://https://after-slash.example/ok and \u00a0https://nbsp.example/1\u3000https://ideographic.example/2",
      expectedUrls: ["https://after-slash.example/ok", "https://nbsp.example/1", "https://ideographic.example/2"],
    },
    {
      text: "dup https://dup.example/a and https://dup.example/a and https://dup.example/b",
      expectedUrls: ["https://dup.example/a", "https://dup.example/b"],
    },
    {
      text: "cmux invalid cmux-://session/1 and x-cmux://session/2 vs valid cmux://session/abc123 and cmux-dev://session/xyz",
      expectedUrls: ["cmux://session/abc123", "cmux-dev://session/xyz"],
    },
    {
      text: "gh https://github.com/acme/app/pull/42?w=1#diff and https://github.com/acme/app/issues/7",
      expectedUrls: ["https://github.com/acme/app/pull/42", "https://github.com/acme/app/issues/7"],
      expectedKinds: ["pullRequest", "issue"],
    },
  ];
  for (let i = 0; i < cases.length; i += 1) {
    const c = cases[i]!;
    const summary = sessionSummary([makeReply(`r-${i}`, i + 1, c.text)], "acme/app", "/w");
    expect(summary.sources.map((s) => s.url)).toEqual(c.expectedUrls);
    if (c.expectedKinds) {
      expect(summary.sources.map((s) => s.kind)).toEqual(c.expectedKinds);
    }
  }
});

test("toolSourceFinds preserves shell line continuations, fetch fallbacks, and body sanitization", () => {
  const rows: AcpmuxRow[] = [
    makeToolRow("t1", 1, {
      id: "t1",
      kind: "execute",
      title: "curl",
      status: "completed",
      command: "echo https:\\\n//continued.example/ok",
      output: "",
    }),
    makeToolRow("t2", 2, {
      id: "t2",
      kind: "execute",
      title: "gh comment",
      status: "completed",
      command: 'gh pr comment 12 --body "https://ignored-body.example/x" && echo https://kept.example/y',
      output: "",
    }),
    makeToolRow("t3", 3, {
      id: "t3",
      kind: "fetch",
      title: "Fetch docs without scheme",
      status: "completed",
      output: "plain body",
    }),
    makeToolRow("t4", 4, {
      id: "t4",
      kind: "fetch",
      title: "Fetch with scheme",
      status: "completed",
      output: "loaded https://fetched.example/page",
    }),
  ];
  const summary = sessionSummary(rows, "acme/app", "/w");
  expect(summary.sources.map((s) => s.url ?? s.label)).toEqual([
    "https://continued.example/ok",
    "https://kept.example/y",
    "Fetch docs without scheme",
    "https://fetched.example/page",
  ]);
});

test("transcriptBackground keeps reference identity across unchanged snapshots and tracks tail shell/end updates", () => {
  const base: AcpmuxRow[] = [
    makeToolRow("bg-1", 1, {
      id: "bg-1",
      kind: "execute",
      title: "watch",
      status: "completed",
      command: "npm run watch",
      inputSummary: JSON.stringify({ command: "npm run watch", run_in_background: true, description: "Watcher" }),
      startedAt: 100,
    }),
  ];
  const first = transcriptBackground(base);
  expect(first.tasks).toEqual([
    { id: "bg-1", command: "npm run watch", description: "Watcher", state: "running", startedAt: 100 },
  ]);

  // Non-background row appended: exact same object returned in O(1).
  const withNoop = [...base, makeReply("r1", 2, "still running")];
  noteKeptPrefix(withNoop, base, base.length, true);
  expect(transcriptBackground(withNoop)).toBe(first);

  // Second background shell appended: incremental tail append matches fresh oracle.
  const withBg2 = [
    ...withNoop,
    makeToolRow("bg-2", 3, {
      id: "bg-2",
      kind: "execute",
      title: "serve",
      status: "completed",
      command: "bun dev",
      inputSummary: JSON.stringify({ command: "bun dev", run_in_background: true }),
      startedAt: 200,
    }),
  ];
  noteKeptPrefix(withBg2, withNoop, withNoop.length, true);
  const second = transcriptBackground(withBg2);
  expect(second).toEqual(transcriptBackground(fresh(withBg2)));
  // Previous snapshot remains unmutated.
  expect(first.tasks).toHaveLength(1);

  // First background shell ends via backgroundTask row: incremental copy-on-write matches fresh oracle.
  const withEnd = [
    ...withBg2,
    {
      id: "end-1",
      version: 1,
      at: 4,
      kind: "backgroundTask",
      backgroundTask: { toolCallId: "bg-1", command: "npm run watch", state: "completed" },
    } as unknown as AcpmuxRow,
  ];
  noteKeptPrefix(withEnd, withBg2, withBg2.length, true);
  const third = transcriptBackground(withEnd);
  expect(third).toEqual(transcriptBackground(fresh(withEnd)));
  expect(second.tasks[0]?.state).toBe("running");
  expect(third.tasks[0]?.state).toBe("completed");
});

test("transcriptPullRequests caller sorting does not corrupt cached results", () => {
  const rows: AcpmuxRow[] = [
    makeReply("r1", 1, "see acme/app#20 and acme/app#5"),
    makeToolRow("t1", 2, { id: "t1", kind: "execute", title: "ls", status: "completed", command: "ls", output: "" }),
  ];
  const sorted = transcriptPullRequests(rows, { folder: "acme/app", replies: true }).sort(
    (a, b) => a.number - b.number,
  );
  expect(sorted.map((p) => p.number)).toEqual([5, 20]);
  const original = transcriptPullRequests(rows, { folder: "acme/app", replies: true });
  expect(original.map((p) => p.number)).toEqual([20, 5]);
});

test("incremental sessionSummary, transcriptPullRequests, and transcriptBackground match fresh oracle across 100 randomized mutations", () => {
  let seed = 0x51a7c0de;
  const next = (mod: number) => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed % mod;
  };

  let rows: AcpmuxRow[] = [];
  let seq = 1;
  const launchedBg: string[] = [];

  const makeRandomRow = (idNum: number): AcpmuxRow => {
    const kind = next(11);
    switch (kind) {
      case 0:
        return makeToolRow(`ls-${idNum}`, idNum, {
          id: `ls-${idNum}`,
          kind: "execute",
          title: "ls",
          status: "completed",
          command: "ls -la",
          output: `dir ${idNum}`,
        });
      case 1:
        return makeReply(
          `rep-url-${idNum}`,
          idNum,
          `Check https://docs.example.com/p/${next(15)} and https://github.com/acme/app/issues/${1 + next(12)}.`,
        );
      case 2:
        return makeReply(
          `rep-name-${idNum}`,
          idNum,
          `Also inspect core #${1 + next(8)} and #${1 + next(10)} in this repo.`,
        );
      case 3: {
        const bgId = `bg-${idNum}`;
        launchedBg.push(bgId);
        return makeToolRow(bgId, idNum, {
          id: bgId,
          kind: "execute",
          title: `job ${idNum}`,
          status: "completed",
          command: `make job-${idNum}`,
          inputSummary: JSON.stringify({
            command: `make job-${idNum}`,
            run_in_background: true,
            description: `Job ${idNum}`,
          }),
          startedAt: idNum * 1000,
          output: `started https://ci.example.com/run/${next(10)}`,
        });
      }
      case 4: {
        const target = launchedBg.length > 0 ? launchedBg[next(launchedBg.length)]! : `orphan-${idNum}`;
        const state = next(2) === 0 ? "completed" : "failed";
        return {
          id: `end-${idNum}`,
          version: 1,
          at: idNum,
          kind: "backgroundTask",
          backgroundTask: { toolCallId: target, command: `cmd-${target}`, state },
        } as unknown as AcpmuxRow;
      }
      case 5: {
        const prNum = 1 + next(12);
        const repo = next(3) === 0 ? "org/core" : "acme/app";
        return makeToolRow(`gh-open-${idNum}`, idNum, {
          id: `gh-open-${idNum}`,
          kind: "execute",
          title: "gh pr create",
          status: "completed",
          command: `gh pr create --title "Fix ${prNum}"`,
          output: `https://github.com/${repo}/pull/${prNum}\n`,
        });
      }
      case 6: {
        const prNum = 1 + next(12);
        const verbs = ["merge", "close", "reopen", "view", "comment"] as const;
        const verb = verbs[next(verbs.length)]!;
        const repoArg = next(2) === 0 ? " -R acme/app" : "";
        return makeToolRow(`gh-act-${idNum}`, idNum, {
          id: `gh-act-${idNum}`,
          kind: "execute",
          title: `gh pr ${verb}`,
          status: "completed",
          command: `gh pr ${verb} ${prNum}${repoArg}`,
          endedAt: idNum * 1000,
          output: "",
        });
      }
      case 7:
        return makeToolRow(`edit-${idNum}`, idNum, {
          id: `edit-${idNum}`,
          kind: "edit",
          title: "Edit",
          status: "completed",
          diffs: [{ path: `/w/src/f${next(6)}.ts`, oldText: "a\n", newText: `b${idNum}\n` }],
        });
      case 8:
        return makeToolRow(`cron-${idNum}`, idNum, {
          id: `cron-${idNum}`,
          kind: "execute",
          title: "CronCreate",
          status: "completed",
          inputSummary: JSON.stringify({ prompt: `poll ${idNum}`, cron: "*/5 * * * *", recurring: true }),
          startedAt: idNum * 1000,
          output: `created job-${idNum}`,
        });
      case 9:
        return makeToolRow(`think-${idNum}`, idNum, {
          id: `think-${idNum}`,
          kind: "think",
          title: `Research task ${idNum}`,
          status: next(2) === 0 ? "completed" : "running",
        });
      default:
        return makeReply(`stream-${idNum}`, idNum, `streaming #${1 + next(12)} https://live.example/${idNum}`, true);
    }
  };

  for (let step = 0; step < 100; step += 1) {
    const prev = rows;
    const op = rows.length === 0 ? 0 : next(10);
    if (op < 7) {
      // Tail append (1..3 rows)
      const count = 1 + next(3);
      const added = Array.from({ length: count }, () => makeRandomRow(seq++));
      rows = [...prev, ...added];
      noteKeptPrefix(rows, prev, prev.length, true);
    } else if (op === 7) {
      // Replace tail row (e.g. streaming reply settles or tool completes)
      const replaced = makeRandomRow(seq++);
      rows = [...prev.slice(0, -1), replaced];
      noteKeptPrefix(rows, prev, prev.length - 1, true);
    } else if (op === 8) {
      // Older-page prepend (2..4 rows in front)
      const count = 2 + next(3);
      const older = Array.from({ length: count }, () => makeRandomRow(seq++));
      rows = [...older, ...prev];
      noteKeptSuffix(rows, prev, prev.length, true);
    } else {
      // Identical content copy (unnoted)
      rows = prev.slice();
    }

    const incInspector = sessionSummary(rows, "acme/app", "/w");
    const oracleInspector = sessionSummary(fresh(rows), "acme/app", "/w");
    expect(incInspector).toEqual(oracleInspector);

    const incCard = sessionSummary(rows, undefined, "/w");
    const oracleCard = sessionSummary(fresh(rows), undefined, "/w");
    expect(incCard).toEqual(oracleCard);

    const incBg = transcriptBackground(rows);
    const oracleBg = transcriptBackground(fresh(rows));
    expect(incBg).toEqual(oracleBg);

    const incPr = transcriptPullRequests(rows, { folder: "acme/app", replies: true });
    const oraclePr = transcriptPullRequests(fresh(rows), { folder: "acme/app", replies: true });
    expect(incPr).toEqual(oraclePr);
  }
});

test("summary and PR incremental caches release closed chats on GC", async () => {
  const open = (): WeakRef<readonly AcpmuxRow[]>[] => {
    const first: AcpmuxRow[] = [];
    for (let i = 0; i < 40; i += 1) {
      first.push(makeReply(`gc-r-${i}`, i, `See https://example.com/gc/${i} and #${i + 1}`));
      first.push(
        makeToolRow(`gc-bg-${i}`, i, {
          id: `gc-bg-${i}`,
          kind: "execute",
          title: `bg ${i}`,
          status: "completed",
          command: `make gc-${i}`,
          inputSummary: JSON.stringify({ command: `make gc-${i}`, run_in_background: true }),
          output: `https://ci.example.com/gc/${i}`,
        }),
      );
    }
    const next = [...first, makeReply("gc-tail", 99, "See https://example.com/gc/tail and #999")];
    noteKeptPrefix(next, first, first.length, true);
    sessionSummary(first, "acme/app", "/w");
    sessionSummary(next, "acme/app", "/w");
    transcriptBackground(next);
    transcriptPullRequests(next, { folder: "acme/app", replies: true });
    return [new WeakRef(first), new WeakRef(next)];
  };
  const closed = [...open(), ...open()];
  for (let pass = 0; pass < 4; pass += 1) {
    await new Promise((resolve) => setImmediate(resolve));
    Bun.gc(true);
  }
  expect(closed.filter((ref) => ref.deref() !== undefined).length).toBe(0);
});

test("in-place rows.push mutations invalidate cached snapshots cleanly", () => {
  const rows: AcpmuxRow[] = [makeReply("m1", 1, "see https://one.example/a and #10")];
  expect(sessionSummary(rows, "acme/app", "/w").sources.map((s) => s.url)).toEqual([
    "https://one.example/a",
    "https://github.com/acme/app/issues/10",
  ]);
  rows.push(makeReply("m2", 2, "and https://two.example/b and #20"));
  expect(sessionSummary(rows, "acme/app", "/w").sources.map((s) => s.url)).toEqual([
    "https://one.example/a",
    "https://github.com/acme/app/issues/10",
    "https://two.example/b",
    "https://github.com/acme/app/issues/20",
  ]);
  expect(transcriptPullRequests(rows, { folder: "acme/app", replies: true }).map((p) => p.number)).toEqual([10, 20]);
});
