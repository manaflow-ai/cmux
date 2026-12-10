import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { HOOK_RUN, hookRunOf, hookRunPreview, hookRunTone, withHookRuns } from "./hookRun";

describe("hookRunOf", () => {
  test("reads acpmux's hook_run update", () => {
    expect(
      hookRunOf({
        sessionUpdate: "hook_run",
        event: "PreToolUse",
        matcher: "Bash",
        exitCode: 0,
        context: { text: "RFD 0002 decides" },
        stderr: { text: "" },
      }),
    ).toEqual({ event: "PreToolUse", matcher: "Bash", exitCode: 0, context: { text: "RFD 0002 decides" } });
  });

  test("keeps a cut text's whole size and drops a malformed one", () => {
    expect(hookRunOf({ event: "SessionStart", context: { text: "abc", fullBytes: 9000 }, output: "plain" })).toEqual({
      event: "SessionStart",
      context: { text: "abc", fullBytes: 9000 },
    });
    expect(hookRunOf({ matcher: "Bash" })).toBeUndefined();
    expect(hookRunOf(undefined)).toBeUndefined();
  });
});

test("a run's tone and preview say how it ended, then what it added", () => {
  expect(hookRunTone({ event: "Stop", failed: true, exitCode: 2 })).toBe("failed");
  expect(hookRunTone({ event: "PreToolUse", decision: "deny" })).toBe("decided");
  expect(hookRunTone({ event: "PreToolUse", decision: "allow", context: { text: "x" } })).toBe("context");
  expect(hookRunTone({ event: "PostToolUse", output: { text: "x" } })).toBe("plain");
  expect(hookRunPreview({ event: "PreToolUse", reason: { text: "\n  no rm\nmore" }, context: { text: "ctx" } })).toBe(
    "no rm",
  );
});

test("hook runs draw only where the level shows them", () => {
  const rows = [
    { id: "a", version: 1, at: 0, kind: "assistant" },
    { id: "h", version: 1, at: 1, kind: HOOK_RUN, hookRun: { event: "Stop" } },
  ] as AcpmuxRow[];
  expect(withHookRuns(rows, true)).toBe(rows);
  expect(withHookRuns(rows, false).map((row) => row.id)).toEqual(["a"]);
  const none = rows.slice(0, 1);
  expect(withHookRuns(none, false)).toBe(none);
});
