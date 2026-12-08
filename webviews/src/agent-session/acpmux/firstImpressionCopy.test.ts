// The composer's first-impression copy (cmux chat-first-impressions): the mode menu badges where a chat
// starts, full access has one cmux name with the harness's own in the subtitle, and the All Chats
// search tooltip never names a stale hard-coded date.
import { expect, test } from "bun:test";
import { fullAccessDetail } from "./ComposerPickers";
import { cmuxModeName, harnessModeMenu, shownModes } from "./harnessModes";
import { translatorFor } from "./i18n";
import { searchExampleDate } from "./newtab/AllChatsList";

test("Claude Code's mode menu badges the mode a chat starts in, not Auto", () => {
  const reported = ["auto", "default", "acceptEdits", "plan", "bypassPermissions"].map((id) => ({ id, name: id }));
  const menu = harnessModeMenu(
    "claude",
    "claude",
    reported.map((mode) => mode.id),
  );
  const badged = shownModes(menu, reported).filter((mode) => mode.starts);
  expect(badged.map((mode) => mode.id)).toEqual(["bypassPermissions"]);
  const codex = ["agent", "auto-review", "agent-full-access"].map((id) => ({ id, name: id }));
  const codexMenu = harnessModeMenu(
    "codex",
    "codex",
    codex.map((mode) => mode.id),
  );
  expect(
    shownModes(codexMenu, codex)
      .filter((mode) => mode.starts)
      .map((mode) => mode.id),
  ).toEqual(["agent-full-access"]);
});

test("full access reads one cmux name; the row keeps the harness's own name in its subtitle", () => {
  const t = translatorFor("en");
  expect(t("picker.fullAccess")).toBe("Full access");
  expect(t("picker.modeDefault")).toBe("Default");
  // The approve-all chip names a mode that asks, so it is not called full access too.
  expect(t("picker.approvesAll")).not.toBe(t("picker.fullAccess"));
  expect(fullAccessDetail("Bypass permissions", "Full access", "Accepts all permissions")).toBe(
    "Bypass permissions · Accepts all permissions",
  );
  expect(fullAccessDetail("Full access", "Full access", "Unrestricted access")).toBe("Unrestricted access");
});

test("the composer says agent, Sign in, Effort and Fast", () => {
  const t = translatorFor("en");
  expect(t("composer.addHarness")).toBe("Add agent");
  expect(t("harnesses.title")).toBe("Agents");
  expect(t("harness.logIn")).toBe("Sign in");
  expect(t("harnesses.signedOut")).toBe("Not signed in");
  expect(t("picker.effort")).toBe("Effort");
  expect(t("picker.chipFast")).toBe("Fast");
});

test("the search tooltip's example date follows the clock", () => {
  expect(searchExampleDate(Date.UTC(2027, 2, 15, 12))).toBe("2027-02-01");
  expect(searchExampleDate(Date.UTC(2027, 0, 15, 12))).toBe("2026-12-01");
});

test("notices call every agent's approval-skipping mode Full access and keep other modes' own names", () => {
  expect(cmuxModeName("claude", "claude", "bypassPermissions", "Full access")).toBe("Full access");
  expect(cmuxModeName("codex", "codex", "agent-full-access", "Full access")).toBe("Full access");
  expect(cmuxModeName("claude", "claude", "acceptEdits", "Full access")).toBe("Accept edits");
});

test("the All Chats search tooltip shows agent: as the operator", () => {
  const help = translatorFor("en")("newTab.searchHelp", { date: "2026-11-01" });
  expect(help).toContain("agent:codex");
  expect(help).not.toContain("harness:");
});
