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

test("Sign In Again renews a standalone ChatGPT plan in the browser on an in-place host", async () => {
  const rendered = await open();
  const models = structuredClone(mockModels.macLogins);
  const plan = models.personal.connections.find((row) => row.kind === "chatgpt-plan")!;
  plan.signedIn = false;
  plan.expiresAt = Math.floor(Date.now() / 1000) - 1;
  await act(async () => rendered.provider.setModels(models));
  await click(rendered.container.querySelector('[data-menu="connection-chatgpt"]')!);
  await click(document.querySelector('[role="menuitem"][data-value="signInAgain"]')!);
  const form = document.querySelector("[data-models-dialog]")!;
  expect(form.querySelector('[data-models-action="connectChatGPTDevice"]')).toBeNull();
  await click(form.querySelector('[data-models-action="connectChatGPT"]')!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPT", id: plan.id }]);
  expect(rendered.provider.accountRuns).toEqual([]);
});

test("Connect with ChatGPT on an in-place host offers one way in: Connect signs Codex in (its own ChatGPT login), no second button", async () => {
  const rendered = await open();
  await click(document.querySelector<HTMLButtonElement>("[data-models-add]")!);
  await click(document.querySelector<HTMLElement>('[data-models-choice="chatgpt"]')!);
  const dialog = document.querySelector<HTMLElement>("[data-models-dialog]")!;
  // The weird modal: Cancel / Connect plus a second full-width "Sign in with ChatGPT" (the browser sign-in).
  expect(dialog.querySelector('[data-models-action="connectChatGPT"]')).toBeNull();
  expect(dialog.querySelector("[data-chatgpt]")).toBeNull();
  expect([...dialog.querySelectorAll("button")].map((button) => button.textContent)).not.toContain(
    "Sign in with ChatGPT",
  );
  const connect = [...dialog.querySelectorAll<HTMLButtonElement>("button[type=submit]")];
  expect(connect).toHaveLength(1);
  await click(connect[0]!);
  await settle();
  expect(rendered.provider.accountRuns.find((run) => run.action === "signInStart")).toMatchObject({ family: "codex" });
  expect(rendered.provider.modelRuns.some((run) => run.action === "connectChatGPT")).toBe(false);
});
