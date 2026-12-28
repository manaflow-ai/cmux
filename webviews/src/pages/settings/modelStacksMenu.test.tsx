import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { getAccountEmails, getAccountLabels, rememberAccountEmails, setAccountLabel } from "../shared/accountLabels";
import { buildProviderStacks } from "./components/modelStacks";
import { mockChatGPTDevice, mockModels } from "./mockModels";
import type { ModelConnection, ModelsState, ProviderAccount } from "./ops";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, changeValue, click, ops, settle } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
  for (const id of Object.keys(getAccountLabels())) setAccountLabel(id, null);
  const clearEmails: Record<string, null> = {};
  for (const id of Object.keys(getAccountEmails())) clearEmails[id] = null;
  if (Object.keys(clearEmails).length > 0) rememberAccountEmails(clearEmails);
});

const antigravityNative: ModelConnection = {
  id: "antigravity-login",
  kind: "native-login",
  provider: "antigravity",
  families: ["antigravity"],
  label: "Antigravity",
  email: null,
  plan: null,
  signedIn: true,
  enabled: true,
  defaultFor: [],
  servesCloud: false,
};

const renderWithAntigravity = async (): Promise<Rendered> => {
  const models: ModelsState = structuredClone(mockModels.macOnly);
  models.personal.connections.push(antigravityNative);
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
    },
  });
  return page;
};

const stack = (rendered: Rendered, id: string) =>
  rendered.container.querySelector<HTMLElement>(`[data-models-stack="${id}"]`)!;

const expandStack = async (rendered: Rendered, id: string) => {
  const el = stack(rendered, id);
  if (!el.hasAttribute("data-open")) {
    await click(el.querySelector<HTMLElement>(".models-stack-parent")!);
  }
  return el;
};

test("stack child row menus omit Move up / Move down and expose Edit label on Claude Code login", async () => {
  const rendered = await renderWithAntigravity();
  const claudeStack = await expandStack(rendered, "claude");
  const menuBtn = claudeStack.querySelector<HTMLButtonElement>('[data-menu="connection-claude-login"]')!;
  await click(menuBtn);

  expect(document.querySelector('[role="menuitem"][data-value="moveUp"]')).toBeNull();
  expect(document.querySelector('[role="menuitem"][data-value="moveDown"]')).toBeNull();
  const renameItem = document.querySelector<HTMLElement>('[role="menuitem"][data-value="rename"]');
  expect(renameItem).not.toBeNull();
  expect(renameItem?.textContent).toContain("Edit label");

  await click(renameItem!);
  const form = claudeStack.querySelector<HTMLFormElement>('[data-connection-rename="claude-login"]')!;
  expect(form).not.toBeNull();
  const input = form.querySelector<HTMLInputElement>("input")!;
  await changeValue(input, "Claude Personal");
  await click(form.querySelector<HTMLButtonElement>('button[type="submit"]')!);

  expect(claudeStack.querySelector(".models-stack-chevron")).toBeNull();
  expect(claudeStack.querySelector(".models-stack-add-btn")).toBeNull();
  expect(claudeStack.querySelector('[data-connection="claude-login"] .models-connection-name')?.textContent).toBe(
    "Claude Personal",
  );
});

test("Edit label on Codex CLI login dispatches daemon rename", async () => {
  const rendered = await renderWithAntigravity();
  const codexStack = await expandStack(rendered, "codex");
  await click(codexStack.querySelector<HTMLButtonElement>('[data-menu="connection-codex-login"]')!);
  expect(document.querySelector('[role="menuitem"][data-value="moveUp"]')).toBeNull();
  expect(document.querySelector('[role="menuitem"][data-value="moveDown"]')).toBeNull();

  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="rename"]')!);
  const form = codexStack.querySelector<HTMLFormElement>('[data-connection-rename="codex-login"]')!;
  await changeValue(form.querySelector<HTMLInputElement>("input")!, "Work Codex");
  await click(form.querySelector<HTMLButtonElement>('button[type="submit"]')!);

  expect(rendered.provider.modelRuns).toEqual([
    { action: "rename", id: "codex-login", instance: null, name: "Work Codex" },
  ]);
  expect(codexStack.querySelector('[data-connection="codex-login"] .models-connection-name')?.textContent).toBe(
    "Work Codex",
  );
});

test("Antigravity native-login row renders its options menu without duplicate Default labels", async () => {
  const rendered = await renderWithAntigravity();
  const agyStack = await expandStack(rendered, "antigravity");
  expect(agyStack.textContent).not.toContain("Default");
  const menuBtn = agyStack.querySelector<HTMLButtonElement>('[data-menu="connection-antigravity-login"]');
  expect(menuBtn).not.toBeNull();
  await click(menuBtn!);

  expect(document.querySelector('[role="menuitem"][data-value="signInAgain"]')).not.toBeNull();
  expect(document.querySelector('[role="menuitem"][data-value="rename"]')).not.toBeNull();
  expect(document.querySelector('[role="menuitem"][data-value="remove"]')).not.toBeNull();
  expect(document.querySelector('[role="menuitem"][data-value="moveUp"]')).toBeNull();
  expect(document.querySelector('[role="menuitem"][data-value="moveDown"]')).toBeNull();

  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="rename"]')!);
  const form = agyStack.querySelector<HTMLFormElement>('[data-connection-rename="antigravity-login"]')!;
  await changeValue(form.querySelector<HTMLInputElement>("input")!, "Google Work");
  await click(form.querySelector<HTMLButtonElement>('button[type="submit"]')!);

  expect(agyStack.querySelector('[data-connection="antigravity-login"] .models-connection-name')?.textContent).toBe(
    "Google Work",
  );
  expect(agyStack.querySelector('[data-connection="antigravity-login"] .models-row-plan')?.textContent).toBe(
    "Google account",
  );
});

test("account rows name no Default and offer no Make Default: new chats start on the last picked account", async () => {
  const models: ModelsState = structuredClone(mockModels.macLogins);
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
    },
  });
  const claudeStack = stack(page, "claude");
  expect([...claudeStack.querySelectorAll(".models-row-plan")].map((el) => el.textContent)).not.toContain("Default");
  await click(claudeStack.querySelector<HTMLButtonElement>('[data-menu="connection-claude-login"]')!);
  expect(document.querySelector('[role="menuitem"][data-value="default"]')).toBeNull();
});

test("stack child rows show the plan on its own line instead of CLI login and keep subtitle email-only", async () => {
  const models: ModelsState = structuredClone(mockModels.macOnly);
  const codexConn = models.personal.connections.find((c) => c.id === "codex-login")!;
  codexConn.label = "ChatGPT (Codex CLI login)";
  codexConn.email = "lucas@manaflow.ai";
  codexConn.plan = "plus";
  const claudeConn = models.personal.connections.find((c) => c.id === "claude-login")!;
  claudeConn.label = "Claude Code login";
  claudeConn.email = "lucas@anthropic.example";
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
      provider.harnesses = {
        ...provider.harnesses,
        accounts: [
          {
            id: "claude-login",
            family: "claude",
            name: "Claude Code",
            home: null,
            shadowOf: null,
            email: "lucas@anthropic.example",
            plan: "max",
            signedIn: true,
            default: true,
            enabled: true,
            builtin: true,
            key: false,
          },
        ],
      };
    },
  });
  const codexStack = stack(page, "codex");
  const codexRow = codexStack.querySelector<HTMLElement>('[data-connection="codex-login"]')!;
  expect(codexRow.querySelector(".models-connection-name")?.textContent).toBe("lucas@manaflow.ai");
  // The plan on its own line under the name, never "CLI login".
  expect(codexRow.querySelector(".models-row-plan")?.textContent).toBe("ChatGPT Plus");
  expect(codexRow.textContent).not.toContain("CLI login");
  expect(codexRow.querySelector(".models-row-meta")).toBeNull();

  const claudeStack = stack(page, "claude");
  const claudeRow = claudeStack.querySelector<HTMLElement>('[data-connection="claude-login"]')!;
  expect(claudeRow.querySelector(".models-connection-name")?.textContent).toBe("lucas@anthropic.example");
  expect(claudeRow.querySelector(".models-row-plan")?.textContent).toBe("Claude Max");
  expect(claudeRow.textContent).not.toContain("CLI login");
  expect(claudeRow.querySelector(".models-row-meta")).toBeNull();
});

test("Claude Ultra (max_20x) and Max (max_5x) show distinct plan names and consistent destructive Sign Out / Disconnect menus", async () => {
  const models: ModelsState = structuredClone(mockModels.macOnly);
  const claudeConn = models.personal.connections.find((c) => c.id === "claude-login")!;
  claudeConn.email = "ultra@example.com";
  models.personal.connections.push({
    id: "claude-5",
    credentialInstance: "inst-claude-5",
    kind: "subscription",
    provider: "anthropic",
    families: ["claude"],
    label: "Claude 5",
    email: "max@example.com",
    plan: "max_5x",
    signedIn: true,
    enabled: true,
    defaultFor: [],
    servesCloud: false,
  });
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
      provider.harnesses = {
        ...provider.harnesses,
        accounts: [
          {
            id: "codex-login",
            family: "codex",
            name: "ChatGPT",
            home: null,
            shadowOf: null,
            email: "codex@example.com",
            plan: "plus",
            signedIn: true,
            default: true,
            enabled: true,
            builtin: true,
            key: false,
          },
          {
            id: "claude-login",
            family: "claude",
            name: "Claude Code",
            home: null,
            shadowOf: null,
            email: "ultra@example.com",
            plan: "ultra",
            signedIn: true,
            default: true,
            enabled: true,
            builtin: true,
            key: false,
          },
          {
            id: "claude-5",
            family: "claude",
            name: "Claude 5",
            home: "~/.cmux/accounts/claude-5",
            shadowOf: null,
            email: "max@example.com",
            plan: "max_5x",
            signedIn: true,
            default: false,
            enabled: true,
            builtin: false,
            key: false,
          },
          {
            id: "claude-6",
            family: "claude",
            name: "Claude 6",
            home: "~/.cmux/accounts/claude-6",
            shadowOf: null,
            email: "extra@example.com",
            plan: "max_20x",
            signedIn: true,
            default: false,
            enabled: true,
            builtin: false,
            key: false,
          },
        ],
      };
    },
  });

  const claudeStack = stack(page, "claude");
  const builtinRow = claudeStack.querySelector<HTMLElement>('[data-connection="claude-login"]')!;
  const addedRow = claudeStack.querySelector<HTMLElement>('[data-connection="claude-5"]')!;
  const harnessOnlyRow = claudeStack.querySelector<HTMLElement>('[data-account="claude-6"]')!;

  expect(builtinRow.querySelector(".models-row-plan")?.textContent).toBe("Claude Ultra");
  expect(addedRow.querySelector(".models-row-plan")?.textContent).toBe("Claude Max");
  expect(harnessOnlyRow.querySelector(".models-row-plan")?.textContent).toBe("Claude Ultra");

  // Built-in Claude row: single destructive Disconnect item.
  await click(builtinRow.querySelector<HTMLButtonElement>('[data-menu="connection-claude-login"]')!);
  const builtinDisconnect = document.querySelector<HTMLElement>('[role="menuitem"][data-value="signOutClaude"]')!;
  expect(builtinDisconnect.textContent).toBe("Disconnect");
  expect(builtinDisconnect.classList.contains("ui-menu-item-destructive")).toBe(true);
  expect(document.querySelectorAll('[role="menuitem"].ui-menu-item-destructive')).toHaveLength(1);
  await click(builtinRow.querySelector<HTMLButtonElement>('[data-menu="connection-claude-login"]')!);

  // Added Claude subscription row: single destructive Disconnect item (no duplicate Sign Out).
  await click(addedRow.querySelector<HTMLButtonElement>('[data-menu="connection-claude-5"]')!);
  const addedDisconnect = document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!;
  expect(document.querySelector('[role="menuitem"][data-value="signOut"]')).toBeNull();
  expect(addedDisconnect.textContent).toBe("Disconnect");
  expect(addedDisconnect.classList.contains("ui-menu-item-destructive")).toBe(true);
  expect(document.querySelectorAll('[role="menuitem"].ui-menu-item-destructive')).toHaveLength(1);
  expect(document.querySelectorAll('[role="separator"]')).toHaveLength(1);
  await click(addedRow.querySelector<HTMLButtonElement>('[data-menu="connection-claude-5"]')!);

  // Built-in Codex row: single destructive Disconnect item that signs out Codex CLI.
  const codexStack = stack(page, "codex");
  await click(codexStack.querySelector<HTMLButtonElement>('[data-menu="connection-codex-login"]')!);
  const codexDisconnect = document.querySelector<HTMLElement>('[role="menuitem"][data-value="signOut"]')!;
  expect(codexDisconnect.textContent).toBe("Disconnect");
  expect(codexDisconnect.classList.contains("ui-menu-item-destructive")).toBe(true);
  expect(document.querySelectorAll('[role="menuitem"].ui-menu-item-destructive')).toHaveLength(1);
  await click(codexDisconnect);
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountSignOut", account: "codex-login" });

  // Harness-only added row: single destructive Disconnect item (no duplicate Sign Out, not Remove).
  await click(harnessOnlyRow.querySelector<HTMLButtonElement>(".models-more")!);
  const harnessDisconnect = document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!;
  expect(document.querySelector('[role="menuitem"][data-value="signOut"]')).toBeNull();
  expect(harnessDisconnect.textContent).toBe("Disconnect");
  expect(harnessDisconnect.classList.contains("ui-menu-item-destructive")).toBe(true);
  expect(document.querySelectorAll('[role="menuitem"].ui-menu-item-destructive')).toHaveLength(1);
  expect(document.querySelectorAll('[role="separator"]')).toHaveLength(1);
});

test("Connect providers label, hidden usage bars, and Remove on signed-out built-in account", async () => {
  const models: ModelsState = structuredClone(mockModels.chatgptForCloud);
  const codexConn = models.personal.connections.find((c) => c.id === "codex-login")!;
  codexConn.signedIn = false;
  codexConn.defaultFor = ["codex"];
  const chatgptConn = models.personal.connections.find((c) => c.id === "chatgpt")!;
  chatgptConn.email = "lucas@cmux.com";
  chatgptConn.plan = "plus";
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
      provider.harnesses = {
        ...provider.harnesses,
        accounts: [
          {
            id: "codex-login",
            family: "codex",
            name: "ChatGPT (Codex CLI login)",
            home: null,
            shadowOf: null,
            email: null,
            plan: null,
            signedIn: false,
            default: true,
            enabled: true,
            builtin: true,
            key: false,
          },
          {
            id: "chatgpt",
            family: "codex",
            name: "ChatGPT",
            home: null,
            shadowOf: null,
            email: "lucas@cmux.com",
            plan: "plus",
            signedIn: true,
            default: false,
            enabled: true,
            builtin: false,
            key: false,
            usage: { windows: [{ id: "session", usedPercent: 100, windowMins: 300 }] },
          },
        ],
      };
    },
  });

  expect(page.container.querySelector<HTMLButtonElement>("[data-models-add]")?.textContent).toBe("Connect providers");
  expect(page.container.querySelector(".models-usage")).toBeNull();

  const codexStack = stack(page, "codex");
  const signedOutRow = codexStack.querySelector<HTMLElement>('[data-connection="codex-login"]')!;
  const signedInRow = codexStack.querySelector<HTMLElement>('[data-connection="chatgpt"]')!;
  expect(signedInRow.querySelector(".models-title-line")).not.toBeNull();

  // Signed-out built-in row offers destructive Remove and disappears once removed.
  await click(signedOutRow.querySelector<HTMLButtonElement>('[data-menu="connection-codex-login"]')!);
  const removeItem = document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!;
  expect(removeItem.textContent).toBe("Remove");
  expect(removeItem.classList.contains("ui-menu-item-destructive")).toBe(true);
  await click(removeItem);

  expect(page.provider.modelRuns.at(-1)).toEqual({ action: "enable", id: "codex-login", on: false });
  expect(stack(page, "codex").querySelector('[data-connection="codex-login"]')).toBeNull();
  expect(stack(page, "codex").querySelector('[data-connection="chatgpt"]')).not.toBeNull();
});

test("buildProviderStacks merges duplicate email accounts across 3 Claude and 3 Codex credentials without stealing harnessAccounts or merging keys/tokens", () => {
  const connections: ModelConnection[] = [
    // chatgpt-plan appears BEFORE codex-login with the same email: must NOT steal codex-login's harnessAccount.
    {
      id: "chatgpt",
      credentialInstance: "inst-chatgpt",
      kind: "chatgpt-plan",
      provider: "openai",
      families: ["codex"],
      label: "ChatGPT plan (lucas@example.com)",
      email: "lucas@example.com",
      plan: "plus",
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: true,
    },
    {
      id: "codex-login",
      kind: "codex-login",
      provider: "openai",
      families: ["codex"],
      label: "ChatGPT (Codex CLI login)",
      email: "LUCAS@example.com",
      plan: "pro",
      signedIn: true,
      enabled: true,
      defaultFor: ["codex"],
      servesCloud: false,
    },
    {
      id: "claude-login",
      kind: "claude-login",
      provider: "anthropic",
      families: ["claude"],
      label: "Claude Code login",
      email: "lucas@example.com",
      plan: "pro",
      signedIn: true,
      enabled: true,
      defaultFor: ["claude"],
      servesCloud: false,
    },
    {
      id: "claude-2",
      credentialInstance: "inst-claude-2",
      kind: "subscription",
      provider: "anthropic",
      families: ["claude"],
      label: "Claude 2",
      email: "lucas@example.com",
      plan: "max_20x",
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: false,
    },
    {
      id: "claude-token",
      credentialInstance: "inst-claude-token",
      kind: "claude-token",
      provider: "anthropic",
      families: ["claude"],
      label: "Claude setup token",
      email: "lucas@example.com",
      plan: null,
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: true,
    },
    {
      id: "anthropic-key",
      credentialInstance: "inst-ant-key",
      kind: "api-key",
      provider: "anthropic",
      families: ["claude"],
      label: "Anthropic API key",
      email: "lucas@example.com",
      plan: null,
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: false,
    },
  ];
  const harnessAccounts: ProviderAccount[] = [
    {
      id: "codex-login",
      family: "codex",
      name: "ChatGPT",
      home: null,
      shadowOf: null,
      signedIn: true,
      plan: "pro",
      email: "lucas@example.com",
      enabled: true,
      builtin: true,
      default: true,
    },
    {
      id: "codex-3",
      family: "codex",
      name: "ChatGPT 3",
      home: "~/.cmux/accounts/codex-3",
      shadowOf: "~/.codex",
      signedIn: true,
      plan: "plus",
      email: "lucas@example.com",
      enabled: true,
      builtin: false,
    },
    {
      id: "claude-3",
      family: "claude",
      name: "Claude 3",
      home: "~/.cmux/accounts/claude-3",
      shadowOf: null,
      signedIn: true,
      plan: "max",
      email: "lucas@example.com",
      enabled: true,
      builtin: false,
    },
    {
      id: "claude-4",
      family: "claude",
      name: "Claude 4",
      home: "~/.cmux/accounts/claude-4",
      shadowOf: null,
      signedIn: false,
      plan: null,
      email: null,
      enabled: true,
      builtin: false,
    },
  ];

  const stacks = buildProviderStacks(connections, harnessAccounts);
  const codex = stacks.find((s) => s.id === "codex")!;
  expect(codex.items).toHaveLength(1);
  expect(codex.items[0]!.kind).toBe("connection");
  if (codex.items[0]!.kind === "connection") {
    expect(codex.items[0]!.connection.id).toBe("codex-login");
    // codex-login kept its own harnessAccount (not stolen by chatgpt-plan).
    expect(codex.items[0]!.harnessAccount?.id).toBe("codex-login");
    expect(codex.items[0]!.members).toHaveLength(3);
    expect(codex.items[0]!.mergedPlan).toBe("pro");
  }

  const claude = stacks.find((s) => s.id === "claude")!;
  // 1 merged email row (claude-login + claude-2 + claude-3), plus claude-token, anthropic-key, and unsigned-in claude-4.
  expect(claude.items).toHaveLength(4);
  const mergedClaude = claude.items[0]!;
  expect(mergedClaude.kind).toBe("connection");
  expect(mergedClaude.members).toHaveLength(3);
  expect(mergedClaude.mergedPlan).toBe("max_20x");
  expect(
    claude.items.slice(1).map((item) => (item.kind === "connection" ? item.connection.id : item.account.id)),
  ).toEqual(["claude-token", "anthropic-key", "claude-4"]);
});

test("anti-hydra merged actions: Rename and Disconnect act across all underlying members", async () => {
  const models: ModelsState = structuredClone(mockModels.empty);
  models.personal.connections.push(
    {
      id: "claude-login",
      kind: "claude-login",
      provider: "anthropic",
      families: ["claude"],
      label: "Claude Code login",
      email: "lucas@example.com",
      plan: "pro",
      signedIn: true,
      enabled: true,
      defaultFor: ["claude"],
      servesCloud: false,
    },
    {
      id: "claude-2",
      credentialInstance: "inst-claude-2",
      kind: "subscription",
      provider: "anthropic",
      families: ["claude"],
      label: "Claude 2",
      email: "lucas@example.com",
      plan: "max_20x",
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: false,
    },
    {
      id: "codex-login",
      kind: "codex-login",
      provider: "openai",
      families: ["codex"],
      label: "ChatGPT (Codex CLI login)",
      email: "codex@example.com",
      plan: "pro",
      signedIn: true,
      enabled: true,
      defaultFor: ["codex"],
      servesCloud: false,
    },
    {
      id: "chatgpt",
      credentialInstance: "inst-chatgpt",
      kind: "chatgpt-plan",
      provider: "openai",
      families: ["codex"],
      label: "ChatGPT plan (codex@example.com)",
      email: "codex@example.com",
      plan: "plus",
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: true,
    },
  );
  const harnessAccounts: ProviderAccount[] = [
    {
      id: "claude-2",
      family: "claude",
      name: "Claude 2",
      home: "~/.cmux/accounts/claude-2",
      shadowOf: null,
      signedIn: true,
      plan: "max_20x",
      email: "lucas@example.com",
      enabled: true,
      builtin: false,
    },
    {
      id: "claude-3",
      family: "claude",
      name: "Claude 3",
      home: "~/.cmux/accounts/claude-3",
      shadowOf: null,
      signedIn: true,
      plan: "max",
      email: "lucas@example.com",
      enabled: true,
      builtin: false,
    },
    {
      id: "claude-other",
      family: "claude",
      name: "Work Claude",
      home: "~/.cmux/accounts/claude-other",
      shadowOf: null,
      signedIn: true,
      plan: "pro",
      email: "work@example.com",
      enabled: true,
      builtin: false,
    },
    {
      id: "codex-login",
      family: "codex",
      name: "ChatGPT",
      home: null,
      shadowOf: null,
      signedIn: true,
      plan: "pro",
      email: "codex@example.com",
      enabled: true,
      builtin: true,
      default: true,
    },
  ];

  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
      provider.harnesses = { ...provider.harnesses, accounts: harnessAccounts };
      provider.accounts = {
        ...provider.accounts,
        signInAccounts: [
          { id: "codex-login", family: "codex", name: "ChatGPT", signedIn: true, default: true, builtin: true },
          { id: "claude-2", family: "claude", name: "Claude 2", signedIn: true, default: false, builtin: false },
          { id: "claude-3", family: "claude", name: "Claude 3", signedIn: true, default: false, builtin: false },
        ],
      };
      // Mirror real Nightly: signing out codex-login marks it signed out in models & harnesses.
      provider.override("cmux.settings.accounts.run", (params) => {
        provider.accountRuns.push(params as never);
        if (params.action === "accountSignOut" && params.account === "codex-login") {
          provider.models = {
            ...provider.models!,
            personal: {
              ...provider.models!.personal,
              connections: provider.models!.personal.connections.map((c) =>
                c.id === "codex-login" ? { ...c, signedIn: false, email: null } : c,
              ),
            },
          };
          provider.harnesses = {
            ...provider.harnesses,
            accounts: (provider.harnesses.accounts ?? []).map((a) =>
              a.id === "codex-login" ? { ...a, signedIn: false, email: null } : a,
            ),
          };
        }
        return {};
      });
    },
  });
  await settle();

  const claudeStack = () => stack(page!, "claude");
  // 3 merged lucas@example.com accounts + 1 work@example.com account = 2 visible rows.
  expect(claudeStack().querySelectorAll(".models-stack-child")).toHaveLength(2);
  // No count beside the provider: the rows show how many there are.
  expect(claudeStack().querySelector(".models-stack-count")).toBeNull();
  // Highest plan wins across merged members.
  expect(claudeStack().querySelector('[data-connection="claude-login"]')?.textContent).toContain("Claude Ultra");

  // No on/off switch: a merged row that is on offers none, and no Turn On either.
  const mergedRow = () => claudeStack().querySelector<HTMLElement>('[data-connection="claude-login"]')!;
  expect(mergedRow().querySelector('[role="switch"]')).toBeNull();
  expect(mergedRow().querySelector("[data-turn-on]")).toBeNull();

  // Edit label on merged [claude-login, claude-2, claude-3] renames daemon-renamable members AND syncs accountLabels for all IDs.
  await click(claudeStack().querySelector<HTMLButtonElement>('[data-menu="connection-claude-login"]')!);
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="rename"]')!);
  const renameForm = claudeStack().querySelector<HTMLFormElement>('[data-connection-rename="claude-login"]')!;
  await changeValue(renameForm.querySelector("input")!, "Personal Ultra");
  await click(renameForm.querySelector<HTMLButtonElement>('button[type="submit"]')!);
  await settle();
  expect(page.provider.modelRuns).toContainEqual({
    action: "rename",
    id: "claude-2",
    instance: "inst-claude-2",
    name: "Personal Ultra",
  });
  expect(page.provider.harnessRuns).toContainEqual({
    action: "accountRename",
    account: "claude-3",
    name: "Personal Ultra",
  });
  expect(getAccountLabels()["claude-login"]).toBe("Personal Ultra");
  expect(getAccountLabels()["claude-2"]).toBe("Personal Ultra");
  expect(getAccountLabels()["claude-3"]).toBe("Personal Ultra");

  // Merged Disconnect on Codex [codex-login + chatgpt] confirms in a dialog, signs out + disables codex-login, removes chatgpt, clears labels & emails, and refreshes harnesses.
  setAccountLabel("codex-login", "Keep Me");
  setAccountLabel("chatgpt", "Keep Me");
  const codexStack = stack(page, "codex");
  expect(codexStack.querySelectorAll(".models-stack-child")).toHaveLength(1);
  await click(codexStack.querySelector<HTMLButtonElement>('[data-menu="connection-codex-login"]')!);
  const disconnectItem = document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!;
  expect(disconnectItem.textContent).toBe("Disconnect");
  await click(disconnectItem);
  const dialog = document.querySelector<HTMLElement>('[data-models-dialog="disconnect"]')!;
  expect(dialog).not.toBeNull();
  await click(dialog.querySelector<HTMLButtonElement>('[data-models-action="confirmRemove"]')!);
  await settle();
  expect(document.querySelector('[data-models-dialog="disconnect"]')).toBeNull();
  expect(page.provider.accountRuns).toContainEqual({
    action: "accountSignOut",
    account: "codex-login",
    provider: "codex",
  });
  expect(page.provider.modelRuns).toContainEqual({ action: "enable", id: "codex-login", on: false });
  expect(page.provider.modelRuns).toContainEqual({ action: "remove", id: "chatgpt", instance: "inst-chatgpt" });
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "refresh" });
  expect(getAccountLabels()["codex-login"]).toBeUndefined();
  expect(getAccountLabels()["chatgpt"]).toBeUndefined();
  expect(getAccountEmails()["codex-login"]).toBeUndefined();
  expect(getAccountEmails()["chatgpt"]).toBeUndefined();
});

test("removing unsigned-in codex-2 (null credentialInstance) uses ACCOUNT_ACTIONS.remove and refreshes harnesses without zombie respawn", async () => {
  const models: ModelsState = structuredClone(mockModels.macOnly);
  models.personal.connections.push({
    id: "codex-2",
    credentialInstance: null,
    kind: "subscription",
    provider: "openai",
    families: ["codex"],
    label: "ChatGPT 2",
    email: null,
    plan: null,
    signedIn: false,
    enabled: true,
    defaultFor: [],
    servesCloud: false,
  });
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
      provider.harnesses = {
        ...provider.harnesses,
        accounts: [
          {
            id: "codex-login",
            family: "codex",
            name: "ChatGPT",
            home: null,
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
            shadowOf: "~/.codex",
            signedIn: false,
            plan: null,
            email: null,
            enabled: true,
            builtin: false,
          },
        ],
      };
      provider.accounts = {
        ...provider.accounts,
        signInAccounts: [
          { id: "codex-login", family: "codex", name: "ChatGPT", signedIn: true, default: true, builtin: true },
          { id: "codex-2", family: "codex", name: "ChatGPT 2", signedIn: false, default: false, builtin: false },
        ],
      };
      // Mirror real Nightly: accountRemove deletes codex-2.toml so subsequent reads omit it from both models and harnesses.
      const removeCodex2 = () => {
        provider.models = {
          ...provider.models!,
          personal: {
            ...provider.models!.personal,
            connections: provider.models!.personal.connections.filter((c) => c.id !== "codex-2"),
          },
        };
        provider.harnesses = {
          ...provider.harnesses,
          accounts: (provider.harnesses.accounts ?? []).filter((a) => a.id !== "codex-2"),
        };
      };
      provider.override("cmux.settings.accounts.run", (params) => {
        provider.accountRuns.push(params as never);
        if (params.action === "accountRemove" && params.account === "codex-2") {
          removeCodex2();
          return {};
        }
        return {};
      });
    },
  });
  await settle();

  const codexStack = () => stack(page!, "codex");
  expect(codexStack().querySelector('[data-connection="codex-2"]')).not.toBeNull();
  await click(codexStack().querySelector<HTMLButtonElement>('[data-menu="connection-codex-2"]')!);
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!);
  const dialog = document.querySelector<HTMLElement>('[data-models-dialog="disconnect"]')!;
  await click(dialog.querySelector<HTMLButtonElement>('[data-models-action="confirmRemove"]')!);
  await settle();

  expect(document.querySelector('[data-models-dialog="disconnect"]')).toBeNull();
  expect(page.provider.accountRuns).toContainEqual({
    action: "accountRemove",
    account: "codex-2",
    provider: "codex",
  });
  // Never sent models.run remove with instance: null!
  expect(page.provider.modelRuns.some((r) => r.action === "remove")).toBe(false);
  // Refreshed harnesses so codex-2 cannot resurrect as a zombie HarnessStackChildRow!
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "refresh" });
  expect(codexStack().querySelector('[data-connection="codex-2"]')).toBeNull();
  expect(codexStack().querySelector('[data-account="codex-2"]')).toBeNull();
});

test("HarnessStackChildRow shows status slot, Turned off, Reauthenticate, and confirms Disconnect in a dialog", async () => {
  const models: ModelsState = structuredClone(mockModels.macOnly);
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
      provider.harnesses = {
        ...provider.harnesses,
        accounts: [
          {
            id: "claude-signedout",
            family: "claude",
            name: "Claude Out",
            home: "~/.cmux/accounts/claude-signedout",
            shadowOf: null,
            signedIn: false,
            plan: null,
            email: null,
            enabled: true,
            builtin: false,
          },
          {
            id: "claude-disabled",
            family: "claude",
            name: "Claude Off",
            home: "~/.cmux/accounts/claude-disabled",
            shadowOf: null,
            signedIn: false,
            plan: null,
            email: null,
            enabled: false,
            builtin: false,
          },
        ],
      };
    },
  });
  await settle();

  const claudeStack = () => stack(page!, "claude");
  const signedOutRow = claudeStack().querySelector<HTMLElement>('[data-account="claude-signedout"]')!;
  expect(signedOutRow.querySelector(".models-status-slot[data-warning]")).not.toBeNull();
  expect(signedOutRow.querySelector(".models-row-status")?.textContent).toBe("Sign in needed");

  const disabledRow = claudeStack().querySelector<HTMLElement>('[data-account="claude-disabled"]')!;
  expect(disabledRow.querySelector(".models-status-slot[data-warning]")).toBeNull();
  expect(disabledRow.querySelector(".models-row-status")?.textContent).toBe("Turned off");

  await click(signedOutRow.querySelector<HTMLButtonElement>('[data-menu="account-claude-signedout"]')!);
  expect(document.querySelector('[role="menuitem"][data-value="signInAgain"]')).not.toBeNull();
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!);

  // Non-builtin HarnessStackChildRow disconnects via confirmation dialog (not instant delete).
  const dialog = document.querySelector<HTMLElement>('[data-models-dialog="disconnect"]')!;
  expect(dialog).not.toBeNull();
  expect(page.provider.harnessRuns.some((r) => r.action === "accountRemove")).toBe(false);
  await click(dialog.querySelector<HTMLButtonElement>('[data-models-action="confirmRemove"]')!);
  await settle();
  expect(page.provider.harnessRuns).toContainEqual({ action: "accountRemove", account: "claude-signedout" });
  expect(claudeStack().querySelector('[data-account="claude-signedout"]')).toBeNull();
});

test("InlineAddAccountDrawer renders inside .models-stack-children, does not auto-rename on label typing, disables methods while pending, cancels active flows, and restores focus", async () => {
  const models: ModelsState = {
    ...structuredClone(mockModels.chatgptForCloud),
    chatgptDevice: { phase: "connected", id: "chatgpt" },
  };
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
    },
  });
  await settle();

  const codexStack = () => stack(page!, "codex");
  const addLink = codexStack().querySelector<HTMLButtonElement>('[data-stack-add="codex"]')!;
  await click(addLink);

  // Drawer renders directly inside .models-stack-children, replacing the "+ Add another" link.
  const drawer = codexStack().querySelector<HTMLElement>('.models-stack-children > [data-models-inline-add="codex"]')!;
  expect(drawer).not.toBeNull();
  expect(codexStack().querySelector('[data-stack-add="codex"]')).toBeNull();

  // Browser sign-in hides the optional Account label field; API key shows it and typing must NEVER trigger rename!
  expect(drawer.querySelector(".models-inline-label-field")).toBeNull();
  const apiKeyTab = [...drawer.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("API key"),
  )!;
  await click(apiKeyTab);
  const labelInput = drawer.querySelector<HTMLInputElement>(".models-inline-label-field input")!;
  await changeValue(labelInput, "W");
  await changeValue(labelInput, "Work");
  expect(page.provider.modelRuns).toEqual([]);

  // Switching to Device code and starting a pending flow disables method cards and cancels cleanly on Cancel.
  const deviceTab = [...drawer.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("Device code"),
  )!;
  await click(deviceTab);
  await act(async () =>
    page!.provider.setModels({
      ...page!.provider.models!,
      deviceProvider: "chatgpt",
      chatgptDevice: mockChatGPTDevice(),
    }),
  );
  for (const card of drawer.querySelectorAll<HTMLButtonElement>(".models-method-card")) {
    expect(card.disabled).toBe(true);
  }
  await click(drawer.querySelector<HTMLButtonElement>(".models-inline-add-head button")!);
  await settle();
  expect(page.provider.modelRuns).toContainEqual({ action: "cancelChatGPTDevice" });
  expect(codexStack().querySelector('[data-models-inline-add="codex"]')).toBeNull();
  const restoredAdd = codexStack().querySelector<HTMLButtonElement>('[data-stack-add="codex"]')!;
  expect(document.activeElement === restoredAdd).toBe(true);
});

test("Kimi region selector, Google sign-in hidden label, Grok API-key-only, Copilot/Cursor hidden add link, and sign-out email clearing", async () => {
  const models: ModelsState = structuredClone(mockModels.empty);
  models.personal.connections.push(
    antigravityNative,
    {
      id: "kimi-plan",
      credentialInstance: "inst-kimi",
      kind: "kimi-plan",
      provider: "kimi",
      families: ["opencode"],
      label: "Kimi Code",
      email: "kimi@example.com",
      plan: null,
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: true,
    },
    {
      id: "grok-native-login",
      kind: "native-login",
      provider: "grok",
      families: ["grok"],
      label: "Grok Build",
      email: null,
      plan: null,
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: false,
    },
    {
      id: "copilot-plan",
      credentialInstance: "inst-copilot",
      kind: "copilot-plan",
      provider: "copilot",
      families: ["github-copilot"],
      label: "GitHub Copilot",
      email: null,
      plan: null,
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: true,
    },
    {
      id: "cursor-native-login",
      kind: "native-login",
      provider: "cursor",
      families: ["cursor"],
      label: "Cursor",
      email: null,
      plan: null,
      signedIn: true,
      enabled: true,
      defaultFor: [],
      servesCloud: false,
    },
  );
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
    },
  });
  await settle();

  // Remembered email is published while signed in, then cleared when signed out.
  expect(getAccountEmails()["kimi-plan"]).toBe("kimi@example.com");
  const signedOutModels = structuredClone(page.provider.models!);
  signedOutModels.personal.connections.find((c) => c.id === "kimi-plan")!.signedIn = false;
  await act(async () => page!.provider.setModels(signedOutModels));
  expect(getAccountEmails()["kimi-plan"]).toBeUndefined();

  // Copilot adds another GitHub account with its device code; Cursor has no addable inline method.
  expect(stack(page, "copilot").querySelector('[data-stack-add="copilot"]')).not.toBeNull();
  expect(stack(page, "provider:cursor").querySelector("[data-stack-add]")).toBeNull();

  // Grok offers the SuperGrok device code first, then an xAI API key.
  await click(stack(page, "grok").querySelector<HTMLButtonElement>('[data-stack-add="grok"]')!);
  const grokDrawer = stack(page, "grok").querySelector<HTMLElement>('[data-models-inline-add="grok"]')!;
  const grokMethods = [...grokDrawer.querySelectorAll<HTMLElement>(".models-method-card")];
  expect(grokMethods.map((card) => card.querySelector(".models-method-card-top")?.textContent)).toEqual([
    "Device code",
    "API key",
  ]);
  expect(grokDrawer.querySelector('form[data-models-way="grok"]')).not.toBeNull();

  // Antigravity hides "Account label (optional)" on Google sign-in tab and shows it on API key tab.
  await click(stack(page, "antigravity").querySelector<HTMLButtonElement>('[data-stack-add="antigravity"]')!);
  const agyDrawer = stack(page, "antigravity").querySelector<HTMLElement>('[data-models-inline-add="antigravity"]')!;
  expect(agyDrawer.querySelector(".models-inline-label-field")).toBeNull();
  const keyTab = [...agyDrawer.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("API key"),
  )!;
  await click(keyTab);
  expect(agyDrawer.querySelector(".models-inline-label-field")).not.toBeNull();

  // Kimi Code inline drawer renders the region selector and forwards the chosen region.
  await click(stack(page, "kimi-code").querySelector<HTMLButtonElement>('[data-stack-add="kimi-code"]')!);
  const kimiDrawer = stack(page, "kimi-code").querySelector<HTMLElement>('[data-models-inline-add="kimi-code"]')!;
  const regionSelect = kimiDrawer.querySelector<HTMLSelectElement>("select")!;
  expect(regionSelect).not.toBeNull();
  await act(async () => {
    regionSelect.value = "kimiChina";
    regionSelect.dispatchEvent(new Event("change", { bubbles: true }));
  });
  await click(kimiDrawer.querySelector<HTMLButtonElement>('[data-models-action="connectChatGPTDevice"]')!);
  expect(page.provider.modelRuns.at(-1)).toEqual({
    action: "connectChatGPTDevice",
    provider: "kimi",
    openBrowser: true,
    region: "kimiChina",
  });
});

test.each([
  ["antigravity-login", "accountSignOut"],
  ["antigravity-2", "accountRemove"],
])("Disconnect targets only the selected Google account %s", async (id, action) => {
  const models = structuredClone(mockModels.macOnly);
  models.personal.connections.push(
    { ...antigravityNative, email: "first@example.com" },
    {
      ...antigravityNative,
      id: "antigravity-2",
      kind: "subscription",
      provider: "openai",
      email: "second@example.com",
    },
  );
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
    },
  });
  const group = await expandStack(page, "antigravity");
  expect(group.querySelectorAll(".models-stack-child")).toHaveLength(2);
  await click(group.querySelector<HTMLButtonElement>(`[data-menu="connection-${id}"]`)!);
  const item = document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!;
  expect(item.textContent).toBe("Disconnect");
  await click(item);
  await click(document.querySelector<HTMLButtonElement>('[data-models-action="confirmRemove"]')!);
  await settle();
  expect(
    page.provider.accountRuns.filter((run) => run.action === "accountRemove" || run.action === "accountSignOut"),
  ).toEqual([{ action, account: id, provider: "antigravity" }]);
});

test.each([
  ["grok", "grok", "grok-native-login", "Grok Build"],
  ["cursor", "provider:cursor", "cursor-native-login", "Cursor"],
  // Gemini CLI's Google sign-in lives in the Antigravity stack.
  ["gemini", "antigravity", "gemini-login", "Gemini CLI"],
  ["muse", "muse", "muse-native-login", "Muse Code"],
])("Disconnect signs out the %s CLI's own sign-in through the daemon", async (family, stackId, id, label) => {
  const families = [family];
  const models = structuredClone(mockModels.macOnly);
  models.personal.connections = models.personal.connections.filter((c) => c.id !== id);
  models.personal.connections.push({
    ...antigravityNative,
    id,
    provider: family === "muse" ? "openai" : family,
    families,
    label,
  });
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
    },
  });
  const group = await expandStack(page, stackId);
  await click(group.querySelector<HTMLButtonElement>(`[data-menu="connection-${id}"]`)!);
  const item = document.querySelector<HTMLElement>('[role="menuitem"][data-value="remove"]')!;
  expect(item.textContent).toBe("Disconnect");
  await click(item);
  await click(document.querySelector<HTMLButtonElement>('[data-models-action="confirmRemove"]')!);
  await settle();
  expect(page.provider.accountRuns.filter((run) => run.action === "accountSignOut")).toEqual([
    { action: "accountSignOut", account: id, provider: family },
  ]);
});

test("AccountUsageCells reserves fixed 2-slot skeleton while usagePending and swaps to live bars without extra backend.list refetches", async () => {
  const models: ModelsState = structuredClone(mockModels.macOnly);
  models.personal.connections.push(antigravityNative);
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = models;
      provider.harnesses = {
        ...provider.harnesses,
        loading: false,
        usagePending: ["antigravity-login", "antigravity-2"],
        accounts: [
          {
            id: "antigravity-login",
            family: "antigravity",
            name: "Antigravity",
            home: null,
            shadowOf: null,
            email: "leo@example.com",
            plan: null,
            signedIn: true,
            default: true,
            enabled: true,
            builtin: true,
            key: false,
          },
          {
            id: "antigravity-2",
            family: "antigravity",
            name: "Antigravity 2",
            home: "~/.cmux/accounts/antigravity-2",
            shadowOf: null,
            email: "leo+2@example.com",
            plan: null,
            signedIn: true,
            default: false,
            enabled: true,
            builtin: false,
            key: false,
          },
          {
            id: "antigravity-key",
            family: "antigravity",
            name: "Gemini API Key",
            home: null,
            shadowOf: null,
            email: null,
            plan: null,
            signedIn: true,
            default: false,
            enabled: true,
            builtin: false,
            key: true,
          },
        ],
      };
    },
  });

  const agyStack = stack(page, "antigravity");
  const builtinRow = agyStack.querySelector<HTMLElement>('[data-connection="antigravity-login"]')!;
  const addedRow = agyStack.querySelector<HTMLElement>('[data-account="antigravity-2"]')!;
  const keyRow = agyStack.querySelector<HTMLElement>('[data-account="antigravity-key"]')!;

  // While usagePending lists them, signed-in subscription rows reserve exact 2-slot usage cells.
  const builtinPending = builtinRow.querySelector<HTMLElement>(".models-usage-cells[data-pending]");
  const addedPending = addedRow.querySelector<HTMLElement>(".models-usage-cells[data-pending]");
  expect(builtinPending).not.toBeNull();
  expect(builtinPending!.querySelectorAll(".models-usage-cell")).toHaveLength(2);
  expect(addedPending).not.toBeNull();
  expect(addedPending!.querySelectorAll(".models-usage-cell")).toHaveLength(2);
  // API key rows never show usage placeholders.
  expect(keyRow.querySelector(".models-usage-cells")).toBeNull();

  const callsBeforeUsagePush = ops(page.provider, "cmux.chief.backend.list").length;

  // Push updated usage with unchanged harness rows: swaps placeholders to real bars & "Out of usage"
  // without re-triggering cmux.chief.backend.list.
  const nextHarnesses = {
    ...page.provider.harnesses,
    usagePending: [],
    accounts: [
      {
        ...page.provider.harnesses.accounts![0]!,
        usage: {
          windows: [
            { id: "session", usedPercent: 100, windowMins: 300 },
            { id: "weekly", usedPercent: 45, windowMins: 10080 },
          ],
        },
      },
      {
        ...page.provider.harnesses.accounts![1]!,
        usage: null,
      },
      page.provider.harnesses.accounts![2]!,
    ],
  };
  await act(async () => {
    page!.provider.setHarnesses(nextHarnesses);
    await settle();
  });

  expect(builtinRow.querySelector(".models-usage-cells[data-pending]")).toBeNull();
  expect(builtinRow.querySelectorAll(".models-usage-cells .models-usage-cell")).toHaveLength(2);
  expect(builtinRow.querySelector(".models-row-plan[data-out]")?.textContent).toBe("Out of usage");
  // Settled usage-capable account with no usage keeps both reserved meter slots mounted
  // (hidden via data-empty) so clearing pending never collapses or shifts the row.
  expect(addedRow.querySelector(".models-usage-cells[data-pending]")).toBeNull();
  const settledEmpty = addedRow.querySelector<HTMLElement>(".models-usage-cells[data-empty]");
  expect(settledEmpty).not.toBeNull();
  expect(settledEmpty!.querySelectorAll(".models-usage-cell")).toHaveLength(2);
  expect(settledEmpty!.getAttribute("aria-hidden")).toBe("true");
  // API key row still has no usage slot.
  expect(keyRow.querySelector(".models-usage-cells")).toBeNull();
  // Usage-only push must not trigger redundant cmux.chief.backend.list refetches.
  expect(ops(page.provider, "cmux.chief.backend.list").length).toBe(callsBeforeUsagePush);
});
