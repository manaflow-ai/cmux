// l10n-allow-file: unit test fixtures and reference equivalence checks.
// Equivalence, edge-case, cache-invalidation, and fuzz tests for the Wave 18A tool-card
// classifiers (forumShellCalls, forumCalls, subsessionCalls, agentCalls), fileResults, and
// toolGroups hot paths.
import { describe, expect, test } from "bun:test";
import type { AcpmuxActivity } from "../model";
import { HARNESS_CALLS } from "../toolNamesFixture";
import { agentCall, splitReport } from "./agentCalls";
import { fileCard, readPeek, searchResult, type ReadPeek, type SearchFile, type SearchResult } from "./fileResults";
import { forumCall } from "./forumCalls";
import { forumCommand, forumShellCall } from "./forumShellCalls";
import { mcpCall } from "./mcpCalls";
import { subsessionCall } from "./subsessionCalls";
import { fileName, toolGroups } from "./toolGroups";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

// ---- Reference regex implementations for fuzz equivalence ----

const REF_NUMBERED = /^\s*(\d+)→(.*)$/;
const REF_TAB_NUMBERED = /^\s*(\d+)\t(.*)$/;

function refReadPeek(path: string, text: string, from = 1, tabs = true): ReadPeek | undefined {
  const trimmed = text.replace(/\n+$/, "");
  const lines = trimmed.split("\n");
  let counted = 0;
  let startNum = -1;
  let allConsecutive = true;
  const codeLines: string[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    let m = REF_NUMBERED.exec(line);
    if (!m && tabs) m = REF_TAB_NUMBERED.exec(line);
    if (m) {
      counted += 1;
      const num = Number(m[1]);
      if (allConsecutive) {
        if (i === 0) startNum = num;
        else if (num !== startNum + i) allConsecutive = false;
        if (allConsecutive) codeLines.push(m[2]!);
      }
    } else {
      allConsecutive = false;
    }
  }
  if (allConsecutive && counted === lines.length && lines.length > 0) {
    return { path, start: startNum, end: startNum + lines.length - 1, code: codeLines.join("\n") };
  }
  if (counted > 0 && counted >= lines.length - 1) return undefined;
  return { path, start: from, end: from + lines.length - 1, code: trimmed };
}

const REF_FOUND_FILES = /^Found \d+ files?\b/;
const REF_FOUND_TOTAL = /^Found \d+ total occurrences?\b/;
const REF_NONE = /^No (?:files|matches) found\b/;
const REF_TRUNCATED = /^\(Results are truncated\b/;
const REF_LINE_MATCH = /^(.+?):(\d+):(.*)$/;
const REF_COUNT = /^(.+?):(\d+)$/;
const REF_HEADING_MATCH = /^(\d+)[:-](.*)$/;
const REF_NAME = /^[\w.-]+$/;
const REF_TEXT_MATCH = /^([^:\s]+\.[A-Za-z0-9]{1,12}):(.*)$/;

function refIsPath(text: string): boolean {
  if (!text || /\s/.test(text) || /^\d+$/.test(text)) return false;
  return text.includes("/") || /^[^\s/]+\.[A-Za-z0-9]{1,12}$/.test(text);
}

function refResolve(path: string, cwdBase: string | undefined): string {
  if (path.startsWith("/") || path.startsWith("~") || cwdBase === undefined) return path;
  return `${cwdBase}/${path.replace(/^\.\//, "")}`;
}

function refSharedFolder(files: readonly SearchFile[]): string {
  if (!files.length) return "";
  let prefix = files[0]!.path;
  for (let i = 1; i < files.length; i += 1) {
    const p = files[i]!.path;
    let j = 0;
    while (j < prefix.length && j < p.length && prefix[j] === p[j]) j += 1;
    prefix = prefix.slice(0, j);
  }
  const slash = prefix.lastIndexOf("/");
  return slash >= 0 ? prefix.slice(0, slash + 1) : "";
}

function refSearchResult(text: string, cwd?: string, filesOnly = false): SearchResult | undefined {
  const files = new Map<string, SearchFile>();
  let truncated = false;
  let heading: SearchFile | undefined;
  const cwdBase = cwd?.replace(/\/+$/, "");
  const file = (path: string) => {
    let entry = files.get(path);
    if (!entry) files.set(path, (entry = { path, shown: path, open: refResolve(path, cwdBase), matches: [] }));
    return entry;
  };
  for (const raw of text.split("\n")) {
    const line = raw.replace(/\s+$/, "");
    if (!line) {
      heading = undefined;
      continue;
    }
    if (line === "--" || REF_FOUND_FILES.test(line) || REF_FOUND_TOTAL.test(line) || REF_NONE.test(line)) continue;
    if (REF_TRUNCATED.test(line)) {
      truncated = true;
      continue;
    }
    let m: RegExpExecArray | null;
    if ((m = REF_LINE_MATCH.exec(line)) && refIsPath(m[1]!)) {
      file(m[1]!).matches.push({ line: Number(m[2]), text: m[3]!.trim() });
    } else if ((m = REF_COUNT.exec(line)) && refIsPath(m[1]!)) {
      file(m[1]!).count = Number(m[2]);
    } else if (heading && (m = REF_HEADING_MATCH.exec(line))) {
      if (line[m[1]!.length] === ":") heading.matches.push({ line: Number(m[1]), text: m[2]!.trim() });
    } else if ((m = REF_TEXT_MATCH.exec(line))) {
      file(m[1]!).matches.push({ text: m[2]!.trim() });
    } else if (refIsPath(line) || (filesOnly && REF_NAME.test(line))) {
      heading = file(line);
    } else {
      return undefined;
    }
  }
  if (!files.size) return undefined;
  const list = [...files.values()];
  const shared = refSharedFolder(list);
  let matches = 0;
  for (const entry of list) {
    entry.shown = shared ? entry.path.slice(shared.length) : entry.path;
    matches += entry.count ?? entry.matches.length;
  }
  return { files: list, matches, truncated };
}

function refSplitReport(output: string) {
  const usage: { durationMs?: number; toolUses?: number; tokens?: number } = {};
  let body = output;
  const block = /<usage>([\s\S]*?)<\/usage>/u.exec(output);
  if (block) {
    const inner = block[1]!;
    const d = /\bduration_ms:\s*(\d+)/u.exec(inner)?.[1];
    const u = /\btool_uses:\s*(\d+)/u.exec(inner)?.[1];
    const t = /\btotal_tokens:\s*(\d+)/u.exec(inner)?.[1];
    if (d !== undefined) usage.durationMs = Number(d);
    if (u !== undefined) usage.toolUses = Number(u);
    if (t !== undefined) usage.tokens = Number(t);
  }
  body = output.replace(/<usage>[\s\S]*?<\/usage>\s*$/u, "");
  const lines = body.split("\n");
  while (lines.length > 0) {
    const last = lines[lines.length - 1]!;
    if (last.trim() && !/^\s*(?:agentId|worktreePath|worktreeBranch):\s/u.test(last)) break;
    lines.pop();
  }
  const report = lines.join("\n").trim();
  return { ...(report ? { report } : {}), usage };
}

// ---- Tests ----

describe("forumShellCalls soundness, edge cases, and cache invalidation", () => {
  test("soundness: quoted and escaped executable spellings still parse identically", () => {
    expect(forumCommand(`'agent-forum' search cache`)).toEqual({ action: "search", json: false, query: "cache" });
    expect(forumCommand(`ag'en't-forum search cache`)).toEqual({ action: "search", json: false, query: "cache" });
    expect(forumCommand(`agent\\-forum search cache`)).toEqual({ action: "search", json: false, query: "cache" });
    expect(forumCommand(`"agent-forum" show #42`)).toEqual({
      action: "show",
      json: false,
      thread: { number: 42, mark: undefined },
    });
    expect(
      forumCommand(`cd "dir && 1" && FOO="a b" timeout 30s /usr/bin/python3 /opt/agent_forum.py list --kind finding`),
    ).toEqual({
      action: "list",
      json: false,
      query: "finding",
    });
    expect(forumCommand(`  \n  agent-forum search hello  `)).toEqual({ action: "search", json: false, query: "hello" });
  });

  test("soundness: non-forum commands with quotes, heredocs mentioning agent-forum, or bad timeout reject", () => {
    expect(forumCommand(`cat <<'EOF'\nagent-forum search cache\nEOF`)).toBeUndefined();
    expect(forumCommand(`python3 -c 'print("agent-forum search cache")'`)).toBeUndefined();
    expect(forumCommand(`cd /repo && rg "agent-forum" webviews/src`)).toBeUndefined();
    expect(forumCommand(`timeout agent-forum search cache`)).toBeUndefined();
    expect(forumCommand(`cd /repo`)).toBeUndefined();
    expect(forumCommand(`cd /repo | agent-forum search cache`)).toBeUndefined();
    expect(forumCommand(`agent-forum post "x" --body - <<'EOF'\nhello\nEOF\nextra`)).toBeUndefined();
    expect(forumCommand(`echo a\nagent-forum search x`)).toBeUndefined();
  });

  test("heredoc empty body, show comments before header, and line count boundary edge cases", () => {
    expect(forumCommand(`agent-forum post "Title" --body - <<'EOF'\nEOF`)).toEqual({
      action: "post",
      json: false,
      thread: { title: "Title", kind: undefined },
      body: undefined,
    });
    const showWithPreComment: Tool = {
      id: "fs-edge-1",
      title: "Run",
      kind: "execute",
      status: "completed",
      command: "agent-forum show #10",
      output: [
        "--- pre 2026-12-01",
        "#10 [finding, open] Title here  (2026-12-20)",
        "  https://github.com/o/r/issues/10  by alice",
        "",
        "Body line 1",
        "Body line 2",
        "Body line 3",
        "Body line 4 ignored",
        "--- bob 2026-12-21",
        "Comment body",
      ].join("\n"),
      exitCode: 0,
    };
    const parsed = forumShellCall(showWithPreComment)!;
    expect(parsed.thread?.comments).toBe(2);
    expect(parsed.body).toBe("Body line 1\nBody line 2\nBody line 3");
    expect(parsed.thread?.url).toBe("https://github.com/o/r/issues/10");

    // Partial count boundary: `head -2` with 2 lines + trailing newline => partial=true; 1 line + trailing newline => undefined
    const oneLine = forumShellCall({
      id: "fs-edge-2",
      title: "Run",
      kind: "execute",
      status: "completed",
      command: "agent-forum search x | head -2",
      output: "#1 [finding, open] Only one  (2026-12-20)\n",
      exitCode: 0,
    })!;
    expect(oneLine.partial).toBeUndefined();
    const twoLines = forumShellCall({
      id: "fs-edge-3",
      title: "Run",
      kind: "execute",
      status: "completed",
      command: "agent-forum search x | head -2",
      output: "#1 [finding, open] One  (2026-12-20)\n#2 [finding, open] Two  (2026-12-20)\n",
      exitCode: 0,
    })!;
    expect(twoLines.partial).toBe(true);
  });

  test("WeakMap cache returns identical result and invalidates when tool fields mutate", () => {
    const t: Tool = {
      id: "fs-cache",
      title: "Run",
      kind: "execute",
      status: "in_progress",
      command: "agent-forum search cache",
    };
    const a = forumShellCall(t);
    const b = forumShellCall(t);
    expect(a).toBe(b);
    expect(a?.status).toBe("running");

    t.status = "completed";
    t.output = "#5 [finding, open] Cache hit  (2026-12-20)\n";
    t.exitCode = 0;
    const c = forumShellCall(t);
    expect(c).not.toBe(a);
    expect(c?.status).toBe("done");
    expect(c?.hits).toHaveLength(1);
  });
});

describe("forumCalls, subsessionCalls, and agentCalls edge cases & cache invalidation", () => {
  test("forumCall handles mixed-case servers, dotted titles with whitespace, plain-text outputs, and cache invalidation", () => {
    const dotted: Tool = {
      id: "fc-1",
      title: "  CMUX_FORUM:post  ",
      kind: "other",
      status: "in_progress",
      inputSummary: JSON.stringify({ title: "Hello", space: "fleet", body: "World" }),
    };
    const first = forumCall(dotted, undefined);
    expect(first).toMatchObject({ tool: "post", status: "running", body: "World", thread: { title: "Hello" } });
    expect(forumCall(dotted, undefined)).toBe(first);

    dotted.status = "failed";
    dotted.output = "Not configured on this host\nMore detail";
    const second = forumCall(dotted, undefined);
    expect(second).not.toBe(first);
    expect(second).toMatchObject({ status: "failed", error: "Not configured on this host" });

    const mcpTool: Tool = {
      id: "fc-2",
      title: "mcp__CMUX-FORUM__search",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ query: "q" }),
      output: "plain text not json",
    };
    expect(forumCall(mcpTool, mcpCall(mcpTool))).toBeUndefined();
  });

  test("subsessionCall handles plain-text outputs without throwing, invalid rows, and cache invalidation", () => {
    const t: Tool = {
      id: "ss-1",
      title: "mcp__cmux_subsessions__send_message",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ sessionId: "s-1", text: "hi" }),
      output: "Delivered into its running turn: it reads it at its next tool step.",
    };
    const named = mcpCall(t);
    const a = subsessionCall(t, named);
    expect(a).toEqual({
      tool: "send",
      running: false,
      sessionId: "s-1",
      text: "hi",
      delivery: { kind: "next_step" },
    });
    expect(subsessionCall(t, named)).toBe(a);

    t.output = "Queued behind its running turn (position 4, 4 queued): later.";
    const b = subsessionCall(t, named);
    expect(b).not.toBe(a);
    expect(b).toMatchObject({ delivery: { kind: "queued", position: 4 } });

    // Invalid row inside wait_for_sessions must fail whole call -> undefined
    const badWait: Tool = {
      id: "ss-2",
      title: "mcp__cmux__subsessions_wait_for_sessions",
      kind: "other",
      status: "completed",
      inputSummary: "{}",
      output: `Still running after 30 s\n${JSON.stringify({ sessions: [{ sessionId: "s-1", state: "unknown_state" }] })}`,
    };
    expect(subsessionCall(badWait)).toBeUndefined();
  });

  test("splitReport matches regex reference on edge cases and agentCall invalidates cache", () => {
    const samples = [
      "",
      "Simple report.",
      "Body\nagentId: a1\nworktreePath: /tmp/w\nworktreeBranch: b1\n<usage>total_tokens: 100\ntool_uses: 2\nduration_ms: 500</usage>  \n",
      "First <usage>tool_uses: 1</usage> middle <usage>tool_uses: 9</usage>   ",
      "Keep <usage>tool_uses: 3</usage> because text follows",
      "Unclosed <usage>tool_uses: 5",
      "agentId:in-body-no-space\nworktreePath:\nagentId: real-trailer\n",
      "Report line\n\u00a0agentId:\u00a0unicode-ws\n",
    ];
    for (const sample of samples) {
      expect(splitReport(sample)).toEqual(refSplitReport(sample));
    }

    const t: Tool = {
      id: "ag-cache",
      title: "Agent: Check",
      kind: "think",
      status: "in_progress",
      inputSummary: JSON.stringify({ prompt: "Do check", subagent_type: "Explore" }),
    };
    const r1 = agentCall(t);
    expect(agentCall(t)).toBe(r1);
    expect(r1?.running).toBe(true);
    t.status = "completed";
    t.output = "All good.\nagentId: abc\n<usage>tool_uses: 3</usage>";
    const r2 = agentCall(t);
    expect(r2).not.toBe(r1);
    expect(r2).toMatchObject({ running: false, report: "All good.", toolUses: 3 });
  });
});

describe("fileResults fuzz equivalence and cache invalidation", () => {
  test("readPeek matches reference across 120 synthetic & edge-case inputs", () => {
    const cases: Array<{ text: string; from: number; tabs: boolean }> = [
      { text: "1→a\n2→b\n", from: 1, tabs: true },
      { text: "  10→x\n  11→\n  12→y\n\n", from: 1, tabs: true },
      { text: "1\ta\n2\tb", from: 1, tabs: true },
      { text: "1\ta\n2\tb", from: 1, tabs: false },
      { text: "1\t2→foo\n2\tbar", from: 1, tabs: false },
      { text: "1\t2→foo\n2\tbar", from: 1, tabs: true },
      { text: "\u00a01→nbsp\n\u00a02→nbsp2", from: 1, tabs: true },
      { text: "9007199254740999→big\n9007199254741000→big2", from: 1, tabs: true },
      { text: "3→c\n1→a\n2→b", from: 5, tabs: true },
      { text: "1→a\nplain\n3→c", from: 5, tabs: true },
      { text: "plain1\nplain2\n", from: 10, tabs: true },
    ];
    let seed = 42;
    const next = () => {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      return seed;
    };
    for (let i = 0; i < 110; i += 1) {
      const mode = next() % 5;
      const lines: string[] = [];
      const n = 1 + (next() % 12);
      const base = 1 + (next() % 200);
      for (let j = 0; j < n; j += 1) {
        const pad = " ".repeat(next() % 4);
        if (mode === 0) lines.push(`${pad}${base + j}→code line ${j}: a→b\tc`);
        else if (mode === 1) lines.push(`${pad}${base + j}\tcode line ${j}`);
        else if (mode === 2) lines.push(`${pad}${base + j + (j === 2 ? 3 : 0)}→gap ${j}`);
        else if (mode === 3) lines.push(j % 2 === 0 ? `${base + j}→mix` : `plain ${j}`);
        else lines.push(`plain text ${j} with \t tab`);
      }
      cases.push({
        text: lines.join("\n") + "\n".repeat(next() % 3),
        from: 1 + (next() % 50),
        tabs: (next() & 1) === 1,
      });
    }
    for (const c of cases) {
      expect(readPeek("/repo/test.ts", c.text, c.from, c.tabs)).toEqual(
        refReadPeek("/repo/test.ts", c.text, c.from, c.tabs),
      );
    }
  });

  test("searchResult matches reference across edge cases and 100 synthetic inputs", () => {
    const cases: Array<{ text: string; cwd?: string; filesOnly: boolean }> = [
      { text: "src/a.ts:12:  const x = 1;  \nsrc/b.ts:3:y", cwd: "/repo/", filesOnly: false },
      { text: "dir/a:b.ts:12:match with colon\ndir/a:b.ts:99", cwd: "/repo", filesOnly: false },
      { text: "nonpath:12:34:nope", cwd: "/repo", filesOnly: false },
      {
        text: "src/a.ts\n12:match\n13-context without colon\n14-context: with colon\n",
        cwd: "/repo",
        filesOnly: false,
      },
      { text: "sub/file.ts:text without line number\nfoo.rs:bar", cwd: "/repo", filesOnly: false },
      { text: "Found 2 files\nLICENSE\nMakefile\nsrc/index.ts", cwd: "/repo", filesOnly: true },
      { text: "Found 2 files\nLICENSE", cwd: "/repo", filesOnly: false },
      { text: "(Results are truncated)\n/a/b.ts:5\n--\nNo matches found", cwd: undefined, filesOnly: false },
      { text: "src/a.ts:1:\u00a0hello\u00a0", cwd: "/repo", filesOnly: false },
      { text: "12345:12:all digits path rejected", cwd: "/repo", filesOnly: false },
      { text: "a/b.ts:12:ok\nthis is prose not a path", cwd: "/repo", filesOnly: false },
    ];
    let seed = 1337;
    const next = () => {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      return seed;
    };
    const pool = [
      "/w/src/a.ts:10:const a = 1;",
      "/w/src/b.ts:20:  export default b;  ",
      "/w/src/c:d.ts:5:colon in path",
      "/w/src/a.ts:7",
      "/w/src/heading.ts",
      "14:heading match",
      "15-heading context line",
      "16-heading context: with colon",
      "nested/foo.py:no line number",
      "LICENSE",
      "Found 3 files",
      "(Results are truncated)",
      "--",
      "",
      "prose line that fails",
    ];
    for (let i = 0; i < 100; i += 1) {
      const lines: string[] = [];
      const n = 1 + (next() % 10);
      for (let j = 0; j < n; j += 1) lines.push(pool[next() % pool.length]!);
      cases.push({
        text: lines.join("\n"),
        cwd: next() % 2 === 0 ? "/repo/" : undefined,
        filesOnly: (next() & 1) === 1,
      });
    }
    for (const c of cases) {
      expect(searchResult(c.text, c.cwd, c.filesOnly)).toEqual(refSearchResult(c.text, c.cwd, c.filesOnly));
    }
  });

  test("fileCard caches by tool snapshot and invalidates on text/cwd/status changes", () => {
    const t: Tool = { ...HARNESS_CALLS.claude.read };
    const text1 = "1→const a = 1;\n2→const b = 2;";
    const c1 = fileCard(t, text1, "/repo");
    expect(fileCard(t, text1, "/repo")).toBe(c1);
    const c2 = fileCard(t, "1→const c = 3;", "/repo");
    expect(c2).not.toBe(c1);
    expect(c2?.kind === "read" && c2.read.code).toBe("const c = 3;");
  });
});

describe("toolGroups and fileName hot-path invariants", () => {
  test("fileName matches split/filter/pop semantics on edge paths", () => {
    for (const p of ["", "/", "///", "a.ts", "/a.ts", "a/b/c.ts", "/a/b/c.ts/", "a//b///", "/"]) {
      expect(fileName(p)).toBe(p.split("/").filter(Boolean).pop() ?? p);
    }
  });

  test("toolGroups groups mixed forum/subsession/agent/shell calls with message-file ordering", () => {
    const writeMsg: AcpmuxActivity = {
      kind: "tool",
      text: "Write",
      tool: {
        id: "w1",
        title: "Write",
        kind: "edit",
        status: "completed",
        startedAt: 10,
        endedAt: 20,
        diffs: [{ path: "/tmp/msg.txt", newText: "Hello peer" }],
      },
    };
    const sendCmd: AcpmuxActivity = {
      kind: "tool",
      text: "Run",
      tool: {
        id: "s1",
        title: "Run",
        kind: "execute",
        status: "completed",
        startedAt: 25,
        endedAt: 30,
        command: "acpmux send peer - < /tmp/msg.txt",
        output: "sent",
        exitCode: 0,
      },
    };
    const forumCmd: AcpmuxActivity = {
      kind: "tool",
      text: "Run",
      tool: {
        id: "f1",
        title: "Run",
        kind: "execute",
        status: "completed",
        startedAt: 35,
        endedAt: 40,
        command: "agent-forum search cache",
        output: "#1 [finding, open] Cache  (2026-12-20)\n",
        exitCode: 0,
      },
    };
    const groups = toolGroups([writeMsg, sendCmd, forumCmd], "card");
    expect(groups.map((g) => g.type)).toEqual(["group", "send", "forum"]);
    expect(groups[1]?.type === "send" && groups[1].send.text).toBe("Hello peer");
  });
});
