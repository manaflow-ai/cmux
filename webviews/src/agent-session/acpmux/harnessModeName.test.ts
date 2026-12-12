// l10n-allow-file: harness mode names, as each harness names them.
// A mode's label is always its harness's own (2026-12-04: "the permission options must come only
// from whatever harness the composer was launched with"): never a cmux-level "Full access" for a
// Claude chat or for a mode cmux does not know.
import { expect, test } from "bun:test";
import { harnessModeName } from "./harnessModes";

test("a Claude profile's modes are named as Claude Code names them", () => {
  expect(harnessModeName("claude-sr2", "claude-sr2", "auto")).toBe("Auto");
  expect(harnessModeName("claude", "claude", "default")).toBe("Manual");
  expect(harnessModeName("claude", "claude", "bypassPermissions")).toBe("Bypass permissions");
});

test("Codex's own full-access mode keeps Codex's name", () => {
  expect(harnessModeName("codex", "codex", "agent-full-access")).toBe("Full access");
});

test("an unknown mode is never called Full access", () => {
  expect(harnessModeName("claude", "claude", "someNewMode")).toBe("someNewMode");
  expect(harnessModeName("gemini", "gemini", "yolo", [{ id: "yolo", name: "YOLO" }])).toBe("YOLO");
  expect(harnessModeName(undefined, undefined, "full-access")).toBe("full-access");
  expect(harnessModeName(undefined, undefined, "bypassPermissions")).toBe("Bypass permissions");
});
