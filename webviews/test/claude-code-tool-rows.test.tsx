// l10n-allow-file: test fixtures (tool names, commands and paths), not shipped UI.
// Tool rows and the live line worded and laid out as Claude Code desktop draws them (Leo,
// 2026-11-03: "i feel like comparing claude code's to ours, we're not faithfully following how
// they're doing stuff" / "wrt tool calls and the lowest level thinking"). A finished call is one
// muted line, verb then tool ("Used repo: repo grep", "Ran git status", "Read App.tsx"); the live
// line is one line naming the current action ("Using repo: repo grep"), its verb in full ink and the
// rest muted, then the turn's elapsed time ("3m 2s"). The
// shimmer stays the line's only working mark ("we don't want the claude symbol ellipsis thing btw
// we just keep the shimmer ONLY").
import { tagWord } from "../src/agent-session/acpmux/conversation/tagWord";
import { afterEach, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { mcpCall, mcpLabel } from "../src/agent-session/acpmux/conversation/mcpCalls";
import { Thinking } from "../src/agent-session/acpmux/conversation/Thinking";
import { THINKING, turnView } from "../src/agent-session/acpmux/conversation/turns";
import { WorkingCountsContext, type WorkingCounts } from "../src/agent-session/acpmux/conversation/workingForModel";
import { translatorFor } from "../src/agent-session/acpmux/i18n";
import type { AcpmuxActivity, AcpmuxRow } from "../src/agent-session/acpmux/model";
import { toolLabel } from "../src/agent-session/acpmux/toolPaths";

type Tool = NonNullable<AcpmuxActivity["tool"]>;
const t = translatorFor("en");
const ran = (command: string) => t("tools.ranCommand", { command });

const grep = (status: Tool["status"]): Tool => ({
  id: "grep-1",
  title: "mcp__repo__repo_grep",
  kind: "other",
  status,
});

test("a finished MCP call reads Used <server>: <tool>", () => {
  // The earlier words are tool-row-words' `now` arm; `plain` (the default) says what the call did.
  globalThis.cmuxExperiments = { "tool-row-words": "now" };
  expect(toolLabel(grep("completed"), "", ran)).toBe("Used repo: repo grep");
  expect(mcpLabel(t, [mcpCall(grep("completed"))!], new Map())).toBe("Used repo: repo grep");
  globalThis.cmuxExperiments = undefined;
  expect(toolLabel(grep("completed"), "", ran)).toBe("Searched repo");
  expect(mcpLabel(t, [mcpCall(grep("completed"))!], new Map())).toBe("Searched repo");
});

test("a running MCP call reads Using <server>: <tool>", () => {
  expect(toolLabel(grep("in_progress"), "", ran)).toBe("Using repo: repo grep");
  expect(mcpLabel(t, [mcpCall(grep("in_progress"))!], new Map(), true)).toBe("Using repo: repo grep");
});

test("a finished command and a read read verb then subject", () => {
  const command: Tool = { id: "c1", title: "git status", kind: "execute", status: "completed", command: "git status" };
  expect(toolLabel(command, "", ran)).toBe("Checked git status");
  const unknown: Tool = {
    id: "c2",
    title: "task-fixture",
    kind: "execute",
    status: "completed",
    command: "task-fixture lint",
  };
  expect(toolLabel(unknown, "", ran)).toBe("Ran task-fixture lint");
  const read: Tool = {
    id: "r1",
    title: "Read App.tsx",
    kind: "read",
    status: "completed",
    locations: [{ path: "/work/app/src/App.tsx" }],
  };
  expect(toolLabel(read, "", ran, "/work/app/src")).toBe("Read App.tsx");
});

test("the live line names the MCP call in flight the way Claude Code does", () => {
  const user: AcpmuxRow = { id: "u1", version: 1, at: 0, kind: "user", text: "find it" };
  const activity: AcpmuxRow = {
    id: "a1",
    version: 1,
    at: 1,
    kind: "activity",
    // Two calls to one tool share a closed line, so the live line is what names the running one.
    items: [
      { kind: "tool", text: "mcp__repo__repo_grep", tool: grep("completed") },
      { kind: "tool", text: "mcp__repo__repo_grep", tool: { ...grep("in_progress"), id: "grep-2" } },
    ],
  };
  const live = turnView([user, activity], new Set(), { working: true }).find((row) => row.kind === THINKING);
  expect(live?.doing).toBe("Using repo: repo grep");
});

const START = Date.UTC(2026, 10, 3, 6, 0, 0);
const counts: WorkingCounts = {
  tokens: 47_400,
  split: { output: 47_400, input: 9_000, cacheRead: 2_650_000, cacheWrite: 41_000 },
};
const liveLine = (props: Parameters<typeof Thinking>[0]) =>
  renderToStaticMarkup(
    <WorkingCountsContext.Provider value={counts}>
      <Thinking since={START} now={() => START + 182_000} {...props} />
    </WorkingCountsContext.Provider>,
  );
/// What a reader sees: the base words and elapsed time, never the shimmer's lit copy.
const shown = (html: string) =>
  html
    .replace(/<span class="cv-shimmer__band"[\s\S]*?<\/span><\/span>/g, "")
    .replace(/<span class="cv-worked__lead">([^<]*)<\/span>/g, "$1")
    .replace(/<[^>]+>/g, " ")
    .replace(/\s+/g, " ")
    .trim();

afterEach(() => {
  delete globalThis.cmuxExperiments;
});

test("the live line is one line: the action and time, without token amounts", () => {
  const html = liveLine({ doing: "Using repo: repo grep" });
  expect(html.match(/class="cv-worked( |")/g)).toHaveLength(1);
  expect(shown(html)).toBe("Using repo: repo grep 3m 2s");
  expect(html).not.toContain("cv-worked__tokens");
  expect(html).not.toContain("cv-worked__sep");
  expect(html).not.toContain('title="Output');
  expect(html).not.toContain("↑");
});

test("the live line's action is in full ink and the rest of its words muted", () => {
  expect(liveLine({ doing: "Using repo: repo grep" })).toContain(
    '<span class="cv-shimmer__base"><span class="cv-worked__lead">Using repo</span>: repo grep</span>',
  );
  expect(liveLine({ doing: "git status", doingShell: true })).toContain(
    '<span class="cv-shimmer__base"><span class="cv-worked__lead">git</span> status</span>',
  );
  expect(liveLine({ sendTo: "coord", doing: "acpmux send coord hi", doingShell: true })).toContain(
    '<span class="cv-shimmer__base"><span class="cv-worked__lead">Sending</span> message to coord</span>',
  );
});

test("the live line draws no mark of its own: the shimmer is its only working sign", () => {
  const html = liveLine({ doing: "Using repo: repo grep" });
  expect(html).toContain("cv-shimmer__band");
  expect(html).not.toContain("cv-spinner");
  expect(html).not.toContain("cv-tool__icon");
});

test("the legacy split arm cannot restore live token amounts", () => {
  globalThis.cmuxExperiments = { "live-line-tokens": "split" };
  expect(shown(liveLine({ doing: "Using repo: repo grep" }))).toBe("Using repo: repo grep 3m 2s");
});

// A verb says what a command did (commandActions.ts), so a merge a hook blocked never reads "Merged
// PR #101". Its label names the attempt, and the status word explains the failure.
test("a hook-blocked merge row draws no success verb and keeps its failure", async () => {
  const { CommandRow } = await import("../src/agent-session/acpmux/conversation/CommandRow");
  const tool: Tool = {
    id: "blocked-merge",
    title: "Bash",
    kind: "execute",
    status: "failed",
    command: "gh pr merge 101 --squash --match-head-commit 0123456789abcdef",
    output: "PreToolUse:Bash hook error: Blocked: the fixture guard needs a passing review first.",
  };
  const html = renderToStaticMarkup(<CommandRow item={{ kind: "tool", text: "Bash", tool }} />);
  expect(html).not.toContain("Merged");
  expect(html).toContain(t("commandRules.merging", { target: "#101" }));
  expect(html).not.toContain("gh pr merge 101");
  expect(html).toContain(tagWord(t("tools.blockedByHook")));
  const rejected = renderToStaticMarkup(
    <CommandRow
      item={{
        kind: "tool",
        text: "Bash",
        tool: { ...tool, id: "rejected-push", command: "git push origin main", output: "Exit code 1\n! [rejected]" },
      }}
    />,
  );
  expect(rejected).not.toContain("Pushed");
  expect(rejected).toContain(t("commandRules.pushingBranch", { branch: "main" }));
  expect(rejected).not.toContain("git push origin main");
  expect(rejected).toContain("Exit 1");
});
