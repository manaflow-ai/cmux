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
  // Targeted reauthentication opens the browser form first.
  await click(form.querySelector('[data-models-action="chatgptDeviceCode"]')!);
  await click(form.querySelector('[data-models-action="connectChatGPTDevice"]')!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true, id: plan.id }]);
  expect(rendered.provider.accountRuns).toEqual([]);
});

test("Add another ChatGPT account on an in-place host opens the Codex stack inline drawer and uses in-place sign-in", async () => {
  const rendered = await open();
  // ChatGPT has an account, so Connect providers leaves it out: the stack's + adds another.
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  expect(document.querySelector('[data-models-choice="chatgpt"]')).toBeNull();
  await click(rendered.container.querySelector<HTMLButtonElement>('[data-stack-add="codex"]')!);
  const drawer = rendered.container.querySelector<HTMLElement>(
    '[data-models-stack="codex"] .models-stack-children > [data-models-inline-add="codex"]',
  )!;
  expect(drawer).not.toBeNull();
  expect(drawer.querySelector('[data-models-action="connectChatGPT"]')).toBeNull();
  expect(drawer.querySelector("[data-chatgpt]")).toBeNull();
  const signInButton = [...drawer.querySelectorAll<HTMLButtonElement>("button")].find(
    (button) => button.textContent === "Sign in with Codex",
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

/** The inline add drawer a connected provider's header + opens in its stack (no Connect modal on the Mac). */
async function addDrawer(rendered: Rendered, choice: "chatgpt" | "claude"): Promise<HTMLElement> {
  const stack = choice === "chatgpt" ? "codex" : "claude";
  await click(rendered.container.querySelector<HTMLButtonElement>(`[data-stack-add="${stack}"]`)!);
  return rendered.container.querySelector<HTMLElement>(
    `[data-models-stack="${stack}"] .models-stack-children > [data-models-inline-add="${stack}"]`,
  )!;
}

async function pickMethod(drawer: HTMLElement, label: string) {
  const card = [...drawer.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((button) =>
    button.textContent?.includes(label),
  )!;
  expect(card).not.toBeUndefined();
  await click(card);
}

test("Use a code instead starts Codex's device code on an in-place host", async () => {
  const rendered = await open();
  const drawer = await addDrawer(rendered, "chatgpt");
  await pickMethod(drawer, "Device code");
  await click(drawer.querySelector<HTMLElement>('[data-models-action="chatgptDeviceCode"]')!);
  await settle();
  // The device code is asked for by name: a start with no flow is the browser on this Mac (acpmux
  // `account_sign_in::sign_in_flow`). It signs a Codex account home in, never a separate ChatGPT plan.
  const start = rendered.provider.accountRuns.find((run) => run.action === "signInStart");
  expect(start).toMatchObject({ family: "codex", flow: "device" });
  expect(rendered.provider.modelRuns.some((run) => run.action === "connectChatGPTDevice")).toBe(false);
});

test("an update_claude sign-in reply alone never shows Update Claude Code", async () => {
  const rendered = await open();
  const models = structuredClone(mockModels.macLogins);
  models.claudeLogin = { phase: "disabled", error: "update_claude" };
  await act(async () => rendered.provider.setModels(models));
  const drawer = await addDrawer(rendered, "claude");
  expect(drawer).not.toBeNull();
  expect(drawer.querySelector("[data-models-claude-update]")).toBeNull();
  expect(drawer.textContent).not.toContain("Update Claude Code");
});

test("Connect with Claude on an in-place host: one primary, the token under Paste a token instead", async () => {
  const rendered = await open();
  const drawer = await addDrawer(rendered, "claude");
  // The browser way: its one primary, no paragraph of setup copy, no red line.
  const primaries = () =>
    drawer.querySelectorAll(
      '.models-inline-add-body button[data-variant="solid"], .models-inline-add-body button[type=submit]',
    );
  expect(primaries()).toHaveLength(1);
  expect(drawer.querySelector("[data-models-claude-token] > p")).toBeNull();
  expect(drawer.querySelector('[role="alert"]')).toBeNull();
  // The setup token: its own way, the paste form under Paste a token instead.
  await pickMethod(drawer, "Setup token");
  const token = drawer.querySelector('[data-models-action="connectClaudeToken"]')!;
  expect(token).not.toBeNull();
  expect(drawer.querySelector("[data-models-claude-paste]")?.querySelector("summary")?.textContent).toBeTruthy();
  expect(drawer.querySelector('[role="alert"]')).toBeNull();
});

test("a Claude Code below the minimum offers Update Claude Code as the one action, no red line", async () => {
  const rendered = await open();
  // The harness health's `updateNeeded` (acpmux minimum.rs), not a sign-in reply, asks for it.
  const harnesses = structuredClone(rendered.provider.harnesses);
  harnesses.harnesses = harnesses.harnesses.map((row) => (row.id === "claude" ? { ...row, updateNeeded: true } : row));
  await act(async () => rendered.provider.setHarnesses(harnesses));
  const drawer = await addDrawer(rendered, "claude");
  const submit = [...drawer.querySelectorAll<HTMLButtonElement>("button[type=submit]")];
  expect(submit).toHaveLength(1);
  expect(submit[0]!.textContent).toContain("Update Claude Code");
  expect(drawer.querySelector('[role="alert"]')).toBeNull();
  await click(submit[0]!);
  await settle();
  // The host updates it in place (Settings > Agents' own update; the host refuses one it cannot run).
  expect(rendered.provider.log).toContainEqual({
    op: "cmux.settings.harnesses.run",
    params: { action: "update", id: "claude" },
  });
});

/** The inline drawer of any built-in stack, opened from Add Provider by its catalog choice. */
async function stackDrawer(rendered: Rendered, choice: string, stack: string): Promise<HTMLElement> {
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>(`[data-models-choice="${choice}"]`)!);
  // A stack with accounts opens its drawer in place; a first account opens the same drawer in the dialog.
  const drawer =
    rendered.container.querySelector<HTMLElement>(
      `[data-models-stack="${stack}"] .models-stack-children > [data-models-inline-add="${stack}"]`,
    ) ?? document.querySelector<HTMLElement>("[data-models-dialog] .models-inline-add-dialog");
  expect(drawer).not.toBeNull();
  return drawer!;
}

const button = (root: HTMLElement, text: string) =>
  [...root.querySelectorAll<HTMLButtonElement>("button")].find((candidate) => candidate.textContent === text);

test("Connect Antigravity with agy installed signs in in place, with no terminal tab", async () => {
  const rendered = await open();
  const harnesses = structuredClone(rendered.provider.harnesses);
  harnesses.harnesses = [
    ...harnesses.harnesses,
    { id: "antigravity", name: "Antigravity", kind: "acp", source: "registry", problem: null },
  ];
  await act(async () => rendered.provider.setHarnesses(harnesses));
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="antigravity"]')!);
  const dialog = document.querySelector<HTMLElement>('[data-models-dialog="antigravity"]')!;
  await click(dialog.querySelector<HTMLElement>('[data-models-action="localSignIn"]')!);
  await settle();
  expect(rendered.provider.accountRuns.find((run) => run.action === "signInStart")).toMatchObject({
    family: "antigravity",
  });
  expect(rendered.provider.harnessRuns.filter((run) => run.action === "signIn")).toEqual([]);
  expect(dialog.querySelector(".signin")).not.toBeNull();
});

test("Google sign-in in the Antigravity stack with no agy here keeps the terminal", async () => {
  const rendered = await open();
  const models = structuredClone(rendered.provider.models!);
  models.personal.connections.push({
    id: "google-key",
    kind: "api-key",
    provider: "google",
    families: ["gemini"],
    label: "Google AI",
    email: null,
    plan: null,
    signedIn: true,
    enabled: true,
    defaultFor: [],
    servesCloud: false,
  } as (typeof models.personal.connections)[number]);
  await act(async () => rendered.provider.setModels(models));
  const add = rendered.container.querySelector<HTMLButtonElement>('[data-stack-add="antigravity"]');
  expect(add).not.toBeNull();
  await click(add!);
  const drawer = rendered.container.querySelector<HTMLElement>('[data-models-inline-add="antigravity"]')!;
  await pickMethod(drawer, "Google sign-in");
  expect(drawer.textContent).toContain("cmux terminal tab");
  await click(button(drawer, "Continue in terminal")!);
  await settle();
  expect(rendered.provider.accountRuns.some((run) => run.action === "signInStart")).toBe(false);
  expect(rendered.provider.harnessRuns.filter((run) => run.action === "signIn")).toHaveLength(1);
});

test("Google sign-in in the Antigravity stack with agy here signs in in place", async () => {
  const rendered = await open();
  const models = structuredClone(rendered.provider.models!);
  models.personal.connections.push({
    id: "google-key",
    kind: "api-key",
    provider: "google",
    families: ["gemini"],
    label: "Google AI",
    email: null,
    plan: null,
    signedIn: true,
    enabled: true,
    defaultFor: [],
    servesCloud: false,
  } as (typeof models.personal.connections)[number]);
  await act(async () => rendered.provider.setModels(models));
  const harnesses = structuredClone(rendered.provider.harnesses);
  harnesses.harnesses = [
    ...harnesses.harnesses,
    { id: "antigravity", name: "Antigravity", kind: "acp", source: "registry", problem: null },
  ];
  await act(async () => rendered.provider.setHarnesses(harnesses));
  await click(rendered.container.querySelector<HTMLButtonElement>('[data-stack-add="antigravity"]')!);
  const drawer = rendered.container.querySelector<HTMLElement>('[data-models-inline-add="antigravity"]')!;
  await pickMethod(drawer, "Google sign-in");
  expect(drawer.textContent).toContain("Opens Google sign-in in your default browser.");
  await click(button(drawer, "Sign in with Google")!);
  await settle();
  expect(rendered.provider.accountRuns.find((run) => run.action === "signInStart")).toMatchObject({
    family: "antigravity",
  });
  expect(rendered.provider.harnessRuns.filter((run) => run.action === "signIn")).toEqual([]);
});

test.each([
  ["grok", "SuperGrok"],
  ["copilot", "Copilot"],
])("Add %s opens its stack on Device code, its subscription sign-in", async (id) => {
  const rendered = await open();
  const drawer = await stackDrawer(rendered, id, id);
  const pressed = drawer.querySelector<HTMLElement>('.models-method-card[aria-pressed="true"]');
  if (pressed) expect(pressed.textContent).toContain("Device code");
  const form = drawer.querySelector<HTMLElement>(`form[data-models-way="${id}"]`)!;
  expect(form).not.toBeNull();
  await click(form.querySelector<HTMLElement>("button[type=submit]")!);
  await settle();
  expect(rendered.provider.modelRuns).toContainEqual(
    expect.objectContaining({ action: "connectChatGPTDevice", provider: id }),
  );
});
