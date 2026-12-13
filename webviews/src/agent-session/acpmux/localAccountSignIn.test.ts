// cmux#68911: the model picker's Add account signs a new Claude or ChatGPT login in through the
// daemon's own sign-in on this Mac, and a one-login CLI (Antigravity, Gemini CLI, …) through the
// login command acpmux names for it.
import { expect, test } from "bun:test";
import { ACCOUNT_ACTIONS } from "../../pages/shared/signIn/accountSignIn";
import {
  localAccountSignIn,
  loginFor,
  pageToOpen,
  signsInInPlace,
  type LocalSignInClient,
  signsInOwnLogin,
} from "./localAccountSignIn";

const START = {
  account: "claude-2",
  loginId: "login-1",
  url: "https://claude.ai/oauth/authorize?code=true",
  needsCode: true,
  expiresAtMs: Date.now() + 60_000,
  added: true,
};

function fake(overrides: Partial<LocalSignInClient> = {}) {
  const calls: unknown[][] = [];
  const client: LocalSignInClient = {
    accountSignInStart: async (...args) => (calls.push(["start", ...args]), START),
    accountSignInFinish: async (...args) => (calls.push(["finish", ...args]), { signedIn: true, account: "claude-2" }),
    accountSignInCancel: async (...args) => (calls.push(["cancel", ...args]), {}),
    ...overrides,
  };
  return { client, calls };
}

test("only Claude and ChatGPT add an account by signing in here", () => {
  expect(signsInInPlace("claude")).toBe(true);
  expect(signsInInPlace("codex")).toBe(true);
  for (const family of ["antigravity", "gemini", "copilot", "opencode", "github"])
    expect(signsInInPlace(family)).toBe(false);
});

// The dialog offered Antigravity's Google sign-in while the start refused every family but Claude
// and ChatGPT, so "Sign in with Google" failed at once with no daemon call and no page.
test("Antigravity's one login signs in here: the start reaches the daemon with no name and opens Google's page", async () => {
  expect(signsInOwnLogin("antigravity")).toBe(true);
  for (const family of ["claude", "codex", "gemini", "copilot", "opencode", "github"])
    expect(signsInOwnLogin(family)).toBe(false);
  const google = {
    account: "antigravity",
    loginId: "login-g",
    url: "https://accounts.google.com/o/oauth2/auth?client_id=x",
    needsCode: true,
    expiresAtMs: Date.now() + 60_000,
    added: false,
  };
  const { client, calls } = fake({
    accountSignInStart: async (...args) => (calls.push(["start", ...args]), google),
  });
  const opened: string[] = [];
  const via = localAccountSignIn({ client: () => client, openURL: (url) => opened.push(url) });
  const reply = await via.run({ action: ACCOUNT_ACTIONS.start, family: "antigravity", name: "ignored" });
  expect(calls).toEqual([["start", "antigravity", undefined, undefined]]);
  expect(opened).toEqual([google.url]);
  expect(reply).toEqual({ ok: true, value: { signIn: google } });
});

test("a family the daemon signs in nowhere is refused before any call", async () => {
  const { client, calls } = fake();
  const via = localAccountSignIn({ client: () => client, openURL: () => undefined });
  for (const family of ["gemini", "copilot", "opencode"] as const) {
    const reply = await via.run({ action: ACCOUNT_ACTIONS.start, family: family as never });
    expect(reply).toEqual({ ok: false, error: { reason: "unsupported" } });
  }
  expect(calls).toEqual([]);
});

test("a start names no chat, carries the typed name and opens the provider's page once", async () => {
  const { client, calls } = fake();
  const opened: string[] = [];
  const via = localAccountSignIn({ client: () => client, openURL: (url) => opened.push(url) });
  const reply = await via.run({ action: ACCOUNT_ACTIONS.start, family: "claude", name: "Claude 2" });
  expect(calls).toEqual([["start", "claude", undefined, "Claude 2"]]);
  expect(opened).toEqual([START.url]);
  expect(reply).toEqual({ ok: true, value: { signIn: START } });
});

test("a finish passes Claude's pasted code and, signed in, refreshes the harnesses", async () => {
  const { client, calls } = fake();
  let refreshed = 0;
  const via = localAccountSignIn({ client: () => client, openURL: () => undefined, onSignedIn: () => refreshed++ });
  const reply = await via.run({ action: ACCOUNT_ACTIONS.finish, loginId: "login-1", code: "abc" });
  expect(calls).toEqual([["finish", "login-1", undefined, "abc"]]);
  expect(reply.ok && reply.value.finished?.signedIn).toBe(true);
  expect(refreshed).toBe(1);
});

test("a daemon without the in-place sign-in answers no sign-in, so the sheet adds the route as before", async () => {
  const { client } = fake({
    accountSignInStart: async () => {
      throw Object.assign(new Error("no"), { code: -32601 });
    },
  });
  const opened: string[] = [];
  const via = localAccountSignIn({ client: () => client, openURL: (url) => opened.push(url) });
  expect(await via.run({ action: ACCOUNT_ACTIONS.start, family: "codex" })).toEqual({ ok: true, value: {} });
  expect(opened).toEqual([]);
});

test("a refusal comes back with its reason, never as nothing", async () => {
  const refusal = { code: -32000, data: { reason: "cli_missing" } };
  const { client } = fake({
    accountSignInStart: async () => {
      throw refusal;
    },
  });
  const via = localAccountSignIn({ client: () => client, openURL: () => undefined });
  expect(await via.run({ action: ACCOUNT_ACTIONS.start, family: "claude" })).toEqual({ ok: false, error: refusal });
  // Another family, or an existing account, is not this sheet's.
  expect((await via.run({ action: ACCOUNT_ACTIONS.start, family: "github" })).ok).toBe(false);
});

test("a page that is not a provider's is never opened", () => {
  expect(pageToOpen({ ...START, url: "https://example.com/phish" })).toBeUndefined();
  expect(pageToOpen(START)).toBe(START.url);
});

test("the login for a harness or its family comes from acpmux's health rows, else the catalog", () => {
  const rows = [
    { id: "agy", auth: "signedIn", login: "agy acp --login" },
    { id: "gemini", auth: "unknown", login: "gemini" },
  ];
  const catalog = [
    { id: "agy", family: "antigravity" },
    { id: "copilot", family: "copilot", auth: { login: "copilot login" } },
  ];
  expect(loginFor(rows, catalog, "agy")).toBe("agy acp --login");
  expect(loginFor(rows, catalog, "antigravity")).toBe("agy acp --login");
  expect(loginFor(rows, catalog, "gemini")).toBe("gemini");
  expect(loginFor(rows, catalog, "copilot")).toBe("copilot login");
  expect(loginFor(rows, catalog, "nothing")).toBeUndefined();
});

test("Copilot can start before health loads and respects a configured login", () => {
  expect(loginFor([], [], "copilot")).toBe("cmux harness login copilot");
  expect(loginFor([], [], "github-copilot-cli")).toBe("cmux harness login github-copilot-cli");
  expect(loginFor([], [], "github-copilot")).toBeUndefined();
  expect(loginFor([{ id: "copilot", login: "work login" }], [], "copilot")).toBe("work login");
});
