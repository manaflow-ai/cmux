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

describe("runtime perf wave 5T hot-path key omission & parity", () => {
  test("reviewTarget, scheduledStatus, and diffSessionRequest preserve optional key omission", async () => {
    const env = setupDom();
    try {
      const [{ reviewTarget }, { scheduledStatus }, { diffSessionRequest, HIDE_WHITESPACE_CAPABILITY }] =
        await Promise.all([
          importWithDom(() => import("../src/comments/bridge")),
          importWithDom(() => import("../src/agent-session/acpmux/session-info/scheduled")),
          importWithDom(() => import("../src/diff-viewer/session")),
        ]);

      const bareReview = reviewTarget({
        url: "https://github.com/manaflow-ai/cmux/pull/42",
        repo: "manaflow-ai/cmux",
        number: 42,
        head: "feat-branch",
      });
      expect(bareReview).toEqual({
        url: "https://github.com/manaflow-ai/cmux/pull/42",
        repo: "manaflow-ai/cmux",
        number: 42,
        head: "feat-branch",
      });
      expect("title" in bareReview!).toBe(false);
      expect("base" in bareReview!).toBe(false);

      const fullReview = reviewTarget({
        url: "https://github.com/manaflow-ai/cmux/pull/42",
        repo: "manaflow-ai/cmux",
        number: 42,
        head: "feat-branch",
        title: "Fix hot path",
        base: "feat-cmux-next",
      });
      expect(fullReview?.title).toBe("Fix hot path");
      expect(fullReview?.base).toBe("feat-cmux-next");

      const failedNoStart = scheduledStatus({ id: "w1", kind: "wakeup", text: "ping", failed: true }, 1000);
      expect(failedNoStart).toEqual({ state: "failed" });
      expect("endedAt" in failedNoStart).toBe(false);

      const failedWithStart = scheduledStatus(
        { id: "w2", kind: "wakeup", text: "ping", failed: true, startedAt: 500 },
        1000,
      );
      expect(failedWithStart).toEqual({ state: "failed", endedAt: 500 });

      const scheduledNoDue = scheduledStatus({ id: "w3", kind: "wakeup", text: "ping" }, 1000);
      expect(scheduledNoDue).toEqual({ state: "scheduled" });
      expect("dueAt" in scheduledNoDue).toBe(false);

      const scheduledWithDue = scheduledStatus({ id: "w4", kind: "wakeup", text: "ping", dueAt: 2500 }, 1000);
      expect(scheduledWithDue).toEqual({ state: "scheduled", dueAt: 2500 });

      const payload = {
        capabilityToken: "tok",
        sessionCapabilities: [HIDE_WHITESPACE_CAPABILITY],
        sessionSource: { kind: "unstaged", repoRoot: "/tmp/repo" },
      };
      const fakeTransport = { request: async () => ({ type: "sessionOpen" as const, value: {} }) } as never;
      const reqPlain = diffSessionRequest(payload, fakeTransport, undefined, false);
      expect(reqPlain).not.toBeNull();
      expect("ignoreWhitespace" in reqPlain!).toBe(false);

      const reqIgnoreWs = diffSessionRequest(payload, fakeTransport, undefined, true);
      expect(reqIgnoreWs?.ignoreWhitespace).toBe(true);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("withoutFileNotes and browserPickRows preserve key omission and output parity", async () => {
    const env = setupDom();
    try {
      const [{ withoutFileNotes }, { browserPickRows, BROWSER_PICK_HEADER }] = await Promise.all([
        importWithDom(() => import("../src/agent-session/acpmux/conversation/userBubbleModel")),
        importWithDom(() => import("../src/agent-session/acpmux/composer/browserPickModel")),
      ]);

      const noteText =
        "hello\n\nAttached file: /tmp/foo.ts (text/plain, 42 bytes). Read the linked file with your tools.";
      const stripped = withoutFileNotes({ text: noteText });
      expect(stripped.text).toBe("hello");
      expect("inlineParts" in stripped).toBe(false);

      const partOnly = withoutFileNotes({
        inlineParts: [{ kind: "text" as const, text: noteText }],
      });
      expect("text" in partOnly).toBe(false);
      expect(partOnly.inlineParts).toEqual([{ kind: "text", text: "hello" }]);

      const t = ((key: string, params?: Record<string, string>) =>
        params ? `${key}:${JSON.stringify(params)}` : key) as never;
      const noNumber = browserPickRows(t, "card.txt", `${BROWSER_PICK_HEADER}\nElement: <button>\nComment: Submit`);
      expect("number" in noNumber).toBe(false);
      expect(noNumber.title).toEqual([{ part: "comment", text: "Submit" }]);

      const withNumber = browserPickRows(
        t,
        "card.txt",
        `${BROWSER_PICK_HEADER}\nPick: 3\nElement: <button>\nText: Save`,
      );
      expect(withNumber.number).toBe(3);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
