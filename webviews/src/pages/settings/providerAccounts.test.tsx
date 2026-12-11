// Agents > Harnesses accounts (acpmux `_acpmux/accounts`): a provider row says whose login it uses
// and its plan, lists every account routing may use with its switch, Add account (Codex and Claude)
// makes a login folder and its sign-in or an API-key account, each row offers Make Default, Rename,
// Sign In / Sign Out and Remove, and a daemon without accounts keeps today's card.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import { agoText, planName } from "./harnesses";
import type { HarnessesState, ProviderAccount } from "./ops";

const restore = installDom();
afterAll(() => restore());
const { renderCard, settle } = await import("./testing");
const { HarnessesCard } = await import("./components/HarnessesCard");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="harnesses"]')!;

const accounts: ProviderAccount[] = [
  {
    id: "codex-login",
    family: "codex",
    name: "ChatGPT",
    home: null,
    defaultHome: "~/.codex",
    shadowOf: null,
    signedIn: true,
    plan: "pro",
    email: "alex@example.com",
    enabled: true,
    builtin: true,
    default: true,
  },
  {
    id: "codex-2",
    family: "codex",
    name: "ChatGPT 2",
    home: "~/.cmux/accounts/codex-2",
    defaultHome: "~/.codex",
    shadowOf: "codex-login",
    signedIn: true,
    plan: "plus",
    email: "sam@example.com",
    enabled: false,
    builtin: false,
  },
  {
    id: "claude-login",
    family: "claude",
    name: "Claude",
    home: null,
    defaultHome: "~/.claude",
    shadowOf: null,
    signedIn: false,
    plan: null,
    email: null,
    enabled: true,
    builtin: true,
  },
];

async function withAccounts(extra: Partial<HarnessesState> = {}) {
  const page = await renderCard(<HarnessesCard />);
  await settle();
  await act(async () => page.provider.setHarnesses({ ...page.provider.harnesses, accounts, ...extra }));
  await settle();
  return page;
}

test("a provider row says whose login it uses and its plan; each account shows who, plan, folder and its switch", async () => {
  const page = await withAccounts();
  const codex = card(page.container).querySelector<HTMLElement>('[data-harness="codex"]')!;
  expect(codex.querySelector("[data-harness-account-auth]")?.textContent).toBe("Authenticated · ChatGPT Pro 200");
  const rows = [...codex.querySelectorAll<HTMLElement>("[data-account]")];
  expect(rows.map((row) => row.dataset.account)).toEqual(["codex-login", "codex-2"]);
  expect(rows[0]!.querySelector(".harness-account-name")?.textContent).toContain("alex@example.com");
  expect(rows[0]!.querySelector("[data-account-auth]")?.textContent).toBe("Authenticated · ChatGPT Pro 200");
  expect(rows[0]!.querySelector("[data-account-folder]")?.textContent).toBe("Login folder ~/.codex");
  // A shadow home names the folder whose settings and chats it shares (here by the account's id).
  expect(rows[1]!.querySelector("[data-account-folder]")?.textContent).toBe(
    "~/.cmux/accounts/codex-2 · Shares settings and chats with ~/.codex",
  );
  expect(rows[1]!.querySelector('[role="switch"]')?.getAttribute("aria-checked")).toBe("false");
  expect(codex.querySelector('[data-account-action="add"]')).not.toBeNull();
  // No account is marked Default and none offers Make Default: new chats start on the account last
  // picked in the model picker. Only an added account is removable.
  expect(card(page.container).querySelector("[data-account-default]")).toBeNull();
  expect(card(page.container).querySelector('[data-account-action="default"]')).toBeNull();
  expect(rows[0]!.querySelector('[data-account-action="remove"]')).toBeNull();
  expect(rows[1]!.querySelector('[data-account-action="remove"]')).not.toBeNull();
  // Signed in: Sign Out, not Sign In.
  expect(rows[1]!.querySelector('[data-account-action="signOut"]')).not.toBeNull();
  expect(rows[1]!.querySelector('[data-account-action="signIn"]')).toBeNull();
  // Claude lists its login, signed out with a Sign In and no Rename (acpmux keeps no file for it),
  // and has Add account too.
  const claude = card(page.container).querySelector<HTMLElement>('[data-harness="claude"]')!;
  expect(claude.querySelector("[data-harness-account-auth]")?.textContent).toBe("Not signed in");
  expect(claude.querySelector('[data-account="claude-login"] [data-account-action="signIn"]')).not.toBeNull();
  expect(claude.querySelector('[data-account="claude-login"] [data-account-action="rename"]')).toBeNull();
  expect(claude.querySelector('[data-account-action="add"]')).not.toBeNull();
  // A harness of no account family lists none.
  expect(card(page.container).querySelector('[data-harness="aider"] [data-harness-accounts]')).toBeNull();
  page.unmount();
});

test("the switch asks the host to let routing use the account, and Add account then Sign In run for Codex", async () => {
  const page = await withAccounts();
  const codex = () => card(page.container).querySelector<HTMLElement>('[data-harness="codex"]')!;
  await act(async () => codex().querySelector<HTMLElement>('[data-account="codex-2"] [role="switch"]')!.click());
  await settle();
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountEnable", account: "codex-2", on: true });
  expect(codex().querySelector('[data-account="codex-2"] [role="switch"]')?.getAttribute("aria-checked")).toBe("true");
  await act(async () => codex().querySelector<HTMLButtonElement>('[data-account-action="add"]')!.click());
  await settle();
  await act(async () => codex().querySelector<HTMLButtonElement>('[data-account-action="addConfirm"]')!.click());
  await settle();
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountAdd", family: "codex", way: "new" });
  expect(codex().querySelector("[data-account-add]")).toBeNull();
  const added = codex().querySelector<HTMLElement>('[data-account="codex-3"]')!;
  expect(added.textContent).toContain("ChatGPT 3");
  expect(added.querySelector("[data-account-auth]")?.textContent).toBe("Not signed in");
  await act(async () => added.querySelector<HTMLButtonElement>('[data-account-action="signIn"]')!.click());
  await settle();
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountSignIn", account: "codex-3" });
  page.unmount();
});

test("an account whose usage was read at rest shows its 5-hour and weekly limits in the plan usage card", async () => {
  const usage = {
    windows: [
      { id: "session", usedPercent: 22, windowMins: 300 },
      { id: "weekly", usedPercent: 41, windowMins: 10080 },
    ],
    plan: "pro",
  };
  const page = await withAccounts({
    accounts: accounts.map((account) => (account.id === "codex-login" ? { ...account, usage } : account)),
  });
  const codex = card(page.container).querySelector<HTMLElement>('[data-harness="codex"]')!;
  const read = codex.querySelector<HTMLElement>('[data-account="codex-login"] [data-account-usage]')!;
  const windows = [...read.querySelectorAll<HTMLElement>(".acpmux-plan-usage-window")];
  expect(windows.map((w) => w.querySelector(".acpmux-plan-usage-value")?.textContent)).toEqual(["22%", "41%"]);
  expect([...read.querySelectorAll("progress")].map((bar) => bar.getAttribute("value"))).toEqual(["22", "41"]);
  // Settings has no pane browser: the card's usage-page link is left out.
  expect(read.querySelector(".acpmux-plan-usage-link")).toBeNull();
  // An account with no usage read (not signed in, Claude, a keychain login) shows no card.
  expect(codex.querySelector('[data-account="codex-2"] [data-account-usage]')).toBeNull();
  page.unmount();
});

test("Claude's Add account takes an API key by its reference, with the name typed", async () => {
  const page = await withAccounts();
  const claude = () => card(page.container).querySelector<HTMLElement>('[data-harness="claude"]')!;
  await act(async () => claude().querySelector<HTMLButtonElement>('[data-account-action="add"]')!.click());
  await settle();
  const form = claude().querySelector<HTMLElement>('[data-account-add="claude"]')!;
  const select = form.querySelector<HTMLSelectElement>("select")!;
  expect([...select.options].map((option) => option.textContent)).toEqual([
    "Sign in with a new Claude login",
    "Use an API key",
  ]);
  await act(async () => {
    select.value = "key";
    select.dispatchEvent(new Event("change", { bubbles: true }));
  });
  await settle();
  const confirm = () => claude().querySelector<HTMLButtonElement>('[data-account-action="addConfirm"]')!;
  expect(confirm().disabled).toBe(true);
  const [name, secret] = [...claude().querySelectorAll<HTMLInputElement>("[data-account-add] input")];
  await act(async () => {
    typeInto(name!, "Work key");
    typeInto(secret!, "keychain:anthropic-work");
  });
  await settle();
  await act(async () => confirm().click());
  await settle();
  expect(page.provider.harnessRuns.at(-1)).toEqual({
    action: "accountAdd",
    family: "claude",
    way: "key",
    name: "Work key",
    secret: "keychain:anthropic-work",
  });
  const added = claude().querySelector<HTMLElement>('[data-account="claude-2"]')!;
  expect(added.querySelector("[data-account-auth]")?.textContent).toBe("Authenticated · API key");
  expect(added.querySelector("[data-account-folder]")).toBeNull();
  expect(added.querySelector('[data-account-action="signOut"]')).toBeNull();
  // Remove sends on the click, with no question first.
  await act(async () => added.querySelector<HTMLButtonElement>('[data-account-action="remove"]')!.click());
  await settle();
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountRemove", account: "claude-2" });
  page.unmount();
});

test("Rename, Sign Out and Remove each ask the host for their account", async () => {
  const page = await withAccounts();
  const row = () => card(page.container).querySelector<HTMLElement>('[data-account="codex-2"]')!;
  const press = async (action: string) => {
    await act(async () => row().querySelector<HTMLButtonElement>(`[data-account-action="${action}"]`)!.click());
    await settle();
  };
  await press("rename");
  const input = row().querySelector<HTMLInputElement>("[data-account-rename] input")!;
  expect(input.value).toBe("ChatGPT 2");
  await act(async () => typeInto(input, "Work"));
  await act(async () => row().querySelector<HTMLFormElement>("[data-account-rename]")!.requestSubmit());
  await settle();
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountRename", account: "codex-2", name: "Work" });
  expect(row().querySelector(".harness-account-name")?.textContent).toContain("Work");
  await press("signOut");
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountSignOut", account: "codex-2" });
  // Remove sends on the click: the login folder and the CLI's own sign-in stay, so nothing asks.
  await press("remove");
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountRemove", account: "codex-2" });
  expect(card(page.container).querySelector('[data-account="codex-2"]')).toBeNull();
  page.unmount();
});

test("a signed-out account shows no usage, even one read before its sign-out", async () => {
  const usage = { windows: [{ id: "session", usedPercent: 50, windowMins: 300 }], plan: "plus" };
  const page = await withAccounts({
    accounts: accounts.map((account) => (account.id === "codex-2" ? { ...account, usage, signedIn: false } : account)),
  });
  expect(card(page.container).querySelector('[data-account="codex-2"] [data-account-usage]')).toBeNull();
  page.unmount();
});

test("coming back to Settings asks the host to read back an account's sign-in or sign-out", async () => {
  const page = await withAccounts();
  await act(async () => {
    window.dispatchEvent(new Event("focus"));
  });
  await settle();
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "focus" });
  page.unmount();
});

/** Sets a controlled input's value the way typing does (React tracks the native setter). */
function typeInto(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
  setter.call(input, value);
  input.dispatchEvent(new Event("input", { bubbles: true }));
}

test("a daemon without accounts keeps today's card: no account lines, lists or Add account", async () => {
  const page = await renderCard(<HarnessesCard />);
  await settle();
  expect(page.provider.harnesses.accounts).toBeUndefined();
  expect(card(page.container).querySelector("[data-harness-account-auth]")).toBeNull();
  expect(card(page.container).querySelector("[data-harness-accounts]")).toBeNull();
  expect(card(page.container).querySelector("[data-harnesses-checked]")).toBeNull();
  page.unmount();
});

test("the header says when acpmux last checked", async () => {
  const page = await withAccounts({
    harnesses: page0().map((row, index) => ({ ...row, checkedAt: Date.now() - (index + 54) * 60_000 })),
  });
  expect(card(page.container).querySelector("[data-harnesses-checked]")?.textContent).toMatch(/^Checked 54 min/);
  page.unmount();
});

test("plans read as their product names for every provider, unknown ids as words, names as given; under a minute is just now", () => {
  expect(planName("codex", "pro")).toBe("ChatGPT Pro 200");
  expect(planName("codex", "prolite")).toBe("ChatGPT Pro 100");
  expect(planName("codex", "PROLITE")).toBe("ChatGPT Pro 100");
  expect(planName("codex", "team")).toBe("ChatGPT Business");
  expect(planName("codex", "some_new_plan")).toBe("ChatGPT Some New Plan");
  expect(planName("claude", "claude_team")).toBe("Claude Team");
  expect(planName("claude", "team_tier_1")).toBe("Claude Team Premium");
  expect(planName("antigravity", "g1-pro-tier")).toBe("Google AI Pro");
  expect(planName("copilot", "individual_pro")).toBe("Copilot Pro+");
  expect(planName("cursor", "unified_pro_plus")).toBe("Cursor Pro+");
  expect(planName("grok", "SUPERGROK_HEAVY")).toBe("SuperGrok Heavy");
  expect(planName("kimi", "LEVEL_BASIC")).toBe("Kimi Moderato");
  expect(planName("kimi", "LEVEL_NEW")).toBe("Kimi New");
  expect(planName("claude", "max")).toBe("Claude Max");
  expect(planName("claude", "max_5x")).toBe("Claude Max");
  expect(planName("claude", "ultra")).toBe("Claude Ultra");
  expect(planName("claude", "max_20x")).toBe("Claude Ultra");
  expect(planName("claude", "default_claude_max_20x")).toBe("Claude Ultra");
  expect(planName("codex", "ChatGPT Pro 20x")).toBe("ChatGPT Pro 20x");
  expect(planName("codex", null)).toBeNull();
  expect(agoText(1_000_000, 1_030_000, "en")).toBeNull();
  expect(agoText(0, 3 * 3_600_000, "en")).toBe("3 hr. ago");
});

function page0(): HarnessesState["harnesses"] {
  return [
    { id: "claude", name: null, kind: "claude-stdio", source: "path", problem: null },
    { id: "codex", name: null, kind: "acp", source: "path", problem: null },
  ];
}

// Feature map `usage-per-account` (Leo, 2026-11-23): "a hover line names the last miss cause".
test("an account's usage hover names its last prompt cache miss and its cause, and a cause it does not know reads as unknown", async () => {
  const { cacheMissLine } = await import("./components/ProviderAccounts");
  const at = Date.UTC(2026, 10, 23, 14, 5);
  expect(cacheMissLine({ cause: "expired", at }, "en-US")).toMatch(/^Last prompt cache miss .*: the cache expired$/);
  expect(cacheMissLine({ cause: "model", at }, "en-US")).toEndWith(": the model changed");
  expect(cacheMissLine({ cause: "something-new", at }, "en-US")).toEndWith(": cause unknown");
  expect(cacheMissLine({ cause: "expired", at: 0 })).toBeUndefined();
  expect(cacheMissLine(undefined)).toBeUndefined();
});
