// cmux#68911: the model picker's Add account signs a new Claude or ChatGPT login in through the
// daemon's own sign-in on this Mac, and a one-login CLI (Antigravity, Gemini CLI, …) through the
// login command acpmux names for it.
import { expect, test } from "bun:test";
import { ACCOUNT_ACTIONS } from "../../pages/shared/signIn/accountSignIn";
import { localAccountSignIn, loginFor, pageToOpen, signsInInPlace, type LocalSignInClient } from "./localAccountSignIn";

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

test("Claude, ChatGPT, and Antigravity add an account by signing in here", () => {
  expect(signsInInPlace("claude")).toBe(true);
  expect(signsInInPlace("codex")).toBe(true);
  expect(signsInInPlace("antigravity")).toBe(true);
  for (const family of ["gemini", "copilot", "opencode", "github"]) expect(signsInInPlace(family)).toBe(false);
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

test("Antigravity starts Google sign-in in place, opens Google's page and finishes with the pasted code", async () => {
  const googleStart = {
    account: "antigravity",
    loginId: "login-g",
    url: "https://accounts.google.com/o/oauth2/auth?client_id=test",
    needsCode: true,
    expiresAtMs: Date.now() + 60_000,
    added: false,
  };
  const { client, calls } = fake({
    accountSignInStart: async (...args) => (calls.push(["start", ...args]), googleStart),
    accountSignInFinish: async (...args) => (
      calls.push(["finish", ...args]),
      { signedIn: true, account: "antigravity" }
    ),
  });
  const opened: string[] = [];
  let refreshed = 0;
  const via = localAccountSignIn({
    client: () => client,
    openURL: (url) => opened.push(url),
    onSignedIn: () => refreshed++,
  });
  const started = await via.run({ action: ACCOUNT_ACTIONS.start, family: "antigravity" });
  expect(calls).toEqual([["start", "antigravity", undefined, undefined]]);
  expect(opened).toEqual([googleStart.url]);
  expect(started).toEqual({ ok: true, value: { signIn: googleStart } });

  const finished = await via.run({ action: ACCOUNT_ACTIONS.finish, loginId: "login-g", code: "4/0code" });
  expect(calls).toEqual([
    ["start", "antigravity", undefined, undefined],
    ["finish", "login-g", undefined, "4/0code"],
  ]);
  expect(finished.ok && finished.value.finished?.signedIn).toBe(true);
  expect(refreshed).toBe(1);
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
  expect(loginFor([], [], "github-copilot")).toBe("opencode auth login --provider github-copilot");
  expect(loginFor([{ id: "copilot", login: "work login" }], [], "copilot")).toBe("work login");
});

test("single-login harnesses can sign in before health loads without overriding configured routes", () => {
  for (const [id, command] of [
    ["antigravity", "agy acp --login"],
    ["grok", "grok login --device-auth"],
    ["gemini", "gemini"],
    ["pi", "pi-acp --terminal-login"],
    ["opencode", "opencode auth login"],
    ["opencode-v2", "opencode2 auth login"],
    ["cursor", "cursor-agent login"],
    ["kiro", "kiro-cli login"],
    ["ollama", "cmux acp ollama-agent login"],
    ["openclaw", "openclaw onboard"],
    ["hermes", "hermes model"],
    ["omp", "omp login"],
    ["muse", "muse login"],
    ["deepseek", "dsh web --port 0"],
  ] as const) {
    expect(loginFor([], [{ id }], id)).toBe(command);
    expect(loginFor([], [{ id, auth: { login: "profile login" } }], id)).toBe("profile login");
    expect(loginFor([{ id, login: "account login" }], [{ id }], id)).toBe("account login");
    expect(loginFor([], [{ id, family: "unrelated" }], id)).toBeUndefined();
  }
  expect(loginFor([], [], "pi")).toBe("pi-acp --terminal-login");
  // A custom ACP profile with no login of its own signs in through acpmux's ACP sign-in.
  expect(loginFor([], [{ id: "custom" }], "custom")).toBe("cmux harness login custom");
  expect(loginFor([], [{ id: "custom", kind: "terminal" }], "custom")).toBeUndefined();
});

// Add account's Sign In for Factory Droid failed at once with "Sign in to Factory Droid (droid) in a
// terminal, then check again.": acpmux's health row names no login for an ACP Registry agent, so no
// command opened. Droid signs in through its own TUI; any other installed ACP harness through
// acpmux's ACP sign-in.
test("Factory Droid and any installed ACP Registry agent always have a terminal sign-in", () => {
  const droid = { id: "factory-droid", family: "factory-droid" };
  expect(loginFor([{ id: "factory-droid", auth: "signedOut", login: null }], [droid], "factory-droid")).toBe("droid");
  expect(loginFor([], [droid], "factory-droid")).toBe("droid");
  expect(loginFor([], [], "factory-droid")).toBe("droid");
  // acpmux's harness list names no kind for an ACP harness (its default).
  const registry = { id: "acme-agent", family: "acme-agent" };
  expect(loginFor([{ id: "acme-agent", login: null }], [registry], "acme-agent")).toBe("cmux harness login acme-agent");
  // A command acpmux or the profile names still wins.
  expect(loginFor([{ id: "acme-agent", login: "acme login" }], [registry], "acme-agent")).toBe("acme login");
  expect(loginFor([], [{ ...registry, auth: { login: "acme auth" } }], "acme-agent")).toBe("acme auth");
});

test("the ACP sign-in fallback never names a harness that is not an installed ACP agent of its own", () => {
  // Not installed: Install comes first.
  expect(loginFor([], [{ id: "acme-agent", kind: "acp", notInstalled: true }], "acme-agent")).toBeUndefined();
  // A terminal harness or a model router has no ACP sign-in.
  expect(loginFor([], [{ id: "acme-term", kind: "terminal" }], "acme-term")).toBeUndefined();
  expect(loginFor([], [{ id: "router", kind: "cmux-router" }], "router")).toBeUndefined();
  // An endpoint, and a profile of another agent's family, need their own route.
  expect(loginFor([], [{ id: "gateway", kind: "acp", endpoint: true }], "gateway")).toBeUndefined();
  expect(loginFor([], [{ id: "claude-work", kind: "acp", family: "claude" }], "claude-work")).toBeUndefined();
  // No catalog entry, or an id that is no plain word, names nothing.
  expect(loginFor([], [], "acme-agent")).toBeUndefined();
  expect(
    loginFor([], [{ id: "claude-sr2", kind: "claude-stdio", family: "claude-sr2" }], "claude-sr2"),
  ).toBeUndefined();
  expect(loginFor([], [{ id: "a b;rm", kind: "acp" }], "a b;rm")).toBeUndefined();
});

test("localAccountSignIn cancels unreachable Codex browser login without spending a second start and uses device flow on the next click", async () => {
  const calls: unknown[][] = [];
  const opened: string[] = [];
  const via = localAccountSignIn({
    client: () => ({
      accountSignInStart: async (...args) => {
        calls.push(["start", ...args]);
        if (args[3] === "browser") {
          return {
            account: "codex-2",
            loginId: "login-browser",
            url: "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback",
            autoUrl:
              "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback",
            callbackPort: 1455,
            needsCode: false,
            expiresAtMs: Date.now() + 60_000,
            added: true,
          };
        }
        return {
          account: "codex-2",
          loginId: "login-device",
          url: "https://auth.openai.com/codex/device",
          userCode: "ABCD-EFGH",
          needsCode: false,
          expiresAtMs: Date.now() + 60_000,
          added: true,
        };
      },
      accountSignInFinish: async () => ({ signedIn: true, account: "codex-2" }),
      accountSignInCancel: async (...args) => {
        calls.push(["cancel", ...args]);
        return { cancelled: true };
      },
    }),
    sessionId: () => "leo-home/s1",
    flow: "browser",
    openOnMachine: async () => false,
    openURL: (url) => opened.push(url),
  });

  // First click: Chromium capture fails -> cancel browser login, do not issue a second start on
  // the spent gesture, do not open the dead localhost URL, and return an error.
  const first = await via.run({ action: "signInStart", family: "codex" });
  expect(first.ok).toBe(false);
  expect(calls).toEqual([
    ["start", "codex", "leo-home/s1", undefined, "browser"],
    ["cancel", "login-browser", "leo-home/s1"],
  ]);
  expect(opened).toEqual([]);

  // Next click (fresh gesture): chooses device flow before spending the click.
  const second = await via.run({ action: "signInStart", family: "codex" });
  expect(second.ok).toBe(true);
  if (second.ok) {
    expect(second.value.signIn?.loginId).toBe("login-device");
    expect(second.value.signIn?.userCode).toBe("ABCD-EFGH");
  }
  expect(calls).toEqual([
    ["start", "codex", "leo-home/s1", undefined, "browser"],
    ["cancel", "login-browser", "leo-home/s1"],
    ["start", "codex", "leo-home/s1", undefined, "device"],
  ]);
  expect(opened).toEqual(["https://auth.openai.com/codex/device"]);
});
