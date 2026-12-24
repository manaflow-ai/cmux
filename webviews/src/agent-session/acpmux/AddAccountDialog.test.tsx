// Add account asks for no id or folder (Leo, 2026-11-05, on the old sheet's raw Account ID and Login
// folder fields): it offers the ways to add and fills in the rest.
import { afterEach, expect, test } from "bun:test";
import { settleReact } from "../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { AddAccountDialog } from "./AddAccountDialog";
import { accountIdFor } from "./addAccountDialogModel";
import type { NewChatAccount } from "./chatAccounts";
import { ACCOUNT_ACTIONS, type AccountRunParams } from "../../pages/shared/signIn/accountSignIn";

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

test("a ChatGPT account offers sign-in, the Codex CLI login found on this Mac, and an API key", async () => {
  const added: NewChatAccount[] = [];
  const dialog = await render("codex", added, ["chatgpt-2"]);
  expect(dialog.querySelector("h2")?.textContent).toBe("Add a ChatGPT account");
  const ways = [...dialog.querySelectorAll(".acpmux-add-account-way strong")].map((node) => node.textContent);
  expect(ways).toEqual(["Sign in with ChatGPT", "Use the Codex CLI login on this Mac", "Use an API key"]);
  expect(dialog.textContent).toContain("Connect a separate account in your browser");
  expect(dialog.textContent).toContain("Reuse your existing CLI sign-in");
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
  const dialog = await render("codex", []);
  const key = dialog.querySelectorAll<HTMLInputElement>('input[type="radio"]')[2]!;
  await act(async () => key.click());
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
    "Use the Claude Code login on this Mac",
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

// cmux#68911: Add account on a one-login CLI (Gemini CLI, Copilot, OpenCode)
// offered "Use the CLI login on this Mac", which added a route to the login the harness already ran
// on and nothing happened. It now runs the CLI's own sign-in, and says why when it cannot.
test("a one-login CLI's Add account runs its own sign-in and adds no route", async () => {
  const added: NewChatAccount[] = [];
  const runs: string[] = [];
  let closed = 0;
  const dialog = await render("gemini", added, [], undefined, {
    harnessName: "Gemini CLI",
    logIn: async () => (runs.push("login"), "opened"),
    onClose: () => closed++,
  });
  const ways = [...dialog.querySelectorAll(".acpmux-add-account-way strong")].map((node) => node.textContent);
  expect(ways).toEqual(["Sign in with Gemini CLI", "Use an API key"]);
  expect(dialog.querySelector('input[name="name"]')).toBeNull();
  expect(dialog.querySelector('button[type="submit"]')?.textContent).toContain("Sign In");
  await submit(dialog);
  expect(runs).toEqual(["login"]);
  expect(added).toEqual([]);
  expect(closed).toBe(1);
});

test("Antigravity's Add account adds a new isolated account in place with Google, no terminal tab", async () => {
  const { localAccountSignIn } = await import("./localAccountSignIn");
  const added: NewChatAccount[] = [];
  const calls: unknown[][] = [];
  const opened: string[] = [];
  const terminal: string[] = [];
  const googleUrl = "https://accounts.google.com/o/oauth2/auth";
  const signIn = localAccountSignIn({
    client: () => ({
      accountSignInStart: async (...args) => {
        calls.push(["start", ...args]);
        return {
          account: "antigravity-2",
          loginId: "login-g",
          url: googleUrl,
          needsCode: true,
          expiresAtMs: Date.now() + 60_000,
          added: true,
        };
      },
      accountSignInFinish: async (...args) => {
        calls.push(["finish", ...args]);
        return { signedIn: true, account: "antigravity-2" };
      },
      accountSignInCancel: async (...args) => {
        calls.push(["cancel", ...args]);
        return {};
      },
    }),
    openURL: (url) => opened.push(url),
  });
  const ids: (string | undefined)[] = [];
  const dialog = await render("antigravity", added, ["antigravity-login"], undefined, {
    harnessName: "Antigravity",
    signIn,
    logIn: async () => (terminal.push("login"), "opened"),
    onAdded: (id) => {
      ids.push(id);
    },
  });
  const ways = [...dialog.querySelectorAll(".acpmux-add-account-way strong")].map((node) => node.textContent);
  expect(ways).toEqual(["Sign in with Antigravity", "Use the Antigravity login on this Mac", "Use an API key"]);
  // Browser sign-in gets the email from OAuth, so it hides the optional label field.
  expect(dialog.querySelector('input[name="name"]')).toBeNull();
  await submit(dialog);
  await settleReact();
  expect(calls).toEqual([["start", "antigravity", undefined, "Antigravity 2"]]);
  expect(opened).toEqual([googleUrl]);
  expect(terminal).toEqual([]);
  expect(added).toEqual([]);
  const input = dialog.querySelector<HTMLInputElement>('[data-testid="add-account-signin"] input')!;
  expect(input).not.toBeNull();
  await typeInto(input, "4/0code");
  await act(async () => {
    input.closest("form")!.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await settleReact();
  expect(ids).toEqual(["antigravity-2"]);
  expect(terminal).toEqual([]);
});

test("Antigravity's one-time code shows a loading state after Continue while the account finishes loading", async () => {
  const { localAccountSignIn } = await import("./localAccountSignIn");
  let resolveFinish!: (value: { signedIn: boolean; account: string }) => void;
  const ids: (string | undefined)[] = [];
  const signIn = localAccountSignIn({
    client: () => ({
      accountSignInStart: async () => ({
        account: "antigravity-2",
        loginId: "login-g-loading",
        url: "https://accounts.google.com/o/oauth2/auth",
        needsCode: true,
        expiresAtMs: Date.now() + 60_000,
        added: true,
      }),
      accountSignInFinish: () =>
        new Promise((resolve) => {
          resolveFinish = resolve;
        }),
      accountSignInCancel: async () => ({}),
    }),
    openURL: () => {},
  });
  const dialog = await render("antigravity", [], ["antigravity-login"], undefined, {
    harnessName: "Antigravity",
    signIn,
    logIn: async () => "opened",
    onAdded: (id) => {
      ids.push(id);
    },
  });
  await submit(dialog);
  await settleReact();
  const codeField = dialog.querySelector<HTMLInputElement>('[data-testid="add-account-signin"] input')!;
  expect(codeField).not.toBeNull();
  await typeInto(codeField, "4/0A-one-time-code");
  const continueBtn = dialog.querySelector<HTMLButtonElement>('[data-sign-in-action="continue"]')!;
  await act(async () => continueBtn.click());
  // While finish is in flight (1-3s), the paste field must not reset to an empty input: show Signing in… with a spinner.
  expect(dialog.querySelector('[data-testid="add-account-signin"] input')).toBeNull();
  expect(dialog.querySelector(".signin-line")?.textContent).toContain("Signing in…");
  expect(dialog.querySelector(".signin-line svg")).not.toBeNull();
  expect(dialog.querySelector<HTMLButtonElement>('[data-sign-in-action="cancel"]')?.disabled).toBe(false);
  expect(ids).toEqual([]);
  await act(async () => resolveFinish({ signedIn: true, account: "antigravity-2" }));
  await settleReact();
  expect(ids).toEqual(["antigravity-2"]);
});

test("Copilot uses its product name and opens the terminal without adding an empty route", async () => {
  const { AddAccountPanel } = await import("./AddAccountDialog");
  await render("copilot", []);
  const events: string[] = [];
  await act(async () => {
    root!.render(
      <AddAccountPanel
        family="copilot"
        harnessName="GitHub Copilot (copilot)"
        logIn={async () => (events.push("login"), "opened")}
        add={async () => {
          events.push("add");
        }}
        onClose={() => events.push("close")}
        onAdded={() => events.push("added")}
      />,
    );
  });
  const panel = dom!.window.document.querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
  expect(panel.querySelector("h2")?.textContent).toBe("Add GitHub Copilot");
  expect(panel.textContent).toContain("Opens GitHub Copilot sign-in in a terminal tab");
  expect(panel.textContent).not.toContain("(copilot)");
  await submit(panel);
  expect(events).toEqual(["login", "close"]);
});

test("Muse Code opens terminal login before health loads, without adding an account route", async () => {
  const { loginFor } = await import("./localAccountSignIn");
  const added: NewChatAccount[] = [];
  const terminals: string[] = [];
  const dialog = await render("muse-code", added, [], undefined, {
    harnessName: "Muse Code (code)",
    logIn: async () => {
      const command = loginFor([], [], "muse-code");
      if (!command) return "none";
      terminals.push(command);
      return "opened";
    },
  });
  expect(dialog.textContent).toContain("Opens Muse Code sign-in in a terminal tab");
  await submit(dialog);
  expect(terminals).toEqual(["muse login"]);
  expect(added).toEqual([]);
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

for (const [family, text] of [
  ["grok", "grok login --device-auth"],
  ["gemini", "gemini"],
  ["pi", "pi-acp --terminal-login"],
  ["cursor", "cursor-agent login"],
  ["opencode", "opencode auth login"],
  ["opencode-v2", "opencode2 auth login"],
  ["copilot", "cmux harness login copilot"],
  ["github-copilot-cli", "cmux harness login github-copilot-cli"],
  ["github-copilot", "opencode auth login --provider github-copilot"],
  ["openrouter", "cmux openrouter login"],
  ["kiro", "kiro-cli login"],
  ["openclaw", "openclaw onboard"],
  ["hermes", "hermes model"],
  ["omp", "omp login"],
  ["muse", "muse login"],
] as const) {
  test(`Add account runs the ${family} login in a terminal before health loads`, async () => {
    const { openAccountLogin } = await import("./localAccountSignIn");
    const added: NewChatAccount[] = [];
    const events: unknown[] = [];
    const sheet = await render(family, added, [], undefined, {
      logIn: () =>
        openAccountLogin([], [], family, "/work", async (method, params) => {
          events.push([method, params]);
        }),
      onClose: () => events.push("close"),
    });
    await submit(sheet);
    expect(events).toEqual([
      ["tab.open", { kind: "terminal", text, cwd: "/work", run: true, keep: true, beside: true }],
      "close",
    ]);
    expect(added).toEqual([]);
  });
}

test("Account label input is hidden on Browser and CLI login, shown on API key and Setup token", async () => {
  const { AddAccountPanel } = await import("./AddAccountDialog");
  await render("antigravity", []);
  await act(async () => {
    root!.render(
      <AddAccountPanel
        family="antigravity"
        harnessName="Antigravity"
        add={async () => {}}
        onClose={() => {}}
        onAdded={() => {}}
      />,
    );
  });
  const panel = dom!.window.document.querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
  const pickTab = async (value: string) => {
    const input = panel.querySelector<HTMLInputElement>(`input[type="radio"][value="${value}"]`)!;
    expect(input).not.toBeNull();
    await act(async () => input.click());
  };
  // Default Browser tab: no Account label input.
  expect(panel.querySelector('input[name="name"]')).toBeNull();
  // CLI login tab: no Account label input.
  await pickTab("cli");
  expect(panel.querySelector('input[name="name"]')).toBeNull();
  // API key tab: shows Account label input.
  await pickTab("key");
  expect(panel.querySelector('input[name="name"]')).not.toBeNull();
  // Claude Setup token tab: shows Account label input; Browser tab hides it.
  await act(async () => {
    root!.render(
      <AddAccountPanel key="claude" family="claude" add={async () => {}} onClose={() => {}} onAdded={() => {}} />,
    );
  });
  const claudePanel = dom!.window.document.querySelector<HTMLElement>('[data-testid="add-account-inline"]')!;
  expect(claudePanel.querySelector('input[name="name"]')).toBeNull();
  const tokenTab = claudePanel.querySelector<HTMLInputElement>('input[type="radio"][value="token"]')!;
  await act(async () => tokenTab.click());
  expect(claudePanel.querySelector('input[name="name"]')).not.toBeNull();
});

test("pageToOpen returns undefined when the CLI opens the sign-in page itself", async () => {
  const { pageToOpen } = await import("./localAccountSignIn");
  const base = {
    account: "codex-2",
    loginId: "login-self",
    url: "https://auth.openai.com/oauth/authorize",
    needsCode: false,
    expiresAtMs: Date.now() + 60_000,
    added: true,
  };
  expect(pageToOpen(base)).toBe(base.url);
  expect(pageToOpen({ ...base, opensItself: true })).toBeUndefined();
});
