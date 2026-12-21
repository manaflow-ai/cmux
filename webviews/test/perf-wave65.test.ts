import { describe, expect, test } from "bun:test";
import {
  changedByTools,
  namesCheckpointFile,
  outsideRepository,
  turnCounts,
  turnDisplay,
  type TurnCheckpointLoad,
} from "../src/agent-session/acpmux/changes/turnCheckpoint";
import type { TurnFile } from "../src/agent-session/acpmux/diff";
import {
  agentRun,
  backgroundOutputPath,
  harnessFamily,
  promptTitle,
  runReply,
  simpleCommands,
} from "../src/agent-session/acpmux/subagents/agentRuns";
import {
  distinctSummary,
  isFragment,
  localized,
  mergedView,
  readableChanges,
  readableUpdate,
  releaseView,
  titleKey,
} from "../src/pages/changelog/model";
import {
  STARTED_SESSIONS,
  sessionMentions,
  splitMentions,
  startedPullRequests,
  startedSessions,
  withStartedSessions,
  type StartedCache,
  type StartedSession,
} from "../src/agent-session/acpmux/started/startedSessions";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  NATIVE_PICK_HEADER,
  SHOWN_ROWS,
  clockTime,
  exportFileName,
  pointedElements,
  visibleRows,
  type InspectorRow,
} from "../src/agent-session/acpmux/inspectorModel";
import { UI_PICK_HEADER } from "../src/agent-session/acpmux/composer/uiPickModel";
import { isPullRequestCommand, shellCommands } from "../src/agent-session/acpmux/summary/shellCommands";

describe("perf-wave65: turnCheckpoint", () => {
  test("indexes multi-hunk checkpoint review keys, handles ambiguous aliases and NFC/NFD outsideRepository", () => {
    const rootNfd = "/Users/dev/cafe\u0301";
    const rootNfc = "/Users/dev/caf\u00e9";
    const toolFile: TurnFile = {
      path: `${rootNfc}/src/a.ts`,
      displayPath: "src/a.ts",
      canonical: `${rootNfc}/src/a.ts`,
      additions: 2,
      deletions: 2,
      created: false,
      edits: [
        {
          toolId: "t1",
          numbered: true,
          hunks: [
            {
              lines: [
                { type: "context", text: "ctx1", oldLine: 1, newLine: 1 },
                { type: "del", text: "old1", oldLine: 2 },
                { type: "add", text: "new1", newLine: 2 },
              ],
            },
            {
              lines: [
                { type: "context", text: "ctx2", oldLine: 20, newLine: 20 },
                { type: "del", text: "old2", oldLine: 21 },
                { type: "add", text: "new2", newLine: 21 },
              ],
            },
          ],
        },
      ],
    };
    const outsideTool: TurnFile = {
      path: "/tmp/outside.txt",
      displayPath: "/tmp/outside.txt",
      canonical: "/tmp/outside.txt",
      additions: 1,
      deletions: 0,
      created: true,
      edits: [],
    };
    const load: TurnCheckpointLoad = {
      state: "loaded",
      checkpointId: "cp-1",
      changeSet: {
        scope: "lastTurn",
        root: rootNfd,
        files: [
          {
            path: "src/a.ts",
            status: "modified",
            additions: 2,
            deletions: 2,
            patch: "@@ -1,3 +1,3 @@\n ctx1\n-old1\n+new1\n@@ -20,3 +20,3 @@\n ctx2\n-old2\n+new2",
          },
          {
            path: "src/untracked.ts",
            status: "added",
            additions: 1,
            deletions: 0,
            patch: "@@ -0,0 +1,1 @@\n+hello",
          },
        ],
      },
    };
    const t = ((k: string) => k) as unknown as Parameters<typeof turnDisplay>[0];
    const display = turnDisplay(t, [toolFile, outsideTool], load, false);
    expect(display.source).toBe("checkpoint");
    expect(display.files.map((f) => f.displayPath)).toEqual(["src/a.ts", "src/untracked.ts", "/tmp/outside.txt"]);
    expect(display.files[0]!.outside).toBeUndefined();
    expect(display.files[0]!.edits[0]!.hunks.map((h) => h.reviewKeys?.length)).toEqual([1, 1]);
    expect(display.files[1]!.outside).toBe(true);
    expect(outsideRepository([toolFile, outsideTool], rootNfd, display.files.slice(0, 2))).toEqual([outsideTool]);
    expect(changedByTools(display.files[0]!, [toolFile])).toBe(true);
    expect(namesCheckpointFile({ path: "/tmp/cafe\u0301/src/a.ts" }, display.files[0]!, `${rootNfd}/`)).toBe(true);
    const counts = turnCounts([toolFile, outsideTool], load);
    expect(counts.additions).toBe(4);
    expect(counts.deletions).toBe(2);
    expect(counts.outside).toBe(true);
  });
});

describe("perf-wave65: agentRuns", () => {
  test("handles fast-reject, quoted/escaped CLI names, operators, and runReply line terminators", () => {
    expect(agentRun("git status --short && bun test")).toBeUndefined();
    expect(agentRun(`'cod'ex exec "check parity"`)).toEqual({ harness: "codex", prompt: "check parity" });
    expect(agentRun(`c\\laude -p --model opus "summarize"`)).toEqual({
      harness: "claude",
      model: "opus",
      prompt: "summarize",
    });
    expect(agentRun("acpmux run -m claude/opus -e high -n w1 --parent p1 do work")).toEqual({
      harness: "claude",
      model: "opus",
      effort: "high",
      session: "w1",
      parent: "p1",
      prompt: "do work",
    });
    expect(simpleCommands(`echo a && cat <<EOF | grep x\nhello\nEOF\n`)).toEqual([
      { argv: ["echo", "a"] },
      { argv: ["cat"], stdin: { text: "hello" } },
      { argv: ["grep", "x"] },
    ]);
    // Line terminators \r, \u2028, \u2029 before "tokens used\n"
    expect(runReply("preamble\rtokens used\n1,234\nfinal answer")).toBe("final answer");
    expect(runReply("preamble\u2028tokens used\n42\nfinal unicode")).toBe("final unicode");
    expect(runReply("preamble\u2029tokens used\n9\nlast line\nShell cwd was reset to /tmp\n")).toBe("last line");
    expect(runReply("not-start tokens used\n9\nkept")).toBe("not-start tokens used\n9\nkept");
    expect(promptTitle("\n  \n## Build faster parser\nsecond line")).toBe("Build faster parser");
    expect(harnessFamily("claude-sr2/opus")).toBe("claude");
    expect(backgroundOutputPath("Output is being written to: /tmp/a.output.")).toBe("/tmp/a.output");
    expect(backgroundOutputPath("nothing here")).toBeUndefined();
  });
});

describe("perf-wave65: changelog/model", () => {
  test("resolves truncated entries, internal prefixes, Unicode titleKey/isFragment, and readableUpdate", () => {
    expect(titleKey("  Foo   Bar… ")).toBe("foo bar");
    expect(titleKey("‘Smart’   Café!!")).toBe("'smart' café");
    expect(isFragment("macOS sidebar fix")).toBe(false);
    expect(isFragment("and keep it")).toBe(true);
    expect(isFragment("Three words only")).toBe(true);
    expect(isFragment("Three words only.")).toBe(false);
    expect(isFragment("One\u00a0two\u00a0three\u00a0four")).toBe(false);
    expect(distinctSummary("Fix crash.", "“Fix crash”")).toBe("");
    expect(localized({ en: "Hello", "zh-Hans": "你好" }, "zh-Hans-CN")).toBe("你好");

    const notes = {
      build: "b1",
      shortVersion: "1.0.0",
      date: "2026-12-20",
      changes: [],
      items: [
        { title: "feat(editor): improve tab switching speed for every workspace (#10)", pr: 10 },
        { title: "feat: sidebar layout refresh tweak (#11)", pr: 11, internal: true },
        { title: "feat(search): temporary flag (#12)", pr: 12 },
        { title: 'Revert "feat(search): temporary flag (#12)"', pr: 13 },
      ],
      highlights: [],
      summary: [
        { group: "improved", title: "Improve tab switching speed…" },
        { group: "improved", title: "Sidebar layout refresh" },
        { group: "improved", title: "Sidebar layout refreshes" },
      ],
    };
    const view = releaseView(notes, "en");
    const titles = view.groups.flatMap((g) => g.items.map((i) => i.title));
    expect(titles).toContain("Improve tab switching speed for every workspace");
    // Prefix "sidebar layout refresh" matches internal change "sidebar layout refresh tweak"
    expect(titles).not.toContain("Sidebar layout refresh");
    // Non-space-delimited "sidebar layout refreshes" does NOT match the internal prefix
    expect(titles).toContain("Sidebar layout refreshes");
    expect(readableChanges(notes.items).changes.map((c) => c.pr)).toEqual([10]);

    const merged = mergedView([notes], "en");
    expect(merged.count).toBe(view.count);

    const upd = readableUpdate({
      version: "1.0.0",
      build: "b1",
      fromVersion: "0.9.0",
      fromBuild: "b0",
      source: "summary",
      language: "en",
      changelog: { from: "b0", to: "b1" },
      moreCount: 2,
      items: [{ id: "summary-0", category: "improved", title: "Faster tabs", summary: null, media: null }],
      rest: [
        { id: "summary-1", category: "improved", title: "Faster tabs.", summary: null, media: null },
        { id: "summary-2", category: "fixed", title: "Fix scroll jump", summary: null, media: null },
      ],
    });
    expect(upd.items.map((i) => i.title)).toEqual(["Faster tabs"]);
    expect(upd.rest?.map((i) => i.title)).toEqual(["Fix scroll jump"]);
    expect(upd.moreCount).toBe(1);
  });
});

describe("perf-wave65: startedSessions", () => {
  test("preserves exact cardRow cache invalidation across all fields and splitMentions parity", () => {
    const rows: AcpmuxRow[] = [{ id: "u1", kind: "user", at: 10, version: 1 }];
    const cache: StartedCache = new Map();
    const base: StartedSession = {
      sessionId: "s-1",
      title: "Worker One Task",
      state: "idle",
      named: true,
      createdAt: 20,
      pullRequests: { count: 2, number: 10, repo: "cmux", tone: "ready", others: [{ number: 9, repo: "cmux" }] },
      retry: { attempt: 1, of: 3, reason: "rate_limit", nextAt: 500 },
    };
    const first = withStartedSessions(rows, [base], cache)[1]!;
    expect(first.kind).toBe(STARTED_SESSIONS);
    // Cloned deep-equal object hits cache
    const second = withStartedSessions(
      rows,
      [
        {
          ...base,
          pullRequests: { ...base.pullRequests!, others: [{ number: 9, repo: "cmux" }] },
          retry: { ...base.retry! },
        },
      ],
      cache,
    )[1]!;
    expect(second).toBe(first);
    // Changing nested retry.nextAt or pullRequests.others invalidates cache
    const third = withStartedSessions(rows, [{ ...base, retry: { ...base.retry!, nextAt: 600 } }], cache)[1]!;
    expect(third).not.toBe(second);
    expect(third.version).toBe(first.version + 1);

    const fourth = withStartedSessions(
      rows,
      [{ ...base, pullRequests: { ...base.pullRequests!, others: [{ number: 8, repo: "cmux" }] } }],
      cache,
    )[1]!;
    expect(fourth).not.toBe(third);
    expect(fourth.version).toBe(third.version + 1);

    // Mentions splitting (single mention + multi mention + URL boundary)
    const singleMentions = sessionMentions([{ sessionId: "sess-one", title: "Short", state: "idle" }]);
    expect(splitMentions("see sess-one and https://x/sess-one/log", singleMentions)).toEqual([
      "see ",
      { mention: singleMentions[0]!, text: "sess-one" },
      " and https://x/sess-one/log",
    ]);
    const multiMentions = sessionMentions([
      base,
      { sessionId: "s-2", title: "Rocket 🚀 Launch", state: "running", named: true },
    ]);
    expect(splitMentions("Checked Rocket 🚀 Launch and s-1.", multiMentions).length).toBe(5);
    expect(splitMentions("plain paragraph without mentions", multiMentions)).toEqual([
      "plain paragraph without mentions",
    ]);

    expect(
      startedPullRequests({
        sessionId: "x",
        pullRequestUrls: [
          "https://github.com/a/repo1/pull/42",
          "https://github.com/b/repo2/pull/42",
          "https://github.com/a/repo1/pull/43",
        ],
        pullRequest: { number: 42, state: "open", checks: "passing" },
      } as Parameters<typeof startedPullRequests>[0]),
    ).toEqual({
      count: 3,
      number: 42,
      tone: "ready",
      others: [
        { repo: "repo1", number: 43 },
        { repo: "repo1", number: 42 },
      ],
    });
    expect(startedSessions([], undefined)).toEqual([]);
  });
});

describe("perf-wave65: inspectorModel", () => {
  test("visibleRows backward scan matches tail SHOWN_ROWS and pointedElements handles escapes", () => {
    const total = SHOWN_ROWS + 300;
    const rows: InspectorRow[] = Array.from({ length: total }, (_, i) => ({
      key: `w${i}`,
      at: 1000 + i,
      dir: "in",
      kind: i % 2 === 0 ? "notify" : "response",
      name: i % 3 === 0 ? "TargetEvent" : "Other",
      body: `payload ${i}`,
      pointed: i % 4 === 0 ? ["TabBar"] : undefined,
    }));
    const vis = visibleRows(rows, "targetevent", false);
    expect(vis.length).toBe(Math.min(SHOWN_ROWS, rows.filter((r) => r.name === "TargetEvent").length));
    expect(vis[vis.length - 1]!.key).toBe(`w${total - 1 - ((total - 1) % 3)}`);
    expect(vis[0]!.at).toBeLessThan(vis[vis.length - 1]!.at);

    const pointedOnly = visibleRows(rows, "tabbar", true);
    expect(pointedOnly.every((r) => r.pointed?.includes("TabBar"))).toBe(true);

    const mixed = `${NATIVE_PICK_HEADER}\\nTab: Main\\n...${UI_PICK_HEADER}\\nComponent: Sidebar\\u0052ow\\n`;
    expect(pointedElements(mixed)).toEqual(['Tab "Main"', "SidebarRow"]);
    expect(clockTime(new Date(2026, 0, 2, 3, 4, 5, 6).getTime())).toBe("03:04:05.006");
    expect(exportFileName("1234567890", new Date(2026, 0, 2, 3, 4, 5))).toBe("acp-12345678-20260102-030405.jsonl");
  });
});

describe("perf-wave65: shellCommands", () => {
  test("linear ASCII tokenizer and non-ASCII fallback match shell grammar and PR command detection", () => {
    expect(shellCommands("echo a\\\nb && if true; then gh pr create; else echo no; fi")).toEqual([
      "echo ab",
      "true",
      "gh pr create",
    ]);
    expect(shellCommands("for x in; do gh pr merge 1; done && echo done")).toEqual(["echo done"]);
    expect(shellCommands("echo \\$(foo) \\\\$(bar) \\(baz)")).toEqual(["echo \\$", "foo", "bar", "\\\\ $() \\(baz"]);
    expect(shellCommands("echo\u00a0hello && true")).toEqual(["echo hello", "true"]);
    expect(isPullRequestCommand("git status")).toBe(false);
    expect(isPullRequestCommand("FOO=1 env -u BAR timeout -s TERM 60 /usr/local/bin/gh pr create")).toBe(true);
    expect(isPullRequestCommand("timeout 30 echo gh pr create")).toBe(false);
    expect(isPullRequestCommand("glaeda-gh pr view 1")).toBe(true);
    expect(isPullRequestCommand("gh-merge-green 123")).toBe(true);
  });
});
