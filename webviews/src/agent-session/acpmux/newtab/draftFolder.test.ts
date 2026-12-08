import { readFileSync } from "node:fs";
import { join } from "node:path";
import { expect, test } from "bun:test";
import type { AcpmuxSnapshot } from "../model";
import { shownCloudStartPick, withCloudStartPick, withDraftFolder, withSeededLocalPick } from "./draftFolder";

const page = { sessionId: undefined, summary: undefined } as unknown as AcpmuxSnapshot;

// cmux#45774: GPT-6.1 Sol picked on the New Tab page and sent to Cloud, then the chat view's model chip read Opus 5.5
// (the picker's default) while the start ran.
test("a Cloud start's agent and model show on the composer while it runs", () => {
  const shown = withCloudStartPick(page, { harness: "codex", model: "gpt-6.1-sol" });
  expect(shown.summary?.harness).toBe("codex");
  expect(shown.summary?.model).toBe("gpt-6.1-sol");
  expect(withCloudStartPick(page, { harness: "codex" }).summary?.model).toBeUndefined();
  expect(withCloudStartPick(page, undefined)).toBe(page);
});

// Review of #46874: a failed start's card stays for its Retry. Until the person picks again, the chip and the Retry
// keep the agent and model that start sent: a New Tab's Codex pick lives only in the start (the chat under it names
// no agent), so dropping it retried as the first installed agent. A pick made since replaces it.
test("a Cloud start's pick shows while it runs, and after it fails until the person picks again", () => {
  const pick = { harness: "codex", model: "gpt-6.1-sol", over: {} };
  const unchanged = { harness: undefined, model: undefined };
  expect(shownCloudStartPick(true, { state: "starting", pick }, unchanged)).toEqual(pick);
  expect(shownCloudStartPick(true, { state: "failed", pick }, unchanged)).toEqual(pick);
  expect(shownCloudStartPick(true, { state: "failed", pick }, { harness: "claude", model: "opus" })).toBeUndefined();
  const overChat = { ...pick, over: { harness: "claude", model: "opus" } };
  expect(shownCloudStartPick(true, { state: "failed", pick: overChat }, { harness: "claude", model: "opus" })).toEqual(
    overChat,
  );
  expect(
    shownCloudStartPick(true, { state: "failed", pick: overChat }, { harness: "claude", model: "sonnet" }),
  ).toBeUndefined();
  expect(shownCloudStartPick(false, { state: "starting", pick }, unchanged)).toBeUndefined();
  expect(shownCloudStartPick(true, undefined, unchanged)).toBeUndefined();
});

test("a repository picked for an empty chat's Cloud start shows on its folder chip", () => {
  const chat = {
    sessionId: "s1",
    summary: { sessionId: "s1", cwd: "/tmp/small", harness: "claude", model: "opus" },
  } as unknown as AcpmuxSnapshot;
  const shown = withDraftFolder(chat, "github:acme/widgets");
  // Only the folder changes: the chat, its agent and its model stay.
  expect(shown.summary).toEqual({ ...chat.summary!, cwd: "github:acme/widgets" });
  expect(shown.sessionId).toBe("s1");
  // A folder on this Mac never replaces the folder of a chat that has a session.
  expect(withDraftFolder(chat, "/tmp/other")).toBe(chat);
  // A page with no session names the picked folder, as before.
  expect(withDraftFolder(page, "/tmp/other").summary?.cwd).toBe("/tmp/other");
});

test("a seeded local pick shows inherited harness and model before a session starts", () => {
  const drafted = withDraftFolder(page, "/Users/me/src/app");
  const seeded = withSeededLocalPick(
    drafted,
    { harness: "codex", model: "gpt-6.2-sol", effort: "high" },
    { cloudPicked: false, autoPicked: false },
  );
  expect(seeded.summary?.cwd).toBe("/Users/me/src/app");
  expect(seeded.summary?.harness).toBe("codex");
  expect(seeded.summary?.model).toBe("gpt-6.2-sol");
  expect(seeded.summary?.pendingEffort).toBe("high");

  // Cloud/Auto picks, active switches, and started sessions are never overridden.
  expect(
    withSeededLocalPick(drafted, { harness: "codex" }, { cloudPicked: true, autoPicked: false }),
  ).toBe(drafted);
  expect(
    withSeededLocalPick(drafted, { harness: "codex" }, { cloudPicked: false, autoPicked: true }),
  ).toBe(drafted);
  const started = {
    sessionId: "s1",
    summary: { sessionId: "s1", harness: "claude", model: "opus" },
  } as unknown as AcpmuxSnapshot;
  expect(
    withSeededLocalPick(started, { harness: "codex" }, { cloudPicked: false, autoPicked: false }),
  ).toBe(started);
});

test("empty QuickSurface centers vertically while transcript/floating states stay bottom-aligned", () => {
  const css = readFileSync(join(import.meta.dir, "..", "styles.css"), "utf8");
  expect(css).toContain(
    ".acpmux-quick:not([data-has-transcript]):not([data-floating]){justify-content:center;justify-content:safe center}",
  );
});
