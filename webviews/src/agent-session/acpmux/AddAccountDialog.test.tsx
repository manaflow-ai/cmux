// Add account asks for no id or folder (Leo, 2026-11-05, on the old sheet's raw Account ID and Login
// folder fields): it offers the ways to add and fills in the rest.
import { afterEach, expect, test } from "bun:test";
import { settleReact } from "../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { AddAccountDialog, AddAccountPanel } from "./AddAccountDialog";
import { accountIdFor } from "./addAccountDialogModel";
import type { NewChatAccount } from "./chatAccounts";
import { ACCOUNT_ACTIONS, type AccountRunParams, type SignInStartWire } from "../../pages/shared/signIn/accountSignIn";
import type { AccountSignInTransport } from "../../pages/shared/signIn/useAccountSignIn";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "KeyboardEvent",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

type Extra = Partial<
  Pick<Parameters<typeof AddAccountDialog>[0], "signIn" | "logIn" | "harnessName" | "onClose" | "onAdded">
>;

async function render(
  family: string,
  added: NewChatAccount[],
  existing: string[] = [],
  refusal?: string,
  extra: Extra = {},
) {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of KEYS) if (!saved.has(key)) saved.set(key, scope[key]);
  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () => {
    root!.render(
      <AddAccountDialog
        family={family}
        existing={existing}
        add={async (account) => {
          added.push(account);
          if (refusal) throw new Error(refusal);
        }}
        onClose={() => undefined}
        onAdded={() => undefined}
        {...extra}
      />,
    );
  });
  return dom.window.document.querySelector<HTMLElement>(".acpmux-add-account")!;
}

/// The inline panel the model picker draws (AddAccountPanel), with the props a test names.
async function renderPanel(
  family: string,
  added: NewChatAccount[],
  extra: Partial<Parameters<typeof AddAccountPanel>[0]> = {},
) {
  await render(family, added);
  act(() => root?.unmount());
  root = createRoot(dom!.window.document.getElementById("root")!);
  await act(async () => {
    root!.render(
      <AddAccountPanel
        variant="inline"
        family={family}
        add={async (account) => {
          added.push(account);
        }}
        onClose={() => undefined}
        onAdded={() => undefined}
        {...extra}
      />,
    );
  });
  return dom!.window.document.querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
}

const submit = (dialog: HTMLElement) =>
  act(async () => {
    dialog.querySelector("form")!.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });

test("an id comes from the name and never takes one a route has", () => {
  expect(accountIdFor("Work login", "x", [])).toBe("work-login");
  expect(accountIdFor("", "ChatGPT 2", [])).toBe("chatgpt-2");
  expect(accountIdFor("Work", "x", ["work", "work-2"])).toBe("work-3");
  expect(accountIdFor("日本", "", [])).toBe("account");
  // A built-in route's id is never taken: a route file of that id would replace it.
  expect(accountIdFor("Codex login", "x", [])).toBe("codex-login-2");
  expect(accountIdFor("cmux", "x", [])).toBe("cmux-2");
});

test("a ChatGPT account offers sign-in, the account already on this Mac, and an API key", async () => {
  const added: NewChatAccount[] = [];
  const dialog = await render("codex", added, ["chatgpt-2"]);
  expect(dialog.querySelector("h2")?.textContent).toBe("Add a ChatGPT account");
  const ways = [...dialog.querySelectorAll(".acpmux-add-account-way strong")].map((node) => node.textContent);
  expect(ways).toEqual(["Sign in with ChatGPT", "Use the account already on this Mac", "Use an API key"]);
  expect(dialog.textContent).toContain("Connect a separate account in your browser");
  expect(dialog.textContent).toContain("Keeps the sign-in Codex CLI already has here");
  // No "CLI login" and no secret reference anywhere a person reads.
  expect(dialog.textContent).not.toContain("CLI login");
  expect(dialog.textContent).not.toContain("keychain:");
  expect(dialog.querySelector('input[name="id"], input[name="accountHome"]')).toBeNull();
  // The default new login skips the number a route already has, and gets its own folder.
  await submit(dialog);
  expect(added).toEqual([
    {
      id: "chatgpt-3",
      kind: "direct-subscription",
      family: "codex",
      name: "ChatGPT 3",
      accountHome: "~/.cmux/accounts/chatgpt-3",
      shadow: true,
    },
  ]);
});

test("the CLI's own login adds a route with no folder of its own", async () => {
  const added: NewChatAccount[] = [];
  const dialog = await render("codex", added);
  const cli = dialog.querySelectorAll<HTMLInputElement>('input[type="radio"]')[1]!;
  await act(async () => cli.click());
  await submit(dialog);
  expect(added).toEqual([
    { id: "codex-cli-login", kind: "direct-subscription", family: "codex", name: "Codex CLI login" },
  ]);
});

test("the buttons are the shared controls, not bare buttons", async () => {
  const dialog = await render("claude", []);
  const buttons = [...dialog.querySelectorAll<HTMLButtonElement>("footer button")];
  expect(buttons.map((button) => button.dataset.variant)).toEqual(["subtle", "solid"]);
  for (const button of buttons) expect([...button.classList]).toEqual(expect.arrayContaining(["ui-button", "ui-btn"]));
});

test("an unavailable submit looks unavailable", async () => {
  const dialog = await render("claude", []);
  await pickToken(dialog);
  const submit = dialog.querySelector<HTMLButtonElement>('footer button[type="submit"]')!;
  expect(submit.disabled).toBe(true);
  expect(submit.hasAttribute("data-disabled")).toBe(true);
});

async function typeInto(input: HTMLInputElement, value: string) {
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, value);
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
}

async function pickToken(dialog: HTMLElement) {
  const ways = [...dialog.querySelectorAll<HTMLInputElement>('input[type="radio"]')];
  const token = ways.find((input) => input.value === "token")!;
  await act(async () => token.click());
  return dialog.querySelector<HTMLInputElement>('input[name="token"]')!;
}

// cmux#59852: a Claude account can be a `claude setup-token` token, as Settings > Cloud takes one.
test("a Claude account offers a setup token beside the logins and an API key; Codex does not", async () => {
  const claude = await render("claude", []);
  const ways = [...claude.querySelectorAll(".acpmux-add-account-way strong")].map((node) => node.textContent);
  expect(ways).toEqual([
    "Sign in with Claude",
    "Use the account already on this Mac",
    "Use a Claude setup token",
    "Use an API key",
  ]);
  act(() => root?.unmount());
  root = undefined;
  const codex = await render("codex", []);
  expect(codex.querySelector('input[value="token"]')).toBeNull();
});

test("the token way shows the command to run and keeps Add account off until a setup token is pasted", async () => {
  const added: NewChatAccount[] = [];
  const dialog = await render("claude", added);
  const field = await pickToken(dialog);
  expect(field.type).toBe("password");
  expect(dialog.querySelector("code")?.textContent).toBe("claude setup-token");
  const button = dialog.querySelector<HTMLButtonElement>('footer button[type="submit"]')!;
  expect(button.disabled).toBe(true);
  await typeInto(field, "sk-ant-api03-not-a-token");
  expect(field.getAttribute("aria-invalid")).toBe("true");
  expect(dialog.querySelector('[role="alert"]')?.textContent).toContain("isn’t a Claude setup token");
  expect(button.disabled).toBe(true);
  await submit(dialog);
  expect(added).toEqual([]);
});

test("a pasted token loses every whitespace character and is added as a claude-token account", async () => {
  const added: NewChatAccount[] = [];
  const dialog = await render("claude", added);
  const field = await pickToken(dialog);
  await typeInto(field, " sk-ant-oat01-ab\n  cd\t\u00a0ef\u200b \r\n");
  expect(field.value).toBe("sk-ant-oat01-abcdef");
  expect(dialog.querySelector('[role="alert"]')).toBeNull();
  await submit(dialog);
  expect(added).toEqual([
    {
      id: "claude-setup-token",
      kind: "claude-token",
      family: "claude",
      name: "Claude setup token",
      secret: "sk-ant-oat01-abcdef",
    },
  ]);
});

test("a refused token shows the host's reason and leaves the dialog open", async () => {
  const added: NewChatAccount[] = [];
  const dialog = await render("claude", added, [], "The token could not be stored in the Keychain.");
  await typeInto(await pickToken(dialog), "sk-ant-oat01-abc");
  await submit(dialog);
  expect(added).toHaveLength(1);
  expect(dialog.querySelector('[role="alert"]')?.textContent).toContain(
    "The token could not be stored in the Keychain.",
  );
  expect(dialog.querySelector<HTMLButtonElement>('footer button[type="submit"]')!.disabled).toBe(false);
});

// cmux#68911: Add account on a one-login CLI (Antigravity's `agy`, Gemini CLI, Copilot, OpenCode)
// offered "Use the agy login on this Mac", which added a route to the login the harness already ran
// on and nothing happened. It now runs the CLI's own sign-in, and says why when it cannot.
test("a one-login CLI's Add account runs its own sign-in and adds no route", async () => {
  const added: NewChatAccount[] = [];
  const runs: string[] = [];
  let closed = 0;
  const dialog = await render("antigravity", added, [], undefined, {
    harnessName: "Antigravity",
    logIn: async () => (runs.push("login"), "opened"),
    onClose: () => closed++,
  });
  const ways = [...dialog.querySelectorAll(".acpmux-add-account-way strong")].map((node) => node.textContent);
  expect(ways).toEqual(["Sign in with Antigravity", "Use an API key"]);
  expect(dialog.querySelector('input[name="name"]')).toBeNull();
  expect(dialog.querySelector('button[type="submit"]')?.textContent).toContain("Sign In");
  await submit(dialog);
  expect(runs).toEqual(["login"]);
  expect(added).toEqual([]);
  expect(closed).toBe(1);
});

test("Antigravity's Add account signs in in place with Google, no terminal tab", async () => {
  const added: NewChatAccount[] = [];
  const runs: AccountRunParams[] = [];
  const terminal: string[] = [];
  const signIn = {
    run: async (params: AccountRunParams) => {
      runs.push(params);
      if (params.action === ACCOUNT_ACTIONS.start)
        return {
          ok: true as const,
          value: {
            signIn: {
              account: "antigravity",
              loginId: "login-g",
              url: "https://accounts.google.com/o/oauth2/auth",
              needsCode: true,
              expiresAtMs: Date.now() + 60_000,
              added: false,
            },
          },
        };
      return { ok: true as const, value: {} };
    },
  };
  const dialog = await render("antigravity", added, [], undefined, {
    harnessName: "Antigravity",
    signIn,
    logIn: async () => (terminal.push("login"), "opened"),
  });
  expect(dialog.textContent).toContain("Opens Google sign-in in your default browser");
  await submit(dialog);
  await settleReact();
  expect(runs[0]).toMatchObject({ action: ACCOUNT_ACTIONS.start, family: "antigravity" });
  expect(terminal).toEqual([]);
  expect(added).toEqual([]);
  expect(dialog.querySelector('[data-testid="add-account-signin"] input')).not.toBeNull();
});

test("a sign-in with no login command or no terminal says so in the sheet", async () => {
  const none = await render("gemini", [], [], undefined, { harnessName: "Gemini CLI", logIn: async () => "none" });
  await submit(none);
  expect(none.querySelector('[role="alert"]')?.textContent).toContain(
    "Sign in to Gemini CLI in a terminal, then check again.",
  );
  act(() => root?.unmount());
  root = undefined;
  const refused = await render("copilot", [], [], undefined, { harnessName: "Copilot", logIn: async () => "refused" });
  await submit(refused);
  expect(refused.querySelector('[role="alert"]')?.textContent).toContain("couldn’t open a terminal");
});

// cmux#68911: Sign in with Claude wrote a route to an empty folder nobody signed in to. It now runs
// the daemon's own sign-in, and the account is added (listed) only once that finished.
test("a new Claude login signs in in place and is added only once signed in", async () => {
  const added: NewChatAccount[] = [];
  const runs: AccountRunParams[] = [];
  let done = 0;
  const signIn = {
    run: async (params: AccountRunParams) => {
      runs.push(params);
      if (params.action === ACCOUNT_ACTIONS.start)
        return {
          ok: true as const,
          value: {
            signIn: {
              account: "claude-2",
              loginId: "login-1",
              url: "https://claude.ai/oauth/authorize",
              needsCode: true,
              expiresAtMs: Date.now() + 60_000,
              added: true,
            },
          },
        };
      return { ok: true as const, value: { finished: { signedIn: true, account: "claude-2" } } };
    },
  };
  const dialog = await render("claude", added, [], undefined, { signIn, onAdded: () => done++ });
  await submit(dialog);
  expect(runs[0]).toMatchObject({ action: ACCOUNT_ACTIONS.start, family: "claude", name: "Claude 2" });
  // The paste card replaces the form; no route was written.
  expect(dialog.querySelector('[data-testid="add-account-signin"]')).not.toBeNull();
  expect(added).toEqual([]);
  expect(done).toBe(0);
  const field = dialog.querySelector<HTMLInputElement>('[data-testid="add-account-signin"] input')!;
  await typeInto(field, "pasted-code");
  await act(async () => {
    field.closest("form")!.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await settleReact();
  expect(runs.at(-1)).toMatchObject({ action: ACCOUNT_ACTIONS.finish, loginId: "login-1", code: "pasted-code" });
  expect(done).toBe(1);
});

test("a refused Claude sign-in shows its failure, never nothing", async () => {
  const signIn = { run: async () => ({ ok: false as const, error: { reason: "cli_missing" } }) };
  const dialog = await render("claude", [], [], undefined, { signIn });
  await submit(dialog);
  const card = dialog.querySelector('[data-testid="add-account-signin"]');
  expect(card?.textContent).toContain("Claude Code");
});

test("AddAccountPanel reports pending=true while in-place OAuth session is running, passes newRouteId on completion, and clears pending on cancel", async () => {
  const { AddAccountPanel } = await import("./AddAccountDialog");
  const pendingStates: boolean[] = [];
  const addedIds: (string | undefined)[] = [];
  const signIn = {
    run: async (params: AccountRunParams) => {
      if (params.action === ACCOUNT_ACTIONS.start)
        return {
          ok: true as const,
          value: {
            signIn: {
              account: "claude-2",
              loginId: "login-9",
              url: "https://claude.ai/oauth/authorize",
              needsCode: true,
              expiresAtMs: Date.now() + 60_000,
              added: true,
            },
          },
        };
      if (params.action === ACCOUNT_ACTIONS.finish)
        return { ok: true as const, value: { finished: { signedIn: true, account: "claude-2" } } };
      return { ok: true as const, value: {} };
    },
  };
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of KEYS) if (!saved.has(key)) saved.set(key, scope[key]);
  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () => {
    root!.render(
      <AddAccountPanel
        family="claude"
        signIn={signIn}
        add={async () => {}}
        onClose={() => {}}
        onAdded={(routeId) => {
          addedIds.push(routeId);
        }}
        onPendingChange={(busy) => pendingStates.push(busy)}
      />,
    );
  });
  const panel = dom.window.document.querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
  await submit(panel);
  expect(pendingStates.at(-1)).toBe(true);
  // Canceling returns to the form and clears pending so the popover can dismiss again.
  const backBtn = panel.querySelector<HTMLButtonElement>(".acpmux-add-account-back")!;
  await act(async () => backBtn.click());
  expect(pendingStates.at(-1)).toBe(false);

  // Re-submit and finish OAuth -> onAdded receives the new route id.
  await submit(panel);
  const codeField = panel.querySelector<HTMLInputElement>('[data-testid="add-account-signin"] input')!;
  await typeInto(codeField, "auth-code");
  await act(async () => {
    codeField.closest("form")!.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await settleReact();
  expect(addedIds).toEqual(["claude-2"]);
});

test("AddAccountPanel resets sending lock when add throws synchronously so retry works and passes route id", async () => {
  let attempts = 0;
  const addedIds: (string | undefined)[] = [];
  const dialog = await render("codex", [], [], undefined, {
    onAdded: (routeId) => {
      addedIds.push(routeId);
    },
  });
  act(() => root?.unmount());
  root = undefined;

  const { AddAccountPanel } = await import("./AddAccountDialog");
  root = createRoot(dom!.window.document.getElementById("root")!);
  await act(async () => {
    root!.render(
      <AddAccountPanel
        family="codex"
        add={(account) => {
          attempts += 1;
          if (attempts === 1) throw new Error("boom");
          return Promise.resolve().then(() => {
            expect(account.id).toBe("chatgpt-2");
          });
        }}
        onClose={() => {}}
        onAdded={(routeId) => {
          addedIds.push(routeId);
        }}
      />,
    );
  });
  expect(dialog).not.toBeNull();
  const panel = dom!.window.document.querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
  await submit(panel);
  expect(panel.querySelector('[role="alert"]')?.textContent).toContain("boom");
  await submit(panel);
  await settleReact();
  expect(attempts).toBe(2);
  expect(addedIds).toEqual(["chatgpt-2"]);
});

/// A transport that records each step and answers a start with `start` (accountSignIn.ts's wire).
function recording(runs: AccountRunParams[], start: Record<string, unknown>): AccountSignInTransport {
  return {
    run: async (params: AccountRunParams) => {
      runs.push(params);
      if (params.action === ACCOUNT_ACTIONS.start)
        return {
          ok: true as const,
          value: { signIn: { loginId: "login-x", expiresAtMs: Date.now() + 60_000, ...start } as SignInStartWire },
        };
      return { ok: true as const, value: {} };
    },
  };
}

// Codex: Sign in with ChatGPT in the browser first (an org can turn device codes off), and its
// one-time code as the second way, as Settings > Models offers them.
test("Codex offers its one-time code beside the browser sign-in, and each asks the daemon for its own flow", async () => {
  const runs: AccountRunParams[] = [];
  const signIn = recording(runs, {
    account: "chatgpt-2",
    url: "https://auth.openai.com/codex/device",
    userCode: "ABCD-1234",
  });
  const dialog = await render("codex", [], [], undefined, { signIn });
  const ways = [...dialog.querySelectorAll(".acpmux-add-account-way strong")].map((node) => node.textContent);
  expect(ways).toEqual([
    "Sign in with ChatGPT",
    "Use a code instead",
    "Use the account already on this Mac",
    "Use an API key",
  ]);
  await submit(dialog);
  expect(runs[0]).toMatchObject({ action: ACCOUNT_ACTIONS.start, family: "codex", flow: "browser" });
  act(() => root?.unmount());
  root = undefined;
  const again: AccountRunParams[] = [];
  const second = await render("codex", [], [], undefined, {
    signIn: recording(again, {
      account: "chatgpt-2",
      url: "https://auth.openai.com/codex/device",
      userCode: "ABCD-1234",
    }),
  });
  const code = [...second.querySelectorAll<HTMLInputElement>('input[type="radio"]')].find(
    (input) => input.value === "code",
  )!;
  await act(async () => code.click());
  expect(second.querySelector('footer button[type="submit"]')?.textContent).toContain("Get a code");
  await submit(second);
  expect(again[0]).toMatchObject({ action: ACCOUNT_ACTIONS.start, family: "codex", flow: "device", name: "ChatGPT 2" });
});

// The page hands acpmux only a key's reference, never the key: an API key is pasted in Settings >
// Models, which keeps it in the Keychain. No "keychain:NAME" field a person has nothing to type in.
test("a Claude or Codex API key is pasted right here, without whitespace, and added as a key account", async () => {
  for (const family of ["claude", "codex"]) {
    const added: NewChatAccount[] = [];
    let settings = 0;
    const panel = await renderPanel(family, added, { openSettings: () => settings++ });
    const key = [...panel.querySelectorAll<HTMLInputElement>('input[type="radio"]')].find(
      (input) => input.value === "key",
    )!;
    await act(async () => key.click());
    const field = panel.querySelector<HTMLInputElement>('input[name="apiKey"]')!;
    expect(field.type).toBe("password");
    const save = () => panel.querySelector<HTMLButtonElement>('footer button[type="submit"]')!;
    expect(save().textContent).toBe("Save");
    expect(save().disabled).toBe(true);
    await typeInto(field, " sk-live-123\n456 ");
    expect(save().disabled).toBe(false);
    await act(async () => {
      panel.querySelector("form")!.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(settings).toBe(0);
    expect(added).toHaveLength(1);
    expect(added[0]).toMatchObject({ kind: "direct-api-key", family, secret: "sk-live-123456" });
    // The key never shows in the panel's markup.
    expect(panel.innerHTML).not.toContain("sk-live-123456");
  }
});

// A CLI with one login of its own (Grok, Cursor, OpenCode, Gemini) signs in with its own card here:
// the page, Copy link, a device code or an API key, as a chat's card does, never a terminal tab.
test("a one-login CLI with its own card here signs in in the panel, not a terminal", async () => {
  const terminal: string[] = [];
  const steps: string[] = [];
  const machineSignIn = {
    agent: "grok" as const,
    start: async () => {
      steps.push("start");
      return {
        loginId: "login-g",
        url: "https://accounts.x.ai/device",
        userCode: "WXYZ-9876",
        needsCode: false,
        expiresAtMs: Date.now() + 60_000,
      } as never;
    },
    open: () => undefined,
    openOnMachine: async () => false,
    finish: async () => true,
    apiKey: async () => true,
    gateway: async () => false,
    cancel: () => undefined,
    reserve: async () => undefined,
    resend: async () => {},
  };
  const panel = await renderPanel("grok", [], {
    harnessName: "Grok",
    machineSignIn: machineSignIn as never,
    logIn: async () => (terminal.push("login"), "opened"),
  });
  const card = panel.querySelector('[data-testid="add-account-agent-card"]');
  expect(card).not.toBeNull();
  // The card's own buttons are the panel's: no second Sign In, and no form around the card's forms.
  expect(panel.querySelector('footer button[type="submit"]')).toBeNull();
  expect(card!.closest("form")).toBeNull();
  const start = [...card!.querySelectorAll<HTMLButtonElement>("button")].find((node) =>
    /Grok|Sign in/i.test(node.textContent ?? ""),
  )!;
  await act(async () => start.click());
  await settleReact();
  expect(steps).toEqual(["start"]);
  expect(terminal).toEqual([]);
});

// SuperGrok's, Copilot's and Kimi's device codes and OpenRouter's page run in Settings > Models: with
// no sign-in of the agent's own here, the panel says so and goes there, not to a terminal.
test("Copilot's Add account continues in Settings > Models, never a terminal", async () => {
  const terminal: string[] = [];
  let settings = 0;
  const providers: (string | undefined)[] = [];
  const panel = await renderPanel("copilot", [], {
    harnessName: "Copilot",
    openSettings: (provider) => {
      settings++;
      providers.push(provider);
    },
  });
  expect(panel.textContent).toContain("Copilot signs in from Settings > Models.");
  await act(async () => {
    panel.querySelector("form")!.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  expect(settings).toBe(1);
  // Straight onto Copilot's add form in Settings > Models, not the page's top.
  expect(providers).toEqual(["copilot"]);
  expect(terminal).toEqual([]);
});
