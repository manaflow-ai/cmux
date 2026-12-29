import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Node", dom.window.Node);
  bind("Event", dom.window.Event);
  bind("CustomEvent", dom.window.CustomEvent);
  return { dom, saved };
}

describe("Wave 5O hot-path allocation & key-omission parity", () => {
  test("PromptHeads single-pass builder preserves dedupe, flags, replies, and key omission", async () => {
    const env = setupDom();
    try {
      const { PromptHeads, REPLY_HEAD_CHARS } = await importWithDom(
        () => import("../src/agent-session/acpmux/promptHeads"),
      );
      const longReply = "r".repeat(REPLY_HEAD_CHARS + 25);
      const heads = PromptHeads.of([
        { seq: 1, at: 100, text: "first", promptId: "p-1" },
        { seq: 2, at: 200, text: "second", promptId: "p-1", others: true, reply: longReply },
        { seq: 3, at: 300, text: "third" },
      ]);
      expect(heads.length).toBe(3);

      const h0 = PromptHeads.head(heads, 0);
      expect(h0).toEqual({ seq: 1, at: 100, text: "first", promptId: "p-1" });
      expect("others" in h0).toBe(false);
      expect("reply" in h0).toBe(false);

      const h1 = PromptHeads.head(heads, 1);
      expect(h1).toEqual({
        seq: 2,
        at: 200,
        text: "second",
        others: true,
        reply: "r".repeat(REPLY_HEAD_CHARS),
      });
      expect("promptId" in h1).toBe(false);

      const r2 = PromptHeads.row(heads, 2);
      expect(r2.id).toBe("user-3");
      expect("promptId" in r2).toBe(false);
      expect("untyped" in r2).toBe(false);

      const fromRows = PromptHeads.fromRows([
        { id: "user-10", version: 1, at: 1000, kind: "user", text: "typed" },
        { id: "user-11", version: 1, at: 1100, kind: "user", text: "auto", promptId: "p-11", untyped: true },
      ]);
      const f0 = PromptHeads.head(fromRows, 0);
      expect("promptId" in f0).toBe(false);
      expect("others" in f0).toBe(false);
      const f1 = PromptHeads.head(fromRows, 1);
      expect(f1).toEqual({ seq: 11, at: 1100, text: "auto", promptId: "p-11", others: true });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("queueModel single-pass queueAnswers, needsYouItem, and verdictParams preserve key omission", async () => {
    const env = setupDom();
    try {
      const { queueAnswers, needsYouItem, verdictParams } = await importWithDom(
        () => import("../src/agent-session/acpmux/queue/queueModel"),
      );
      const approvalItem = {
        id: "q-1",
        kind: "approval" as const,
        sessionId: "s-1",
        title: "Fix build",
        ask: "Run tests?",
        at: 500,
        impact: 1,
        score: 1,
        options: [
          { optionId: "deny-1", name: "Deny", kind: "reject_once" },
          { optionId: "allow-1", name: "Allow", kind: "allow_once" },
          { optionId: "allow-2", name: "Allow 2", kind: "allow_once" },
        ],
        impactReasons: [],
      };
      expect(queueAnswers(approvalItem)).toEqual([
        { id: "allow-1", label: "Allow", tone: "allow" },
        { id: "deny-1", label: "Deny", tone: "deny" },
      ]);

      const ny = needsYouItem(approvalItem);
      expect(ny.who).toEqual({ name: "Fix build", chief: false });
      expect("harness" in ny.who).toBe(false);
      expect("detail" in ny).toBe(false);
      expect("permissionId" in ny).toBe(false);
      expect("turnId" in ny).toBe(false);
      expect("question" in ny).toBe(false);

      const prItem = {
        id: "pr-1",
        kind: "pr" as const,
        sessionId: "s-2",
        prUrl: "https://github.com/org/repo/pull/1",
        title: "PR",
        ask: "Review",
        at: 600,
        impact: 1,
        score: 1,
        options: [],
        impactReasons: [],
      };
      const noComment = verdictParams(prItem, "accept", "   ");
      expect(noComment).toEqual({
        prUrl: "https://github.com/org/repo/pull/1",
        sessionId: "s-2",
        verdict: "accepted",
      });
      expect(noComment && "comment" in noComment).toBe(false);

      const withComment = verdictParams(prItem, "changes", "  needs tests  ");
      expect(withComment).toEqual({
        prUrl: "https://github.com/org/repo/pull/1",
        sessionId: "s-2",
        verdict: "changes",
        comment: "needs tests",
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("harnessRows builds rows with exact optional field omission", async () => {
    const env = setupDom();
    try {
      const { harnessRows } = await importWithDom(() => import("../src/agent-session/acpmux/harnesses/harnessRows"));
      const rows = harnessRows(
        {
          harnesses: [
            {
              id: "claude",
              acpmuxHarness: "claude",
              name: "Claude Code",
              brand: "claude",
              installed: true,
              pickable: true,
              models: [],
            },
            {
              id: "chief",
              acpmuxHarness: "chief",
              name: "Chief",
              brand: "chief",
              family: "chief",
              installed: true,
              pickable: true,
              models: [],
            },
          ],
          provisional: false,
        },
        [
          { id: "claude", name: "Claude Code", models: [] },
          { id: "chief", name: "Chief", models: [] },
        ],
        {
          claude: { id: "claude", auth: "signedIn", verdict: "ready" },
          chief: { id: "chief", auth: "signedIn", verdict: "ready" },
        },
      );
      const claude = rows.find((r) => r.harness === "claude");
      const chief = rows.find((r) => r.harness === "chief");
      expect(claude?.status).toBe("ready");
      expect(claude && "detail" in claude).toBe(false);
      expect(claude && "docsUrl" in claude).toBe(false);
      expect(chief?.status).toBe("ready");
      expect(chief?.needs).toEqual({ harness: "claude", name: "Claude Code" });
      expect(chief && "detail" in chief).toBe(false);
      expect(chief && "docsUrl" in chief).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
