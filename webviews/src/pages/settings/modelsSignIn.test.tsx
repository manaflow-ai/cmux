// Settings > Models' Claude login Sign In Again through the in-place sign-in card (logins done
// right; Leo, 2026-11-22: "this is simply logins, done righr."): on a host that lists the sign-in
// accounts the card opens under the row, on the CLI's own Claude login when it is signed out, else
// a new Claude account (as the host's `connectClaude` picks); a daemon without the in-place
// sign-in, or a host that does not list the accounts, opens the Settings login dialog.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { mockModels } from "./mockModels";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";
import { ACCOUNT_LISTS } from "../shared/signIn/galleryFixtures";
import type { AccountRowWire } from "../shared/signIn/accountSignIn";

const restore = installDom();
afterAll(() => restore());
const { renderPage, click, settle, changeValue, ops } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const claudeSignedOut: AccountRowWire[] = ACCOUNT_LISTS.signedOut.map((row) =>
  row.family === "claude" ? { ...row, signedIn: false } : row,
);

async function open(options: { accounts?: AccountRowWire[] | null; olderDaemon?: boolean; held?: boolean } = {}) {
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = structuredClone(mockModels.macLogins);
      if (options.accounts === claudeSignedOut) {
        provider.models.personal.connections.find((row) => row.id === "claude-login")!.signedIn = false;
        provider.models.claudeLogin = { phase: "idle", error: null, signedIn: false };
      }
      if (options.accounts !== null) {
        provider.accounts = {
          ...provider.accounts,
          signInAccounts: [...(options.accounts ?? ACCOUNT_LISTS.signedOut)],
        };
      }
      provider.signIn.olderDaemon = options.olderDaemon === true;
      if (options.held !== false) provider.signInHold = new Promise<void>(() => {});
    },
  });
  await settle();
  return page;
}

async function signInAgain(rendered: Rendered) {
  await click(rendered.container.querySelector('[data-menu="connection-claude-login"]')!);
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="signInAgain"]')!);
  await settle();
}

const card = (rendered: Rendered) =>
  rendered.container.querySelector<HTMLElement>('[data-connection-sign-in="claude-login"] .signin');

test("Sign In Again on a signed-out Claude login signs that login in, in place", async () => {
  const rendered = await open({ accounts: claudeSignedOut });
  expect(ops(rendered.provider, "cmux.settings.accounts.state")).toHaveLength(1);
  expect(rendered.provider.accountRuns).toEqual([]);
  await signInAgain(rendered);
  expect(card(rendered)?.dataset.state).toBe("waiting");
  expect(rendered.provider.accountRuns.find((run) => run.action === "signInStart")).toMatchObject({
    family: "claude",
    account: "claude-1",
  });
  expect(rendered.provider.modelRuns.some((run) => run.action === "connectClaude")).toBe(false);
});

test("Sign In Again with the CLI's login signed in adds a new Claude account, in place", async () => {
  const rendered = await open();
  await signInAgain(rendered);
  expect(card(rendered)?.dataset.state).toBe("waiting");
  const start = rendered.provider.accountRuns.find((run) => run.action === "signInStart");
  expect(start).toMatchObject({ family: "claude" });
  expect(start?.account).toBeUndefined();
  expect(rendered.provider.modelRuns.some((run) => run.action === "connectClaude")).toBe(false);
});

test("the row opens the Settings Claude login if in-place sign-in is unavailable", async () => {
  for (const options of [{ olderDaemon: true }, { accounts: null }]) {
    const rendered = await open(options);
    await act(async () =>
      rendered.provider.setModels({
        ...rendered.provider.models!,
        claudeLogin: { phase: "connected", error: null, signedIn: true },
      }),
    );
    await signInAgain(rendered);
    const form = document.querySelector('[data-models-dialog="claude-login"] [data-models-claude-form]')!;
    const connect = form.querySelector<HTMLButtonElement>('[data-models-action="connectClaude"]')!;
    expect(connect.disabled).toBe(false);
    await click(connect);
    expect(rendered.provider.modelRuns.filter((run) => run.action === "connectClaude")).toEqual([
      { action: "connectClaude", cloud: false },
    ]);
    expect(card(rendered)).toBeNull();
    await act(async () =>
      rendered.provider.setModels({
        ...rendered.provider.models!,
        claudeLogin: { phase: "code", error: null },
      }),
    );
    expect(form.querySelector('input[type="password"]')).not.toBeNull();
    rendered.unmount();
    page = null;
  }
});

test("a finished in-place sign-in reads Models again, so the row shows it", async () => {
  const rendered = await open({ accounts: claudeSignedOut, held: false });
  const row = () => rendered.container.querySelector('[data-card="models"] [data-connection="claude-login"]')!;
  expect(row().textContent).toContain("Sign in needed");
  await signInAgain(rendered);
  // The host's Models changed with the sign-in but sent no change: only a fresh read shows it.
  const models = structuredClone(rendered.provider.models!);
  const own = models.personal!.connections.find((connection) => connection.id === "claude-login")!;
  own.signedIn = true;
  rendered.provider.models = models;
  const form = rendered.container.querySelector<HTMLElement>('[data-connection-sign-in="claude-login"] .signin')!;
  await changeValue(form.querySelector<HTMLInputElement>("input")!, "pasted-code");
  await click(form.querySelector<HTMLElement>('[data-sign-in-action="continue"]')!);
  await settle();
  expect(card(rendered)?.dataset.state).toBe("signedIn");
  expect(row().textContent).not.toContain("Sign in needed");
  await click(row().querySelector('[data-menu="connection-claude-login"]')!);
  expect(document.querySelector('[role="menuitem"][data-value="signOutClaude"]')?.textContent).toBe("Sign Out");
});

test("Sign In Again renews a standalone ChatGPT plan through its device flow on an in-place host", async () => {
  const rendered = await open();
  const models = structuredClone(mockModels.macLogins);
  const plan = models.personal.connections.find((row) => row.kind === "chatgpt-plan")!;
  plan.signedIn = false;
  plan.expiresAt = Math.floor(Date.now() / 1000) - 1;
  await act(async () => rendered.provider.setModels(models));
  await click(rendered.container.querySelector('[data-menu="connection-chatgpt"]')!);
  await click(document.querySelector('[role="menuitem"][data-value="signInAgain"]')!);
  const form = document.querySelector("[data-models-dialog]")!;
  await click(form.querySelector('[data-models-action="connectChatGPTDevice"]')!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true, id: plan.id }]);
  expect(rendered.provider.accountRuns).toEqual([]);
});

test("Connect with ChatGPT on an in-place host: Sign in with ChatGPT in the browser, a code as the fallback", async () => {
  // Leo, 2026-12-08: "where is sign in with chatgpt. we're an open source app; we should be able to do it."
  const rendered = await open();
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="chatgpt"]')!);
  const dialog = document.querySelector<HTMLElement>("[data-models-dialog]")!;
  const connect = [...dialog.querySelectorAll<HTMLButtonElement>("button[type=submit]")];
  expect(connect).toHaveLength(1);
  expect(connect[0]!.textContent).toContain("Sign in with ChatGPT");
  expect(dialog.querySelector(".models-dialog-heading p")).toBeNull();
  await click(connect[0]!);
  await settle();
  expect(rendered.provider.accountRuns.find((run) => run.action === "signInStart")).toMatchObject({
    family: "codex",
    flow: "browser",
  });
  expect(rendered.provider.modelRuns.some((run) => run.action === "connectChatGPT")).toBe(false);
});

test("Use a code instead starts Codex's device code on an in-place host", async () => {
  const rendered = await open();
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="chatgpt"]')!);
  await click(document.querySelector<HTMLElement>('[data-models-dialog] [data-models-action="chatgptDeviceCode"]')!);
  await settle();
  const start = rendered.provider.accountRuns.find((run) => run.action === "signInStart");
  expect(start).toMatchObject({ family: "codex" });
  expect(start).not.toHaveProperty("flow");
});

test("an update_claude sign-in reply alone never shows Update Claude Code", async () => {
  const rendered = await open();
  const models = structuredClone(mockModels.macLogins);
  models.claudeLogin = { phase: "disabled", error: "update_claude" };
  await act(async () => rendered.provider.setModels(models));
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="claude"]')!);
  const dialog = document.querySelector<HTMLElement>("[data-models-dialog]")!;
  expect(dialog.querySelector("[data-models-claude-update]")).toBeNull();
  expect(dialog.textContent).not.toContain("Update Claude Code");
});

test("Connect with Claude on an in-place host: one primary, the token under Paste a token instead", async () => {
  await open();
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="claude"]')!);
  const dialog = document.querySelector<HTMLElement>("[data-models-dialog]")!;
  // The paste form's own Add Token sits in the collapsed disclosure; the footer has one primary.
  expect(dialog.querySelectorAll(".models-footer-buttons button[type=submit]")).toHaveLength(1);
  expect(dialog.querySelector(".models-dialog-heading p")).toBeNull();
  expect(dialog.querySelector("[data-models-claude-token] > p")).toBeNull();
  const token = dialog.querySelector('[data-models-action="connectClaudeToken"]')!;
  expect(token.closest("details")?.hasAttribute("data-models-claude-paste")).toBe(true);
  expect(dialog.querySelector('[role="alert"]')).toBeNull();
});

test("a Claude Code below the minimum offers Update Claude Code as the one action, no red line", async () => {
  const rendered = await open();
  // The harness health's `updateNeeded` (acpmux minimum.rs), not a sign-in reply, asks for it.
  const harnesses = structuredClone(rendered.provider.harnesses);
  harnesses.harnesses = harnesses.harnesses.map((row) => (row.id === "claude" ? { ...row, updateNeeded: true } : row));
  await act(async () => rendered.provider.setHarnesses(harnesses));
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="claude"]')!);
  const dialog = document.querySelector<HTMLElement>("[data-models-dialog]")!;
  const submit = [...dialog.querySelectorAll<HTMLButtonElement>("button[type=submit]")];
  expect(submit).toHaveLength(1);
  expect(submit[0]!.textContent).toContain("Update Claude Code");
  expect(dialog.querySelector('[role="alert"]')).toBeNull();
  await click(submit[0]!);
  await settle();
  // The host updates it in place (Settings > Agents' own update; the host refuses one it cannot run).
  expect(rendered.provider.log).toContainEqual({
    op: "cmux.settings.harnesses.run",
    params: { action: "update", id: "claude" },
  });
});
