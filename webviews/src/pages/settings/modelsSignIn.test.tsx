// Settings > Models' Claude login Sign In Again through the in-place sign-in card (logins done
// right; Leo, 2026-11-22: "this is simply logins, done righr."): on a host that lists the sign-in
// accounts the card opens under the row targeting the CLI's own built-in Claude login (never null,
// so reauthenticating never spawns duplicate claude-4/claude-5 accounts); a daemon without the
// in-place sign-in, or a host that does not list the accounts, opens the Settings login dialog.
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

const inlineAdd = (family: string) => document.querySelector<HTMLElement>(`[data-models-inline-add="${family}"]`);
const methodCard = (scope: ParentNode, label: string) =>
  [...scope.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((card) =>
    card.textContent?.includes(label),
  );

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

test("Sign In Again with the CLI's login signed in reauthenticates the built-in Claude account in place", async () => {
  const rendered = await open();
  await signInAgain(rendered);
  expect(card(rendered)?.dataset.state).toBe("waiting");
  const start = rendered.provider.accountRuns.find((run) => run.action === "signInStart");
  expect(start).toMatchObject({ family: "claude", account: "claude-1" });
  expect(rendered.provider.modelRuns.some((run) => run.action === "connectClaude")).toBe(false);
});

test("Sign In Again on claude-login falls back to 'claude-login' when signInAccounts has no built-in Claude entry", async () => {
  const onlyCodex = ACCOUNT_LISTS.signedOut.filter((row) => row.family !== "claude");
  const rendered = await open({ accounts: onlyCodex });
  await signInAgain(rendered);
  const start = rendered.provider.accountRuns.find((run) => run.action === "signInStart");
  expect(start).toMatchObject({ family: "claude", account: "claude-login" });
});

test("Reauthenticating an added Claude subscription targets that account in place and closes dialog on completion", async () => {
  const rendered = await open({ held: false });
  const models = structuredClone(rendered.provider.models!);
  models.personal.connections.push({
    id: "claude-5",
    credentialInstance: "inst-claude-5",
    kind: "subscription",
    provider: "anthropic",
    families: ["claude"],
    label: "Claude 5",
    email: "second@example.com",
    plan: "max_5x",
    signedIn: false,
    enabled: true,
    defaultFor: [],
    servesCloud: false,
  });
  rendered.provider.accounts = {
    ...rendered.provider.accounts,
    signInAccounts: [
      ...(rendered.provider.accounts.signInAccounts ?? []),
      { id: "claude-5", family: "claude", name: "Claude 5", signedIn: false, default: false, builtin: false },
    ],
  };
  await act(async () => rendered.provider.setModels(models));
  await settle();

  await click(rendered.container.querySelector('[data-menu="connection-claude-5"]')!);
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="signInAgain"]')!);
  const dialog = document.querySelector<HTMLElement>('[data-models-dialog="claude-login"]')!;
  expect(dialog).not.toBeNull();
  const submit = dialog.querySelector<HTMLButtonElement>('button[type="submit"]')!;
  await click(submit);
  await settle();
  expect(rendered.provider.accountRuns.find((run) => run.action === "signInStart")).toMatchObject({
    family: "claude",
    account: "claude-5",
  });
  const signInForm = dialog.querySelector<HTMLElement>(".signin")!;
  await changeValue(signInForm.querySelector<HTMLInputElement>("input")!, "auth-code-5");
  await click(signInForm.querySelector<HTMLElement>('[data-sign-in-action="continue"]')!);
  await settle();
  expect(document.querySelector('[data-models-dialog="claude-login"]')).toBeNull();
  expect(rendered.provider.harnessRuns.some((run) => run.action === "refresh")).toBe(true);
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
  expect(document.querySelector('[role="menuitem"][data-value="signOutClaude"]')?.textContent).toBe("Disconnect");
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

test("Connect with ChatGPT on an in-place host routes to the Codex stack inline drawer and uses in-place sign-in", async () => {
  const rendered = await open();
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="chatgpt"]')!);
  const drawer = rendered.container.querySelector<HTMLElement>(
    '[data-models-stack="codex"] .models-stack-children > [data-models-inline-add="codex"]',
  )!;
  expect(drawer).not.toBeNull();
  expect(drawer.querySelector('[data-models-action="connectChatGPT"]')).toBeNull();
  expect(drawer.querySelector("[data-chatgpt]")).toBeNull();
  const signInButton = [...drawer.querySelectorAll<HTMLButtonElement>("button")].find(
    (button) => button.textContent === "Sign in with ChatGPT",
  )!;
  expect(signInButton).not.toBeNull();
  await click(signInButton);
  await settle();
  expect(rendered.provider.accountRuns.find((run) => run.action === "signInStart")).toMatchObject({
    family: "codex",
    flow: "browser",
  });
  expect(rendered.provider.modelRuns.some((run) => run.action === "connectChatGPT")).toBe(false);
});

test("Device code starts Codex's device code, never the browser flow, on an in-place host", async () => {
  const rendered = await open();
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="chatgpt"]')!);
  const drawer = inlineAdd("codex")!;
  await click(methodCard(drawer, "Device code")!);
  await click(drawer.querySelector<HTMLElement>('[data-models-action="connectChatGPTDevice"]')!);
  await settle();
  // The browser's Sign in with ChatGPT is the Browser method's (`flow: browser`); a code is not it.
  expect(rendered.provider.accountRuns.some((run) => run.action === "signInStart" && run.flow === "browser")).toBe(
    false,
  );
});

test("an update_claude sign-in reply alone never shows Update Claude Code", async () => {
  const rendered = await open();
  const models = structuredClone(mockModels.macLogins);
  models.claudeLogin = { phase: "disabled", error: "update_claude" };
  await act(async () => rendered.provider.setModels(models));
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="claude"]')!);
  const drawer = inlineAdd("claude")!;
  expect(drawer.querySelector("[data-models-claude-update]")).toBeNull();
  expect(drawer.textContent).not.toContain("Update Claude Code");
});

test("Connect with Claude on an in-place host: one primary, no paragraph of error", async () => {
  await open();
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="claude"]')!);
  const drawer = inlineAdd("claude")!;
  // The token is its own method (Setup token), never a second primary beside the browser sign-in.
  expect(methodCard(drawer, "Setup token")).toBeDefined();
  expect(drawer.querySelectorAll('[data-models-action="browserSignIn"]')).toHaveLength(1);
  expect(drawer.querySelector('[role="alert"]')).toBeNull();
});

test("a Claude Code below the minimum offers Update Claude Code as the one action, no red line", async () => {
  const rendered = await open();
  // The harness health's `updateNeeded` (acpmux minimum.rs), not a sign-in reply, asks for it.
  const harnesses = structuredClone(rendered.provider.harnesses);
  harnesses.harnesses = harnesses.harnesses.map((row) => (row.id === "claude" ? { ...row, updateNeeded: true } : row));
  await act(async () => rendered.provider.setHarnesses(harnesses));
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="claude"]')!);
  const drawer = inlineAdd("claude")!;
  expect(drawer.querySelector('[data-models-action="browserSignIn"]')).toBeNull();
  const update = drawer.querySelector<HTMLButtonElement>('[data-models-action="updateClaude"]')!;
  expect(update.textContent).toContain("Update Claude Code");
  expect(drawer.querySelector('[role="alert"]')).toBeNull();
  await click(update);
  await settle();
  // The host updates it in place (Settings > Agents' own update; the host refuses one it cannot run).
  expect(rendered.provider.log).toContainEqual({
    op: "cmux.settings.harnesses.run",
    params: { action: "update", id: "claude" },
  });
});
