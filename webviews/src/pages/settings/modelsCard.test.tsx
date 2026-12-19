// User-visible behavior of Settings > Models and its connection dialogs.
import { afterAll, afterEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { chatgptDeviceError, mockChatGPTDevice, mockModels, runMockModels, advanceMockClaudeToken } from "./mockModels";
import { providerCatalog } from "./providerCatalog";
import type { ModelsState, ProviderAccount } from "./ops";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, changeValue, click, settle, ops } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const render = async (models: ModelsState, path = "/settings/models") => {
  page = await renderPage({
    path,
    setup: (provider) => {
      provider.models = structuredClone(models);
    },
  });
  return page;
};
const card = (rendered: Rendered) =>
  rendered.container.querySelector<HTMLElement>('[data-card="models"], [data-card="cloudModels"]')!;
const action = (scope: ParentNode, id: string) =>
  scope.querySelector<HTMLButtonElement>(`[data-models-action="${id}"]`);
const connectionIds = (rendered: Rendered) =>
  [...card(rendered).querySelectorAll<HTMLElement>("[data-connection]")].map((row) => row.dataset.connection);
const row = (rendered: Rendered, id: string) => card(rendered).querySelector<HTMLElement>(`[data-connection="${id}"]`)!;
const detail = (rendered: Rendered, id: string) => row(rendered, id).querySelector(".models-row-detail");
const status = (rendered: Rendered, id: string) => row(rendered, id).querySelector(".models-row-status");
const menuButton = (rendered: Rendered, id: string) =>
  row(rendered, id).querySelector<HTMLButtonElement>("[data-menu]")!;
const menuItem = (id: string) => document.querySelector<HTMLElement>(`[role="menuitem"][data-value="${id}"]`)!;
const chooseAction = async (rendered: Rendered, connection: string, action: string) => {
  await click(menuButton(rendered, connection));
  await click(menuItem(action));
};
const panel = () => document.querySelector<HTMLElement>("[data-models-dialog]");
const catalog = () => document.querySelector<HTMLElement>("[data-models-catalog]")!;
const add = () => document.querySelector<HTMLButtonElement>("[data-models-add]")!;
const choice = (id: string) => catalog().querySelector<HTMLElement>(`[data-models-choice="${id}"]`)!;
const pick = async (id: string) => {
  await click(add());
  await click(choice(id));
};
/** A connected provider adds another account from its stack header's +, not from Connect providers. */
const addTo = (rendered: Rendered, stack: string) =>
  click(rendered.container.querySelector<HTMLButtonElement>(`[data-stack-add="${stack}"]`)!);
const inputFor = (scope: ParentNode, label: string) =>
  [...scope.querySelectorAll("label")].find((field) => field.textContent === label)!.querySelector("input")!;
const changeRegion = (select: HTMLSelectElement, value: string) =>
  act(async () => {
    select.value = value;
    select.dispatchEvent(new Event("change", { bubbles: true }));
  });
const press = (node: Element, key: string) =>
  act(async () => node.dispatchEvent(new KeyboardEvent("keydown", { bubbles: true, cancelable: true, key })));

test("Connect is the last row and opens a focused picker", async () => {
  const rendered = await render(mockModels.empty);
  const personal = card(rendered).querySelector<HTMLElement>('[data-models-section="personal"]')!;
  expect(personal.textContent).toContain("Your connections");
  expect(personal.querySelectorAll("[data-models-add]").length).toBe(1);
  expect(personal.querySelector(".models-rows")?.lastElementChild).toBe(add());
  expect(add().textContent).toBe("Connect providers");
  expect(add().dataset.variant).toBe("ghost");
  expect(add().getAttribute("aria-expanded")).toBe("false");
  expect(document.querySelector("[data-models-catalog]")).toBeNull();
  await click(add());
  expect(add().getAttribute("aria-expanded")).toBe("true");
  expect(document.activeElement?.getAttribute("aria-label")).toBe("Search providers");
  expect(choice("claude-login")).toBeNull();
  expect(choice("ollama")).toBeNull();
  expect(choice("claude")).not.toBeNull();
  expect(choice("chatgpt")).not.toBeNull();
  expect(choice("codex-login")).toBeNull();
  expect(choice("gemini-login")).toBeNull();
  expect(choice("google")).not.toBeNull();
  expect(choice("lm-studio")).toBeNull();
  expect(choice("endpoint").textContent).toContain("Add custom provider");
});

test("Claude Connect keeps the paste option when Claude Code is missing", async () => {
  const rendered = await render({ ...mockModels.empty, claudeCodeAvailable: false });
  await pick("claude");
  const dialog = panel()!;
  expect(dialog.dataset.modelsDialog).toBe("claude");
  expect(dialog.textContent).toContain("Needs Claude Code on this Mac");
  expect(action(dialog, "connectClaude")!.disabled).toBe(true);
  const setupTokenTab = [...dialog.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("Setup token"),
  )!;
  await click(setupTokenTab);
  expect(action(dialog, "connectClaudeToken")!.disabled).toBe(true);
  expect(dialog.querySelector("[data-models-claude-paste]")).not.toBeNull();
  expect(rendered.provider.modelRuns).toEqual([]);
});

test("Local Models groups connections by provider stack and omits Move up / Move down", async () => {
  const rendered = await render(mockModels.macLogins);
  expect(connectionIds(rendered)).toEqual(["codex-login", "chatgpt", "claude-login", "claude-token", "openrouter-key"]);
  expect(card(rendered).querySelector(".models-rows")?.lastElementChild).toBe(add());
  expect(add().textContent).toBe("Connect providers");
  await click(card(rendered).querySelector('[data-menu="connection-codex-login"]')!);
  expect(document.querySelector('[role="menuitem"][data-value="moveUp"]')).toBeNull();
  expect(document.querySelector('[role="menuitem"][data-value="moveDown"]')).toBeNull();
});

test("weekly usage overview groups provider accounts and labels missing quota data", async () => {
  const rendered = await render(mockModels.macLogins);
  const nowSeconds = Math.floor(Date.now() / 1000);
  const usage = (id: string, family: ProviderAccount["family"], name: string, weekly: number): ProviderAccount => ({
    id,
    family,
    name,
    home: null,
    shadowOf: null,
    signedIn: true,
    plan: "pro",
    email: `${id}@example.com`,
    enabled: true,
    builtin: true,
    usage: { windows: [{ id: "weekly", usedPercent: weekly, resetsAt: nowSeconds + 3600 }] },
  });
  await act(async () => {
    rendered.provider.setHarnesses({
      ...rendered.provider.harnesses,
      accounts: [
        usage("codex-login", "codex", "Work Codex", 51),
        usage("claude-login", "claude", "Personal Claude", 84),
      ],
    });
  });
  await settle();

  const overview = card(rendered).querySelector<HTMLElement>("[data-models-usage-overview]")!;
  expect(overview.querySelector(".models-usage-overview-title")?.textContent).toBe("Weekly usage");
  expect(overview.querySelectorAll("[data-models-usage-account]")).toHaveLength(5);
  expect(overview.querySelector('[data-models-usage-account="codex-login"]')?.textContent).toContain("51%");
  expect(overview.querySelector('[data-models-usage-account="claude-login"]')?.textContent).toContain("84%");
  expect(overview.querySelector('[data-models-usage-account="claude-login"] [data-tone="warn"]')).not.toBeNull();
  expect(overview.querySelectorAll(".models-usage-overview-unavailable")).toHaveLength(3);
  expect(overview.textContent).toContain("Resets in ");
  expect(
    overview.querySelector('[data-models-usage-account="chatgpt"] .models-usage-overview-account-copy span')
      ?.textContent,
  ).toBe("alex@work.example.com");
});

test("weekly usage overview respects missing, grouped, expired and seven-day provider windows", async () => {
  const rendered = await render(mockModels.macOnly);
  const overview = () => card(rendered).querySelector<HTMLElement>("[data-models-usage-overview]")!;
  const update = async (state: Partial<typeof rendered.provider.harnesses>) => {
    await act(async () => rendered.provider.setHarnesses({ ...rendered.provider.harnesses, accounts: [], ...state }));
    await settle();
  };
  await update({ loading: true });
  expect(overview().textContent).toContain("Loading…");
  await update({ loading: false, problem: "unreachable" });
  expect(overview().textContent).toContain("Usage unavailable");
  await update({
    problem: null,
    nativeUsage: {
      "codex-login": {
        windows: [
          { id: "session", usedPercent: 60 },
          { id: "weekly_opus", windowMins: 10080, usedPercent: 100 },
        ],
      },
      "claude-login": { windows: [{ id: "weekly", usedPercent: 98, resetsAt: 1 }] },
    },
  });
  expect(overview().querySelectorAll(".models-usage-overview-unavailable")).toHaveLength(1);
  expect(overview().querySelector(".models-usage-value")?.textContent).toBe("0%");
  expect(overview().textContent).not.toContain("Resets in");
  await update({
    nativeUsage: {
      "codex-login": { windows: [{ id: "secondary", windowMins: 10080, usedPercent: 80 }] },
      "claude-login": { windows: [{ id: "weekly", usedPercent: 130 }] },
    },
  });
  expect(overview().querySelector('[data-tone="warn"] .models-usage-value')?.textContent).toBe("80%");
  expect(overview().querySelector('[data-tone="critical"] .models-usage-value')?.textContent).toBe("100%");
});

test.each([mockModels.empty, mockModels.signedOut])(
  "weekly usage overview hides without signed-in accounts",
  async (models) => {
    expect(card(await render(models)).querySelector("[data-models-usage-overview]")).toBeNull();
  },
);

test("weekly usage overview is local to Models, including Settings search", async () => {
  const rendered = await render(mockModels.macOnly, "/settings/cloud");
  expect(card(rendered).querySelector("[data-models-usage-overview]")).toBeNull();
  const { exactSettingsDestination, modelSettingsMatches } = await import("./search");
  expect(modelSettingsMatches("weekly usage")).toEqual({ models: true, cloud: false });
  expect(exactSettingsDestination("weekly usage", false)).toEqual({ section: "models" });
});

test("OpenRouter stack child row omits Move up / Move down across stacks", async () => {
  const rendered = await render(mockModels.macLogins);
  await click(menuButton(rendered, "openrouter-key"));
  expect(document.querySelector('[role="menuitem"][data-value="moveUp"]')).toBeNull();
  expect(document.querySelector('[role="menuitem"][data-value="moveDown"]')).toBeNull();
});

test.each(["openrouter-key", "chatgpt", "claude-token"])(
  "%s has no on/off switch; turned off, it offers Turn On",
  async (id) => {
    const on = structuredClone(mockModels.macLogins);
    on.personal.connections.find((connection) => connection.id === id)!.enabled = true;
    const shown = await render(on);
    expect(row(shown, id).querySelector('[role="switch"]')).toBeNull();
    expect(row(shown, id).querySelector("[data-turn-on]")).toBeNull();
    shown.unmount();
    const off = structuredClone(mockModels.macLogins);
    off.personal.connections.find((connection) => connection.id === id)!.enabled = false;
    const rendered = await render(off);
    await click(row(rendered, id).querySelector<HTMLElement>("[data-turn-on]")!);
    expect(rendered.provider.modelRuns).toEqual([{ action: "enable", id, on: true }]);
  },
);

test("subscription rows keep their account details without a kind line or Cloud controls", async () => {
  const rendered = await render(mockModels.macLogins);
  for (const stackEl of card(rendered).querySelectorAll("[data-models-stack]")) {
    expect(stackEl.querySelector(".models-stack-parent .models-provider-mark")).not.toBeNull();
  }
  for (const connection of card(rendered).querySelectorAll("[data-connection]")) {
    // The menu, plus Turn On only on the account that is off.
    const off = connection.getAttribute("data-connection") === "openrouter-key";
    expect(connection.querySelectorAll("button")).toHaveLength(off ? 2 : 1);
    expect(connection.querySelector('[draggable="true"]')).toBeNull();
  }
  expect(row(rendered, "codex-login").textContent).toContain("alex@example.com");
  expect(row(rendered, "codex-login").textContent).toContain("ChatGPT Pro");
  expect(row(rendered, "claude-login").textContent).toContain("Claude Max");
  expect(row(rendered, "openrouter-key").textContent).toContain("API key");
  expect(status(rendered, "openrouter-key")?.textContent).toBe("Turned off");
  await click(menuButton(rendered, "codex-login"));
  expect(document.querySelector(".models-menu-details")?.textContent).toContain("ChatGPT Pro");
  const items = [...document.querySelectorAll('[role="menuitem"]')];
  expect(items.map((item) => item.textContent)).toEqual(["Reauthenticate", "Edit label", "Disconnect"]);
  expect(card(rendered).textContent).not.toMatch(/Cloud|This Mac/i);
  expect(items.every((item) => item.querySelector("svg"))).toBe(true);
});

test("Connect requests browser approval, displays the device code and closes on success", async () => {
  const rendered = await render(mockModels.macOnly, "/settings/cloud?provider=codex&open=1");
  expect(panel()?.dataset.modelsDialog).toBe("chatgpt");
  expect(rendered.provider.modelRuns).toEqual([]);
  await click(action(panel()!, "chatgptDeviceCode")!);
  await press(panel()!.querySelector(".models-dialog-heading")!, "Enter");
  await settle();
  const waiting = panel()!.querySelector('[data-chatgpt-device="waiting"]')!;
  expect(waiting.querySelector("code")?.textContent).toBe("MOCK-1234");
  expect(waiting.querySelector("[data-chatgpt-device-remaining]")?.textContent).toMatch(/^\d{1,2}:\d{2}$/);
  expect(waiting.textContent).toContain("Waiting for sign-in to complete");
  expect(waiting.querySelector("a")?.getAttribute("href")).toBe("https://auth.openai.com/codex/device");
  expect(action(waiting, "connectChatGPTDevice")?.disabled).toBe(true);
  const copy = [...waiting.querySelectorAll("button")].find((button) => button.textContent === "Copy")!;
  await click(copy);
  expect(rendered.provider.clipboard === "MOCK-1234").toBe(true);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true }]);

  jest.useFakeTimers();
  try {
    const { personal } = mockModels.chatgptForCloud;
    const original = personal.connections.find((c) => c.kind === "chatgpt-plan")!;
    const connection = { ...original, id: "chatgpt-2", email: "other@example.com" };
    await act(async () =>
      rendered.provider.setModels({
        ...mockModels.chatgptForCloud,
        personal: { ...personal, connections: [...personal.connections, connection] },
        chatgptDevice: { phase: "connected", id: connection.id },
      }),
    );
    expect(panel()?.textContent).toContain("Signed in as other@example.com");
    expect(detail(rendered, "chatgpt-2")?.textContent).toBeUndefined();
    await act(async () => jest.advanceTimersByTime(1500));
    expect(panel()).toBeNull();
  } finally {
    jest.useRealTimers();
  }
});

test("reconnecting a standalone ChatGPT row uses that account", async () => {
  const { personal } = mockModels.chatgptForCloud;
  const first = personal.connections.find((connection) => connection.kind === "chatgpt-plan")!;
  const second = { ...first, id: "chatgpt-2", email: "other@example.com" };
  const rendered = await render(
    {
      ...mockModels.chatgptForCloud,
      personal: { ...personal, connections: [first, second] },
      chatgptDevice: { phase: "connected", id: first.id },
    },
    "/settings/cloud",
  );
  await click(card(rendered).querySelector('[data-menu="connection-chatgpt-2"]')!);
  await click(document.querySelector('[role="menuitem"][data-value="signInAgain"]')!);
  expect(panel()?.textContent).toContain("Signed in as other@example.com");
  await click(action(panel()!, "connectChatGPT")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPT", id: second.id, servesCloud: true }]);
});

test.each([false, true])(
  "signing in to a disabled ChatGPT plan requests Cloud use only in Cloud Models (%s)",
  async (cloud) => {
    const models = structuredClone(mockModels.chatgptSignedOut);
    const plan = models.personal.connections.find((connection) => connection.kind === "chatgpt-plan")!;
    plan.enabled = false;
    const rendered = await render(models, cloud ? "/settings/cloud" : "/settings/models");
    await chooseAction(rendered, plan.id, "signInAgain");
    await click(action(panel()!, "connectChatGPT")!);
    expect(rendered.provider.modelRuns).toEqual([
      { action: "connectChatGPT", id: plan.id, ...(cloud && { servesCloud: true }) },
    ]);
  },
);

test("Cloud reauthentication of a disabled ChatGPT plan does not request turning it on", async () => {
  const models = structuredClone(mockModels.chatgptForCloud);
  const plan = models.personal.connections.find((connection) => connection.kind === "chatgpt-plan")!;
  plan.enabled = false;
  const rendered = await render(models, "/settings/cloud");
  await chooseAction(rendered, plan.id, "signInAgain");
  await click(action(panel()!, "connectChatGPT")!);
  await press(panel()!.querySelector("h2")!, "Escape");
  expect(rendered.provider.modelRuns).toEqual([
    { action: "connectChatGPT", id: plan.id, servesCloud: true },
    { action: "cancelChatGPT" },
  ]);
});

test("a sign-in from another build offers to reconnect the same row", async () => {
  const { personal } = mockModels.chatgptForCloud;
  const plan = personal.connections.find((connection) => connection.kind === "chatgpt-plan")!;
  const rendered = await render({
    ...mockModels.chatgptForCloud,
    personal: {
      ...personal,
      connections: [{ ...plan, signedIn: false, signInReason: "keychain_other_build" }],
    },
  });
  expect(status(rendered, plan.id)?.textContent).toBe(
    "This sign-in was saved by another cmux build. Sign in again to use it here.",
  );
  await click(menuButton(rendered, plan.id));
  expect(menuItem("signInAgain").textContent).toBe("Sign in again");
  await click(menuItem("signInAgain"));
  await click(action(panel()!, "connectChatGPT")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPT", id: plan.id }]);
});

test("a Kimi Code sign-in from another build directs cleanup to that build", async () => {
  const models = structuredClone(mockModels.empty);
  models.personal.connections.push({
    id: "kimi-plan",
    credentialInstance: "fixture-kimi",
    label: "Kimi Code",
    provider: "kimi",
    kind: "kimi-plan",
    families: ["opencode"],
    enabled: true,
    signedIn: false,
    signInReason: "keychain_other_build",
    servesCloud: true,
    defaultFor: [],
    email: null,
    plan: null,
  });
  const rendered = await render(models);
  expect(status(rendered, "kimi-plan")?.textContent).toBe(
    "Open the cmux build that saved this sign-in, disconnect it there, then connect it here again.",
  );
  await click(menuButton(rendered, "kimi-plan"));
  expect(menuItem("signInAgain")).toBeNull();
});

test("a Kimi Code approval that hits another build's keychain directs cleanup there", async () => {
  const rendered = await render(mockModels.empty);
  await pick("kimi-code");
  await click(action(panel()!, "connectChatGPTDevice")!);
  await act(async () =>
    rendered.provider.setModels({
      ...rendered.provider.models!,
      deviceProvider: "kimi",
      chatgptDevice: { phase: "failed", error: "keychain_other_build" },
    }),
  );
  expect(panel()?.querySelector("[role=alert]")?.textContent).toBe(
    "Open the cmux build that saved this sign-in, disconnect it there, then connect it here again.",
  );
  expect(action(panel()!, "connectChatGPTDevice")?.disabled).toBe(true);
});

test("API key validation, reveal, and successful submission use the existing key op", async () => {
  const rendered = await render(mockModels.empty);
  await pick("anthropic");
  const dialog = panel()!.closest('[role="dialog"]')!;
  const form = dialog.querySelector<HTMLFormElement>('[data-models-key-form="anthropic"]')!;
  const field = form.querySelector<HTMLInputElement>('input[type="password"]')!;
  expect(dialog.querySelector("h2")?.textContent).toBe("Connect Anthropic API");
  // The dialog is the key field alone: no "get your key" line under it.
  expect(dialog.querySelector("a")).toBeNull();
  expect(field.placeholder).toBe("e.g. sk-ant-…");
  expect(action(form, "addKey")!.disabled).toBe(true);
  await changeValue(field, "has\u0000controls");
  expect(action(form, "addKey")!.disabled).toBe(true);
  await changeValue(field, " \t sk-ant-secret-\n \u200B0123456789 \r");
  expect(action(form, "addKey")!.disabled).toBe(false);
  await click(form.querySelector('button[aria-label="Show secret"]')!);
  expect(field.type).toBe("text");
  await click(action(form, "addKey")!);
  expect(rendered.provider.modelRuns).toEqual([
    {
      action: "addKey",
      provider: "anthropic",
      key: "sk-ant-secret-0123456789",
      verifyAccess: true,
      servesCloud: false,
    },
  ]);
  expect(panel()).toBeNull();
  expect(connectionIds(rendered)).toEqual(["anthropic-key"]);
  expect(document.body.innerHTML).not.toContain("sk-ant-secret");
  expect(JSON.stringify(rendered.store.getSnapshot().models)).not.toContain("sk-ant-secret");
});

test("the picker groups subscriptions and all key providers, and filters by name or host", async () => {
  await render(mockModels.empty);
  await click(add());
  expect(
    [...catalog().querySelectorAll("[data-models-group]")].map((group) => group.getAttribute("aria-label")),
  ).toEqual(["Plans", "Coding agents", "API keys"]);
  expect(choice("openrouter").closest("[data-models-group]")?.getAttribute("aria-label")).toBe("API keys");
  expect(choice("opencode-go").closest("[data-models-group]")?.getAttribute("aria-label")).toBe("Plans");
  expect(choice("chatgpt").closest("[data-models-group]")?.getAttribute("aria-label")).toBe("Plans");
  // Related plans and keys occupy the same rows of one scroller.
  const keys = [...catalog().querySelectorAll('[data-models-group="keys"] [data-models-choice]')].map((row) =>
    row.getAttribute("data-models-choice"),
  );
  expect(keys.filter((_, index) => index % 2 === 0).slice(0, 4)).toEqual(["openai", "anthropic", "google", "xai"]);
  expect(new Set(keys).size).toBe(keys.length);
  expect(keys).toContain("bedrock");
  expect(choice("bedrock").closest("[data-models-group]")?.getAttribute("aria-label")).toBe("API keys");
  const search = document.activeElement as HTMLInputElement;
  await changeValue(search, "openrouter.ai");
  expect([...catalog().querySelectorAll("[data-models-choice]")]).toEqual([choice("openrouter"), choice("endpoint")]);
  await changeValue(search, "invalid query");
  expect(catalog().textContent).toContain("No providers match");
});

test("a search lists its matches as rows, and a lab's name finds its products", async () => {
  await render(mockModels.empty);
  await click(add());
  const search = document.activeElement as HTMLInputElement;
  expect(catalog().querySelector(".models-picker-columns")).not.toBeNull();
  await changeValue(search, "openai");
  // One list of full-width rows: no columns, no key grid.
  expect(catalog().querySelector(".models-picker-columns")).toBeNull();
  expect(catalog().querySelector(".models-picker-grid")).toBeNull();
  expect(choice("chatgpt").closest("[data-models-group]")?.getAttribute("aria-label")).toBe("Plans");
  expect(choice("openai").closest("[data-models-group]")?.getAttribute("aria-label")).toBe("API keys");
  await changeValue(search, "claude");
  expect(choice("anthropic")).not.toBeNull();
  await changeValue(search, "");
  expect(catalog().querySelector(".models-picker-columns")).not.toBeNull();
});

test("Cloudflare requires a vendor model ID and fills its URL from the account ID", async () => {
  const rendered = await render(mockModels.empty);
  await pick("cloudflare");
  const form = panel()!;
  const gateway = inputFor(form, "Gateway ID");
  const account = [...form.querySelectorAll("label")].find((label) => label.textContent === "Account ID")!;
  const model = form.querySelector<HTMLInputElement>('input[placeholder="vendor/model"]')!;
  expect(model.value).toBe("");
  expect(form.querySelector("[data-models-check]")).toBeNull();
  expect(gateway.value).toBe("default");
  const id = "1234567890abcdef1234567890abcdef";
  await changeValue(account.querySelector("input")!, id);
  await changeValue(gateway, "work-models");
  const connect = action(form, "addEndpoint")!;
  await changeValue(form.querySelector('input[type="password"]')!, "cloudflare-fixture");
  expect(connect.disabled).toBe(true);
  await changeValue(model, "@cf/vendor/model");
  expect(connect.disabled).toBe(true);
  await changeValue(model, "openai/gpt-4.1");
  expect(connect.disabled).toBe(false);
  await click(connect);
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).toMatchObject({
    preset: "cloudflare",
    baseUrl: `https://gateway.ai.cloudflare.com/v1/${id}/work-models/compat`,
    model: "openai/gpt-4.1",
  });
});

test("editing a legacy Cloudflare name preserves every saved model in order", async () => {
  const models = ["@cf/meta/llama-3.1-8b-instruct", "openai/gpt-4.1"];
  const rendered = (page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.agents.addEndpoint({
        kind: "openai-endpoint",
        id: "legacy-cloudflare",
        name: "Legacy gateway",
        baseUrl: "https://gateway.ai.cloudflare.com/v1/1234567890abcdef1234567890abcdef/default/compat",
        model: models.join(","),
        apiKey: "fixture-key",
      });
      provider.models = structuredClone(mockModels.empty);
      provider.models.personal.connections.push(provider.agents.modelEndpoint("legacy-cloudflare")!);
    },
  }));
  await chooseAction(rendered, "legacy-cloudflare", "edit");
  expect(panel()?.querySelector('input[placeholder="vendor/model"]')).not.toBeNull();
  expect([...panel()!.querySelectorAll(".models-model-list li > span")].map((model) => model.textContent)).toEqual(
    models,
  );
  await changeValue(inputFor(panel()!, "Name"), "Renamed gateway");
  await click(action(panel()!, "addEndpoint")!);
  expect(panel()).toBeNull();
  expect(rendered.provider.agents.modelEndpoint("legacy-cloudflare")).toMatchObject({
    label: "Renamed gateway",
    endpoint: { models },
  });
});

test("a DeepSeek key uses the existing endpoint save with the catalog URL and discovered models", async () => {
  const rendered = await render(mockModels.empty);
  await pick("deepseek");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  expect(panel()?.querySelector("a")).toBeNull();
  expect(form.querySelector('input[type="url"]')).toBeNull();
  await changeValue(form.querySelector('input[type="password"]')!, "sk-deepseek-fixture");
  await click(action(form, "addEndpoint")!);
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).toMatchObject({
    name: "DeepSeek",
    kind: "openai-endpoint",
    baseUrl: "https://api.deepseek.com",
    apiKey: "sk-deepseek-fixture",
    model: "*",
  });
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).not.toHaveProperty(
    "servesCloud",
  );
  expect(panel()).toBeNull();
});

test("Connect enables supported subscriptions and excludes unsupported providers", async () => {
  await render(mockModels.empty);
  await click(add());
  expect(catalog().querySelectorAll('[aria-disabled="true"]')).toHaveLength(0);
  expect(choice("grok")?.getAttribute("aria-disabled")).toBeNull();
  expect(choice("copilot")?.getAttribute("aria-disabled")).toBeNull();
  expect(catalog().textContent).not.toContain("Soon");
  for (const id of ["cursor", "perplexity", "vertex"]) expect(Boolean(choice(id))).toBe(false);
  for (const id of ["bedrock", "azure", "meta", "xai", "grok", "copilot", "morph", "antigravity"])
    expect(Boolean(choice(id))).toBe(true);
  // Antigravity covers the Google models: the picker has no Gemini plan (listedInConnectPicker).
  expect(Boolean(choice("gemini"))).toBe(false);
});

test("detected Gemini, Grok and Cursor sign-ins render in provider stacks, named Account 1 with no email", async () => {
  const detected = [
    ["grok", "Grok Build"],
    ["cursor", "Cursor"],
    ["gemini", "Gemini CLI"],
  ].map(([provider, label]) => ({
    id: provider === "gemini" ? "gemini-login" : provider + "-native-login",
    kind: "native-login" as const,
    provider,
    families: [provider],
    label,
    email: null,
    plan: null,
    signedIn: true,
    enabled: true,
    defaultFor: [],
    servesCloud: false,
  }));
  const rendered = await render({
    ...mockModels.macOnly,
    personal: {
      ...mockModels.macOnly.personal,
      connections: [...mockModels.macOnly.personal.connections, ...detected],
    },
  });
  for (const { id, label } of detected) {
    // The CLI's own name ("Grok Build") says nothing about whose account it is.
    expect(row(rendered, id).querySelector(".models-connection-name")?.textContent).toBe("Account 1");
    expect(row(rendered, id).textContent).not.toContain(label);
    // A Google CLI sign-in names its account; the others, with no known plan, name nothing.
    expect(row(rendered, id).querySelector(".models-row-plan")?.textContent).toBe(
      id.startsWith("gemini") ? "Google account" : undefined,
    );
  }
  expect(connectionIds(rendered)).toEqual([
    "codex-login",
    "claude-login",
    "grok-native-login",
    "cursor-native-login",
    "gemini-login",
  ]);
  // Cursor has no addable method in the catalog, so its stack omits "+ Add another".
  expect(card(rendered).querySelector('[data-models-stack="provider:cursor"] [data-stack-add]')).toBeNull();
});

test.each([
  ["https://team.openai.azure.com/", "https://team.openai.azure.com/openai/v1"],
  ["https://team.cognitiveservices.azure.com", "https://team.cognitiveservices.azure.com/openai/v1"],
  ["https://team.services.ai.azure.com/openai/v1", "https://team.services.ai.azure.com/openai/v1"],
])("Azure saves %s and the deployment name typed in the form", async (input, baseUrl) => {
  const rendered = await render(mockModels.empty);
  await pick("azure");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  const url = form.querySelector<HTMLInputElement>('input[type="url"]')!;
  expect(url.placeholder).toBe("https://<resource>.openai.azure.com/openai/v1");
  await changeValue(url, input);
  await changeValue(form.querySelector('input[type="password"]')!, "azure-test-key");
  const connect = action(form, "addEndpoint")!;
  expect(connect.disabled).toBe(true);
  expect(form.textContent).toContain("Deployment name");
  await changeValue(form.querySelector('input[type="text"]')!, "my-team-deployment");
  await click(connect);
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).toMatchObject({
    kind: "openai-endpoint",
    name: "Azure OpenAI (team)",
    baseUrl,
    apiKey: "azure-test-key",
    model: "my-team-deployment",
  });
});

test("editing Azure keeps the deployment field and requires a new key for a different URL", async () => {
  const rendered = (page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.agents.addEndpoint({
        kind: "openai-endpoint",
        id: "my-azure",
        name: "My Azure",
        baseUrl: "https://old.openai.azure.com/openai/v1",
        model: "old-deployment",
        apiKey: "old-key",
      });
      provider.models = structuredClone(mockModels.empty);
      provider.models.personal.connections.push(provider.agents.modelEndpoint("my-azure")!);
    },
  }));
  await chooseAction(rendered, "my-azure", "edit");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  expect(!!form.querySelector("[data-models-check]")).toBe(false);
  expect(form.textContent).toContain("Deployment name");
  expect(form.textContent).toContain("Leave empty to keep the current key.");
  const url = form.querySelector<HTMLInputElement>('input[type="url"]')!;
  const deployment = form.querySelector<HTMLInputElement>(".models-manual-model input")!;
  const save = action(form, "addEndpoint")!;
  await changeValue(url, "https://new.openai.azure.com/openai/deployments/demo/embeddings");
  expect(form.querySelector('[role="alert"]')?.textContent).toContain("/openai/v1");
  await changeValue(url, "https://new.openai.azure.com/openai/v1/chat/completions");
  expect(form.querySelector('[role="alert"]')?.textContent).toContain("/openai/v1");
  await changeValue(url, "https://new.openai.azure.com/openai/v1?api-version=1");
  expect(form.querySelector('[role="alert"]')?.textContent).toContain("query string");
  await changeValue(url, "https://proxy.example.com/openai/v1");
  await changeValue(deployment, "bad deployment");
  expect(deployment.getAttribute("aria-invalid")).toBe("true");
  expect(form.querySelector('[role="alert"]')?.textContent).toContain("spaces");
  await changeValue(deployment, "new-deployment");
  expect(save.disabled).toBe(true);
  expect(rendered.provider.agents.keys.get("my-azure")).toBe("old-key");
  await changeValue(form.querySelector('input[type="password"]')!, "new-key");
  expect(save.disabled).toBe(false);
  await click(save);
  expect(rendered.provider.log.filter(({ op }) => op === "cmux.chief.backend.add").at(-1)?.params).toMatchObject({
    id: "my-azure",
    preset: "azure",
    name: "My Azure",
    apiKey: "new-key",
    baseUrl: "https://proxy.example.com/openai/v1",
    model: "new-deployment",
  });
  await chooseAction(rendered, "my-azure", "edit");
  expect(panel()?.textContent).toContain("Deployment name");
  expect(panel()?.querySelector("[data-models-check]")).toBeNull();
});

test("Bedrock connects in the selected region with every model it lists", async () => {
  const rendered = await render(mockModels.empty);
  await pick("bedrock");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  const region = form.querySelector("select")!;
  expect(region.value).toBe("us-east-1");
  const baseUrl = "https://bedrock-mantle.us-west-2.api.aws/v1";
  await changeRegion(region, "us-west-2");
  await changeValue(form.querySelector('input[type="password"]')!, "bedrock-test-key");
  await click(action(form, "addEndpoint")!);
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).toMatchObject({
    kind: "openai-endpoint",
    name: "Amazon Bedrock (us-west-2)",
    baseUrl,
    apiKey: "bedrock-test-key",
    model: "*",
  });
});

test("Meta requires a key and saves the Model API preset", async () => {
  const rendered = await render(mockModels.empty);
  await pick("meta");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  expect(panel()?.querySelector("a")).toBeNull();
  const connect = action(form, "addEndpoint")!;
  expect(connect.disabled).toBe(true);
  await changeValue(form.querySelector('input[type="password"]')!, "meta-test-key");
  await click(connect);
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).toMatchObject({
    kind: "openai-endpoint",
    preset: "meta",
    baseUrl: "https://api.meta.ai/v1",
    apiKey: "meta-test-key",
    model: "*",
  });
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).not.toHaveProperty(
    "servesCloud",
  );
  await chooseAction(rendered, "meta-model-api", "edit");
  const edit = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  expect(edit.querySelector("[data-models-check]")).toBeNull();
  await changeValue(edit.querySelector('input[type="url"]')!, "https://meta-proxy.example.com/v1/completions");
  expect(action(edit, "addEndpoint")!.disabled).toBe(true);
  await changeValue(edit.querySelector('input[type="password"]')!, "meta-new-key");
  await click(action(edit, "addEndpoint")!);
  expect(rendered.provider.log.filter(({ op }) => op === "cmux.chief.backend.add").at(-1)?.params).toMatchObject({
    id: "meta-model-api",
    preset: "meta",
    apiKey: "meta-new-key",
    baseUrl: "https://meta-proxy.example.com/v1",
  });
});

test.each([
  ["ollama", "Ollama", "http://localhost:11434/v1"],
  ["lm-studio", "LM Studio", "http://localhost:1234/v1"],
])("the legacy %s link opens the custom provider dialog with the local preset", async (id, name, base) => {
  await render(mockModels.empty, `/settings/models?provider=${id}`);
  expect(document.querySelector("[data-models-catalog]")).toBeNull();
  expect(panel()?.querySelector("h2")?.textContent).toBe(`Connect ${name}`);
  expect(panel()?.querySelector('input[type="text"]')).toHaveProperty("value", name);
  expect(panel()?.querySelector('input[type="url"]')).toHaveProperty("value", base);
});

test("cmux://settings/models/add opens Connect", async () => {
  await render(mockModels.empty, "/settings/models?focus=models.add");
  await settle();
  expect(document.activeElement?.matches(".models-search input")).toBe(true);
  expect(panel()).toBeNull();
});

test("Cloud picker routes open the existing connection forms, including a repeated choice", async () => {
  const rendered = await render(mockModels.empty, "/settings/models?focus=models.add.anthropic.first");
  expect(panel()?.querySelector('[data-models-key-form="anthropic"]')).not.toBeNull();
  await press(panel()!.querySelector("h2")!, "Escape");
  expect(panel()).toBeNull();
  await act(async () => rendered.history.push("/settings/models?focus=models.add.anthropic.second"));
  expect(panel()?.querySelector('[data-models-key-form="anthropic"]')).not.toBeNull();
  await act(async () => rendered.history.push("/settings/models?focus=models.add.claude.third"));
  expect(panel()?.querySelector("[data-models-claude-form]")).not.toBeNull();
  await act(async () => rendered.history.push("/settings/models?focus=models.add.chatgpt.fourth"));
  const deviceTab = [...panel()!.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("Device code"),
  )!;
  await click(deviceTab);
  expect(panel()?.querySelector('[data-models-way="chatgpt"]')).not.toBeNull();
});

test("a member sees no team connections section or member rules", async () => {
  const rendered = await render(mockModels.member);
  expect(card(rendered).querySelector('[data-models-section="members"]')).toBeNull();
  expect(card(rendered).querySelector('[data-models-section="organization"]')).toBeNull();
  expect(card(rendered).textContent).not.toContain("Team connections");
  expect(card(rendered).textContent).not.toContain("Owners and admins manage these.");
});

test("an owner sees no team connections section", async () => {
  const rendered = await render(mockModels.macLogins);
  expect(card(rendered).querySelector('[data-models-section="organization"]')).toBeNull();
  expect(card(rendered).querySelector("[data-org-key]")).toBeNull();
  expect(card(rendered).textContent).not.toContain("Shared model keys for this team.");
  expect(card(rendered).textContent).not.toContain("No organization connections yet.");
});

test("an owner sees no connection policy or member rules on Models", async () => {
  const rendered = await render(mockModels.macLogins);
  expect(card(rendered).querySelector('[data-models-section="policy"]')).toBeNull();
  expect(card(rendered).querySelector('[data-models-section="members"]')).toBeNull();
  expect(card(rendered).querySelector('[data-models-row="spread"]')).toBeNull();
  expect(card(rendered).textContent).not.toContain("Spread usage across my subscriptions");
});

test("Escape closes an in-flight device dialog and cancels the attempt", async () => {
  const device = mockChatGPTDevice();
  const rendered = await render(
    { ...mockModels.macOnly, chatgptDevice: device },
    "/settings/cloud?focus=card.cloudModels&provider=chatgpt&open=1",
  );
  const waiting = panel()!.querySelector('[data-chatgpt-device="waiting"]')!;
  expect(waiting.querySelector("code")?.textContent === device.userCode).toBe(true);
  expect(rendered.provider.modelRuns).toEqual([]);
  const link = waiting.querySelector("a")!;
  expect(link.textContent).toBe("auth.openai.com");
  expect(link.getAttribute("href")).toBe(device.verificationURL);
  await click(link);
  await press(panel()!.querySelector("h2")!, "Escape");
  expect(rendered.provider.modelRuns).toEqual([{ action: "openChatGPTDevice" }, { action: "cancelChatGPTDevice" }]);
  expect(panel()).toBeNull();
  await settle();
  expect(document.activeElement).toBe(add());
});

test("ChatGPT signs in with a device code without browser button, in models", async () => {
  // The Mac's Codex stack drawer: Device code sends connectChatGPTDevice cleanly, even when an earlier
  // browser sign-in left an error, and the old standalone browser form never shows beside it.
  const rendered = await render({ ...mockModels.empty, chatgpt: mockModels.chatgptError.chatgpt }, "/settings/models");
  await pick("chatgpt");
  const dialog = panel()!;
  expect(action(dialog, "connectChatGPT")).toBeNull();
  expect(action(dialog, "retryChatGPT")).toBeNull();
  expect(dialog.querySelector("[data-chatgpt]")).toBeNull();
  const deviceTab = [...dialog.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("Device code"),
  );
  if (deviceTab) await click(deviceTab);
  await click(action(dialog, "connectChatGPTDevice")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true }]);
  await act(async () => rendered.provider.setModels(mockModels.chatgptForCloud));
  expect(connectionIds(rendered).filter((id) => id === "chatgpt")).toEqual(["chatgpt"]);
});

test("ChatGPT signs in with the browser first, a code as the fallback, in cloud", async () => {
  // Leo, 2026-12-08: "where is sign in with chatgpt. we're an open source app; we should be able to do it."
  const rendered = await render({ ...mockModels.empty, chatgpt: mockModels.chatgptError.chatgpt }, "/settings/cloud");
  await pick("chatgpt");
  const dialog = panel()!;
  const primary = action(dialog, "connectChatGPT")!;
  expect(primary.textContent).toContain("Sign in with ChatGPT");
  expect(primary.getAttribute("type")).toBe("submit");
  expect(action(dialog, "connectChatGPTDevice")).toBeNull();
  // One primary: the code is a link, never a second button in the footer.
  expect(dialog.querySelectorAll(".models-footer-buttons button")).toHaveLength(2);
  await click(action(dialog, "chatgptDeviceCode")!);
  await click(action(panel()!, "connectChatGPTDevice")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true }]);
  await act(async () => rendered.provider.setModels(mockModels.chatgptForCloud));
  expect(connectionIds(rendered).filter((id) => id === "chatgpt")).toEqual(["chatgpt"]);
});

test("a ChatGPT browser sign-in already running still shows its wait, and Cancel stops it", async () => {
  const rendered = await render(mockModels.chatgptPending);
  await addTo(rendered, "codex");
  expect(panel()?.querySelector('[data-chatgpt="pending"]')?.textContent).toContain(
    "Waiting for you to sign in to ChatGPT",
  );
  expect(action(panel()!, "connectChatGPTDevice")).toBeNull();
  await click(action(panel()!, "cancelChatGPT")!);
  expect(rendered.provider.modelRuns.at(-1)).toEqual({ action: "cancelChatGPT" });
  expect(rendered.store.getSnapshot().models?.chatgpt.attempt).toBeNull();
});

test.each([
  ["expired_token", "The ChatGPT sign-in code expired."],
  ["access_denied", "ChatGPT sign-in was canceled or access was denied."],
  ["network", "Couldn't reach ChatGPT. Check your connection."],
  ["already_signed_in", "This ChatGPT account is already connected."],
  ["no_chatgpt_account", "didn't allow use of its plan"],
  ["keychain_locked", "Unlock your Mac's keychain to use ChatGPT."],
  ["keychain_other_build", "This sign-in was saved by another cmux build. Sign in again to use it here."],
])("a device failure (%s) gives a reason and allows retry", async (error, message) => {
  const rendered = await render(chatgptDeviceError(error), "/settings/cloud?focus=card.cloudModels&provider=chatgpt");
  const row = panel()!;
  expect(row.querySelector("[role=alert]")?.textContent).toContain(message);
  const retry = action(row, "connectChatGPTDevice")!;
  expect(retry.textContent).toContain("Try again");
  await click(retry);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true }]);
  expect(row.querySelector('[data-chatgpt-device="waiting"]')).not.toBeNull();
});

test("an expired waiting code offers a new code in one gesture", async () => {
  const device = { ...mockChatGPTDevice(), expiresAt: Math.floor(Date.now() / 1000) - 1 };
  const rendered = await render(
    { ...mockModels.macOnly, chatgptDevice: device },
    "/settings/cloud?focus=card.cloudModels&provider=chatgpt&open=1",
  );
  const row = panel()!;
  expect(row.querySelector("[data-chatgpt-device-remaining]")?.textContent).toBe("0:00");
  expect(row.querySelector("[role=alert]")?.textContent).toContain("code expired");
  const retry = action(row, "connectChatGPTDevice")!;
  expect(retry.textContent).toContain("Try again");
  await click(retry);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true }]);
});

test.each([
  ["starting", "Getting a sign-in code…"],
  ["cancelling", "Cancelling…"],
] as const)("the device %s state shows progress", async (phase, label) => {
  await render({ ...mockModels.macOnly, chatgptDevice: { phase } }, "/settings/cloud");
  const row = panel()!;
  expect(row.querySelector(`[data-chatgpt-device="${phase}"] output`)?.textContent).toContain(label);
  expect(row.querySelector("button[aria-keyshortcuts=Escape]")).not.toBeNull();
});

test("Models shows the key and local subscription rows with their plan/method tags", async () => {
  const state = runMockModels(mockModels.macLogins, {
    action: "addKey",
    provider: "openai",
    key: "fixture",
  });
  const rendered = await render(state);
  expect(row(rendered, "openai-key").textContent).toContain("API key");
  expect(row(rendered, "codex-login").textContent).toContain("ChatGPT Pro");
  expect(row(rendered, "claude-login").textContent).toContain("Claude Max");
});

test("Mac Claude sign-in opens in the browser and cancels when the dialog closes", async () => {
  const rendered = await render(mockModels.macOnly, "/settings/models?focus=models.add.claude&open=picker");
  expect(panel()?.querySelector("h2")?.textContent).toBe("Connect with Claude");
  expect(panel()?.querySelector("[data-models-claude-form] input")).toBeNull();
  await click(action(panel()!, "connectClaude")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectClaude", cloud: false }]);
  expect(panel()?.textContent).toContain("Finish signing in in your browser.");
  expect(action(panel()!, "connectClaude")?.disabled).toBe(true);
  await press(panel()!.querySelector("h2")!, "Escape");
  expect(rendered.provider.modelRuns.at(-1)).toEqual({ action: "cancelClaudeLogin", cloud: false });
  expect(panel()).toBeNull();
  expect(document.activeElement).toBe(add());
});

test("Claude signs out from the detected row menu", async () => {
  const rendered = await render(mockModels.macOnly);
  await chooseAction(rendered, "claude-login", "signOutClaude");
  expect(rendered.provider.modelRuns).toEqual([{ action: "signOutClaude", cloud: false }]);
});

test("Cloud Claude Connect starts setup with no machine and Escape cancels it", async () => {
  const rendered = await render(
    { ...mockModels.empty, cloudClaudeLogin: { phase: "idle", error: null } },
    "/settings/cloud",
  );
  const cloudModels = card(rendered);
  const trigger = add();
  expect(cloudModels.textContent).not.toContain("Sign in from your first Cloud chat");
  await pick("claude");
  const dialog = panel()!;
  // A sign-in dialog is its title and one action: no paragraph.
  expect(dialog.querySelector(".models-dialog-heading p")).toBeNull();
  expect(action(dialog, "connectClaude")?.disabled).toBe(false);
  await click(action(dialog, "connectClaude")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectClaude", cloud: true }]);
  expect(panel()?.querySelector('[data-login="preparing"] output')?.textContent).toBe("Setting up your Cloud machine…");
  const connecting = action(panel()!, "connectClaude");
  expect(connecting?.disabled).toBe(true);
  expect(connecting?.querySelector(".cv-spinner")).not.toBeNull();
  expect(add()).toBe(trigger);
  expect(cloudModels.textContent).toContain("No connections yet.");
  await press(panel()!.querySelector("h2")!, "Escape");
  expect(rendered.provider.modelRuns.at(-1)).toEqual({ action: "cancelClaudeLogin", cloud: true });
  expect(panel()).toBeNull();
  expect(document.activeElement).toBe(trigger);
  expect(rendered.store.getSnapshot().models?.cloudClaudeLogin?.phase).toBe("idle");
});

test("Cloud Claude setup failure offers Try again", async () => {
  const rendered = await render(
    { ...mockModels.empty, cloudClaudeLogin: { phase: "failed", error: "machine_start_failed" } },
    "/settings/cloud?focus=card.cloudModels&provider=claude",
  );
  const dialog = panel()!;
  expect(dialog.querySelector("[role=alert]")?.textContent).toBe("Your Cloud machine did not start. Try again.");
  const retry = action(dialog, "connectClaude")!;
  expect(retry.textContent).toContain("Try again");
  await click(retry);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectClaude", cloud: true }]);
  expect(panel()?.querySelector('[data-login="preparing"]')).not.toBeNull();
  await act(async () =>
    rendered.provider.setModels({
      ...mockModels.empty,
      cloudClaudeLogin: { phase: "approving", error: null, machineName: "Cloud machine" },
    }),
  );
  expect(panel()?.textContent).toContain("Finish signing in in your browser.");
});

test("Cloud sign-in clears the fallback code when it is submitted", async () => {
  const rendered = await render(
    { ...mockModels.empty, cloudClaudeLogin: { phase: "code", error: null } },
    "/settings/cloud?focus=card.cloudModels&provider=claude",
  );
  const dialog = panel()!;
  const field = dialog.querySelector<HTMLInputElement>('input[type="password"]')!;
  expect(action(dialog, "finishClaudeLogin")?.disabled).toBe(true);
  await changeValue(field, "fixture#code");
  await click(action(dialog, "finishClaudeLogin")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "finishClaudeLogin", cloud: true, code: "fixture#code" }]);
  expect(panel()?.querySelector("input")).toBeNull();
  expect(JSON.stringify(rendered.store.getSnapshot().models)).not.toContain("fixture#code");
});

test.each([
  ["approving", null, "Finish signing in in your browser.", true],
  ["cancelling", null, "Cancelling…", true],
  ["failed", "expired", "The sign-in expired. Start again.", false],
  ["failed", "failed", "Sign-in didn't finish. Try again.", false],
  ["disabled", "cli_missing", "Couldn’t start Claude sign-in.", false],
  ["disabled", "shared_machine", "Only the machine's owner can connect Claude here", true],
  ["disabled", "unsupported", "Update", true],
  ["disabled", "update_claude", "Update Claude Code", false],
  ["connected", null, "Connected", true],
] as const)("Claude Cloud shows %s (%s)", async (phase, error, copy, disabled) => {
  await render(
    { ...mockModels.empty, cloudClaudeLogin: { phase, error } },
    "/settings/cloud?focus=card.cloudModels&provider=claude",
  );
  const dialog = panel()!;
  expect(dialog.querySelector("h2")?.textContent).toBe("Connect Claude on Cloud");
  expect(dialog.textContent).toContain(copy);
  expect(dialog.querySelector("[data-models-claude-form] input")).toBeNull();
  expect(action(dialog, "connectClaude")?.disabled).toBe(disabled);
});

test("Claude names the configured API key's precedence", async () => {
  await render(
    { ...mockModels.macOnly, claudeLogin: { phase: "idle", error: null, apiKey: true } },
    "/settings/models?focus=models.add.claude",
  );
  expect(panel()?.textContent).toContain("Claude Code uses its configured API key before your Claude plan.");
});

test("a legacy Claude row can reconnect with machine sign-in", async () => {
  const rendered = await render(mockModels.claudeTokenOnly, "/settings/cloud");
  expect(connectionIds(rendered)).toEqual(["claude-token"]);
  const row = document.querySelector<HTMLElement>('[data-connection="claude-token"]')!;
  expect(row.querySelector(".models-connection-name")?.textContent).toBe(
    mockModels.claudeTokenOnly.personal.connections.find((connection) => connection.id === "claude-token")?.label,
  );
  expect(row.querySelector(".models-row-detail")).toBeNull();
  expect(status(rendered, "claude-token")).toBeFalsy();
  const reconnect = row.querySelector<HTMLButtonElement>('[data-connection-action="reconnect"]')!;
  expect(reconnect.textContent).toBe("Reconnect");
  expect(reconnect.dataset.variant).toBe("solid");
  await click(reconnect);
  await click(action(panel()!, "connectClaude")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectClaude", cloud: true, replace: "claude-token" }]);
});

test("a local Claude setup token offers Rename and Disconnect without Reauthenticate", async () => {
  const rendered = await render(mockModels.macLogins);
  await click(row(rendered, "claude-token").querySelector('[data-menu="connection-claude-token"]')!);
  expect(Boolean(menuItem("signInAgain"))).toBe(false);
  expect(menuItem("rename")).not.toBeNull();
  expect(menuItem("remove")).not.toBeNull();
});

test("Reconnect waits for the new Claude result when the previous login was connected", async () => {
  const initial = { phase: "connected", error: null, completion: "previous-login" } as const;
  const models = { ...mockModels.claudeTokenOnly, cloudClaudeLogin: initial };
  const rendered = await render(models, "/settings/cloud");
  const reconnect = row(rendered, "claude-token").querySelector<HTMLButtonElement>(
    '[data-connection-action="reconnect"]',
  )!;
  await click(reconnect);
  const held = Promise.withResolvers<void>();
  rendered.provider.modelsReadHold = held.promise;
  await click(action(panel()!, "connectClaude")!);
  expect(panel()).not.toBeNull();
  await act(async () => rendered.provider.setModels({ ...models, cloudClaudeLogin: { ...initial } }));
  expect(panel()).not.toBeNull();
  await act(async () => {
    rendered.provider.setModels({ ...models, cloudClaudeLogin: { ...initial, completion: "new-login" } });
    held.resolve();
  });
  expect(panel()).toBeNull();
});

test.each(["same", "second"])("reopening the %s ChatGPT plan clears the previous wrong-account error", async (plan) => {
  const models = structuredClone(mockModels.chatgptForCloud);
  const first = models.personal.connections.find((connection) => connection.kind === "chatgpt-plan")!;
  first.signedIn = false;
  models.personal.connections.push({ ...first, id: "chatgpt-2", email: "second@example.com" });
  const rendered = await render(models);
  await chooseAction(rendered, first.id, "signInAgain");
  await click(action(panel()!, "connectChatGPT")!);
  await act(async () =>
    rendered.provider.setModels({
      ...models,
      chatgpt: {
        attempt: null,
        error: "different_account",
        target: first.id,
        actual: "wrong@example.com",
        expected: "first@example.com",
      },
    }),
  );
  expect(panel()?.querySelector("[role=alert]")?.textContent).toContain("wrong@example.com");
  await press(panel()!.querySelector("h2")!, "Escape");
  const target = plan === "same" ? first.id : "chatgpt-2";
  await chooseAction(rendered, target, "signInAgain");
  expect(panel()?.querySelector("[role=alert]")).toBeNull();
  expect(panel()?.textContent).not.toContain("wrong@example.com");
  await click(action(panel()!, "connectChatGPT")!);
  expect(rendered.provider.modelRuns.at(-1)).toEqual({
    action: "connectChatGPT",
    id: target,
  });
});

test("Cloud Claude Reauthenticate can start a new approval", async () => {
  const rendered = await render(
    { ...mockModels.empty, cloudClaudeLogin: { phase: "connected", error: null, machine: "vm_b" } },
    "/settings/cloud",
  );
  await chooseAction(rendered, "claude-cloud-login", "signInAgain");
  const connect = action(panel()!, "connectClaude")!;
  expect(connect.hasAttribute("disabled")).toBe(false);
  await click(connect);
  expect(rendered.provider.modelRuns.at(-1)).toEqual({
    action: "connectClaude",
    cloud: true,
    replace: "claude-cloud-login",
    machine: "vm_b",
  });
});

test("a Cloud Claude recovery link signs in for the affected chat on its machine", async () => {
  const rendered = await render(
    { ...mockModels.claudeTokenOnly, cloudClaudeLogin: { phase: "connected", error: null, machine: "vm_a" } },
    "/settings/cloud?focus=card.cloudModels&provider=claude&machine=vm_b&recoverySession=chat-b&open=1",
  );
  const form = panel()!;
  expect(form.querySelector("[data-models-claude-form]")?.getAttribute("data-login")).toBe("idle");
  await click(action(form, "connectClaude")!);
  expect(rendered.provider.modelRuns).toEqual([
    { action: "connectClaude", cloud: true, machine: "vm_b", recoverySession: "chat-b" },
  ]);
});

test.each(["claude-login", "codex-login"])("focus on %s reveals the detected row in Models", async (id) => {
  const rendered = await render(mockModels.macOnly, `/settings/models?focus=${id}&open=picker`);
  expect(panel()).toBeNull();
  expect(document.activeElement).toBe(menuButton(rendered, id));
});

test.each(["claude-login", "codex-login", "gemini-login"])(
  "the %s preset does not open a CLI setup form",
  async (id) => {
    await render(mockModels.empty, `/settings/models?focus=models.add.${id}`);
    expect(panel()).toBeNull();
  },
);

test("ChatGPT in Models opens the device code without starting the Codex CLI", async () => {
  const rendered = await render(mockModels.macOnly);
  await addTo(rendered, "codex");
  const drawer = card(rendered).querySelector<HTMLElement>('[data-models-inline-add="codex"]')!;
  expect(drawer).not.toBeNull();
  const deviceTab = [...drawer.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("Device code"),
  )!;
  await click(deviceTab);
  const connect = action(drawer, "connectChatGPTDevice")!;
  expect(connect.textContent).toContain("Connect");
  await click(connect);
  expect(drawer.querySelector("code")?.textContent).toBe("MOCK-1234");
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true }]);
  expect(rendered.provider.accountRuns).toEqual([]);
});

test("resuming a ChatGPT device attempt does not use an existing plan as a replacement target", async () => {
  const rendered = await render(
    { ...mockModels.chatgptForCloud, chatgptDevice: mockChatGPTDevice() },
    "/settings/cloud",
  );
  expect(panel()?.querySelector("code")?.textContent).toBe("MOCK-1234");
  expect(panel()?.textContent).not.toContain("alex@work.example.com");
  await act(async () =>
    rendered.provider.setModels({
      ...mockModels.chatgptForCloud,
      chatgptDevice: { phase: "failed", error: "network" },
    }),
  );
  await click(action(panel()!, "connectChatGPTDevice")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPTDevice", openBrowser: true }]);
});

test("Connect Claude is one click: its progress line follows the host, then the sheet closes on the new row", async () => {
  const rendered = await render(mockModels.empty);
  await pick("claude");
  const tokenTab = [...panel()!.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("Setup token"),
  )!;
  await click(tokenTab);
  const form = () => panel()!.querySelector<HTMLElement>("[data-models-claude-token]")!;
  expect(form().querySelector<HTMLDetailsElement>("[data-models-claude-paste]")!.open).toBe(false);
  await click(action(form(), "connectClaudeToken")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectClaudeToken" }]);
  expect(form().querySelector('[data-claude-token="starting"]')?.textContent).toContain(
    "Opening the Claude sign-in page…",
  );
  expect(action(form(), "connectClaudeToken")).toBeNull();
  const step = async () => {
    const next = advanceMockClaudeToken(structuredClone(rendered.provider.models!));
    await act(async () => rendered.provider.setModels(next));
  };
  await step();
  expect(form().querySelector('[data-claude-token="signing_in"]')?.textContent).toContain(
    "Waiting for you to sign in to Claude in the browser…",
  );
  await step();
  expect(form().querySelector('[data-claude-token="saving"]')?.textContent).toContain("Saving…");
  await step();
  expect(panel()).toBeNull();
  expect(connectionIds(rendered)).toEqual(["claude-token"]);
});

test("Connect Claude's error shows the host's words and Try Again; Cancel withdraws a running one", async () => {
  const rendered = await render(mockModels.claudeError);
  await addTo(rendered, "claude");
  const drawer = card(rendered).querySelector<HTMLElement>('[data-models-inline-add="claude"]')!;
  const tokenTab = [...drawer.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("Setup token"),
  )!;
  await click(tokenTab);
  const form = () => drawer.querySelector<HTMLElement>("[data-models-claude-token]")!;
  expect(form().querySelector('[role="alert"]')?.textContent).toContain("closed before you signed in");
  await click(action(form(), "retryClaudeToken")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectClaudeToken" }]);
  await click(action(form(), "cancelClaudeToken")!);
  expect(rendered.provider.modelRuns.at(-1)).toEqual({ action: "cancelClaudeToken" });
  expect(rendered.provider.models!.claudeToken).toEqual({ attempt: null, phase: null, error: null });
});

test("Paste a token instead stays collapsed and adds the pasted token once", async () => {
  const rendered = await render(mockModels.empty);
  await pick("claude");
  const tokenTab = [...panel()!.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
    btn.textContent?.includes("Setup token"),
  )!;
  await click(tokenTab);
  const form = panel()!.querySelector<HTMLElement>("[data-models-claude-token]")!;
  // Inline drawer provides the single label field; ClaudeSetupTokenForm hides its duplicate label input.
  expect(form.querySelectorAll("input")).toHaveLength(1);
  const paste = form.querySelector<HTMLDetailsElement>("[data-models-claude-paste]")!;
  expect(paste.querySelector("summary")?.textContent).toBe("Paste a token instead");
  const field = form.querySelector<HTMLInputElement>('input[type="password"]')!;
  await changeValue(field, "sk-ant-api03 with spaces");
  expect(form.querySelector("[data-claude-token-invalid]")).not.toBeNull();
  expect(action(form, "addClaudeToken")!.disabled).toBe(true);
  await changeValue(field, " sk-ant-oat01-secret0 \n123456789\u200B ");
  expect(form.querySelector("[data-claude-token-invalid]")).toBeNull();
  await click(action(form, "addClaudeToken")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "addClaudeToken", token: "sk-ant-oat01-secret0123456789" }]);
  expect(panel()).toBeNull();
  expect(connectionIds(rendered)).toEqual(["claude-token"]);
  expect(document.body.innerHTML).not.toContain("sk-ant-oat01-secret");
  expect(JSON.stringify(rendered.store.getSnapshot().models)).not.toContain("sk-ant-oat01-secret");
});

test("the mock's one click steps through its phases, and a failure leaves its error", () => {
  const begun = runMockModels(structuredClone(mockModels.empty), { action: "connectClaudeToken" });
  expect(begun.claudeToken).toEqual({ attempt: "claude-mock", phase: "starting", error: null });
  const failed = advanceMockClaudeToken(begun, true);
  expect(failed.claudeToken?.phase).toBeNull();
  expect(failed.claudeToken?.error).toBeTruthy();
  expect(failed.personal.connections).toHaveLength(0);
});

test("a cancelled one click is not a save: the sheet stays open with Connect Claude", async () => {
  await render(mockModels.claudeSigningIn);
  const form = () => panel()?.querySelector<HTMLElement>("[data-models-claude-token]");
  await click(action(form()!, "cancelClaudeToken")!);
  expect(form()).toBeTruthy();
  expect(action(form()!, "connectClaudeToken")).toBeTruthy();
});

test("the mock refuses what acpmux refuses and names new routes as acpmux does", () => {
  const state = structuredClone(mockModels.macLogins);
  expect(() => runMockModels(state, { action: "remove", id: "codex-login", instance: null })).toThrow(
    "the CLI's own login",
  );
  expect(() => runMockModels(state, { action: "remove", id: "claude-login", instance: null })).toThrow(
    "the CLI's own login",
  );
  expect(() => runMockModels(state, { action: "enable", id: "nope", on: true })).toThrow("unknown connection");
  const keyed = runMockModels(state, {
    action: "addKey",
    provider: "openrouter",
    key: "sk-or-1",
    servesCloud: false,
  });
  expect(keyed.personal.connections.at(-1)).toMatchObject({
    id: "openrouter-key-2",
    families: ["claude", "codex"],
    servesCloud: false,
  });
  const anthropic = runMockModels(mockModels.empty, {
    action: "addKey",
    provider: "anthropic",
    key: "k",
  });
  expect(anthropic.personal.connections[0]).toMatchObject({
    id: "anthropic-key",
    label: "Anthropic API key",
    servesCloud: false,
  });
});

test("the keyboard moves through filtered choices, selects with Return and restores focus on Escape", async () => {
  await render(mockModels.empty, "/settings/models?focus=models.add");
  await settle();
  const search = document.activeElement as HTMLInputElement;
  expect(search.getAttribute("role")).toBe("combobox");
  // "open" finds OpenCode Go and, by its lab's name, ChatGPT among the plans, then the OpenAI key.
  await changeValue(search, "open");
  const active = () => document.getElementById(search.getAttribute("aria-activedescendant")!)?.dataset.modelsChoice;
  expect(active()).toBe("chatgpt");
  await press(search, "ArrowDown");
  expect(active()).toBe("opencode-go");
  await press(search, "ArrowUp");
  expect(active()).toBe("chatgpt");
  await press(search, "ArrowDown");
  await press(search, "Enter");
  expect(panel()?.dataset.modelsDialog).toBe("opencode-go");
  expect(document.querySelector("[data-models-catalog]")).toBeNull();
  expect(panel()?.contains(document.activeElement)).toBe(true);
  await press(document.activeElement!, "Escape");
  await settle();
  expect(panel()).toBeNull();
  expect(document.activeElement).toBe(add());
  await click(add());
  await press(document.activeElement!, "Escape");
  await settle();
  expect(add().getAttribute("aria-expanded")).toBe("false");
  expect(document.activeElement).toBe(add());
});

test("in the column view the arrows move across Plans and the keys grid and down a column", async () => {
  await render(mockModels.empty, "/settings/models?focus=models.add");
  await settle();
  const search = document.activeElement as HTMLInputElement;
  const active = () => document.getElementById(search.getAttribute("aria-activedescendant")!)?.dataset.modelsChoice;
  const plans = [...catalog().querySelectorAll('[data-models-group="plans"] [data-models-choice]')].map(
    (row) => row.getAttribute("data-models-choice") ?? undefined,
  );
  await press(search, "ArrowDown");
  expect(active()).toBe(plans[0]);
  await press(search, "ArrowRight");
  expect(active()).toBe("openai");
  await press(search, "ArrowRight");
  expect(active()).toBe("openrouter");
  await press(search, "ArrowRight");
  expect(active()).toBe("openrouter");
  await press(search, "ArrowDown");
  expect(active()).toBe("deepseek");
  await press(search, "ArrowLeft");
  expect(active()).toBe("anthropic");
  await press(search, "ArrowLeft");
  expect(active()).toBe(plans[1]);
  await press(search, "ArrowUp");
  expect(active()).toBe(plans[0]);
  await press(search, "ArrowUp");
  expect(active()).toBe("endpoint");
});

test("API submission stays busy while the host verifies and saves on one gesture", async () => {
  const rendered = await render(mockModels.empty, "/settings/models?focus=models.add.anthropic");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-key-form]")!;
  await changeValue(form.querySelector('input[type="password"]')!, "sk-ant-example");
  const pending = Promise.withResolvers<void>();
  rendered.provider.holdModelAccess = pending.promise;
  await click(action(form, "addKey")!);
  expect(form.querySelector("[data-models-saving]")).not.toBeNull();
  expect(action(form, "addKey")?.disabled).toBe(true);
  await act(async () => pending.resolve());
  await settle();
  expect(panel()).toBeNull();
  expect(connectionIds(rendered)).toEqual(["anthropic-key"]);
  expect(rendered.provider.modelRuns).toEqual([
    {
      action: "addKey",
      provider: "anthropic",
      key: "sk-ant-example",
      verifyAccess: true,
      servesCloud: false,
    },
  ]);
});

test("a refusal from an access check stays visible in the form", async () => {
  page = await renderPage({
    path: "/settings/models?focus=models.add.openai",
    mock: { modelAccess: { failure: "The provider refused the key (HTTP 401)." } },
    setup: (provider) => {
      provider.models = mockModels.empty;
    },
  });
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-key-form]")!;
  await changeValue(form.querySelector('input[type="password"]')!, "example-key");
  await click(action(form, "addKey")!);
  const error = panel()?.querySelector('[role="alert"]');
  expect(error?.textContent).toContain("HTTP 401");
  expect(error?.querySelector("svg")).not.toBeNull();
  expect(action(form, "addKey")?.textContent).toContain("Save Without Verification");
  expect(connectionIds(page)).toEqual([]);
});

test("Add custom provider checks its URL and saves every model it lists through the existing harness add", async () => {
  const rendered = await render(mockModels.empty);
  await pick("endpoint");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  const connect = action(form, "addEndpoint")!;
  const url = form.querySelector<HTMLInputElement>('input[type="url"]')!;
  await changeValue(form.querySelector('input[type="text"]')!, "Inference");
  await changeValue(url, "http://inference.example.com/v1");
  expect(connect.disabled).toBe(true);
  await changeValue(url, "https://inference.example.com/v1/?api-version=1");
  expect(connect.disabled).toBe(true);
  await changeValue(url, "https://inference.example.com/v1/");
  expect(connect.disabled).toBe(false);
  expect(form.querySelector("[data-models-check]")).toBeNull();
  expect(form.querySelector(".models-add-model")).toBeNull();
  await click(connect);
  const add = rendered.provider.log.find((call) => call.op === "cmux.chief.backend.add");
  expect(add?.params).toMatchObject({
    kind: "openai-endpoint",
    name: "Inference",
    baseUrl: "https://inference.example.com/v1/",
    model: "*",
  });
  expect(panel()).toBeNull();
  expect(row(rendered, "inference").querySelector(".models-row-plan")?.textContent).toBe("Endpoint");
  await chooseAction(rendered, "inference", "edit");
  expect(panel()?.querySelector("h2")?.textContent).toBe("Edit Inference");
  const edit = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  expect(edit.querySelector('input[type="url"]')).toHaveProperty("value", "https://inference.example.com/v1");
  expect(edit.querySelector('input[type="password"]')).toHaveProperty("value", "");
  await changeValue(edit.querySelector('input[type="text"]')!, "Research endpoint");
  await click(action(edit, "addEndpoint")!);
  const saved = rendered.provider.log.filter((call) => call.op === "cmux.chief.backend.add").at(-1);
  expect(saved?.params).toMatchObject({
    id: "inference",
    replace: "inference",
    edit: expect.any(String),
    name: "Research endpoint",
  });
  expect(connectionIds(rendered)).toEqual(["inference"]);
  await chooseAction(rendered, "inference", "edit");
  await changeValue(panel()!.querySelector('input[type="password"]')!, "fixture-key");
  await click(action(panel()!, "addEndpoint")!);
  await chooseAction(rendered, "inference", "edit");
  expect(panel()?.textContent).toContain("Leave empty to keep the current key.");

  rendered.provider.agents.addEndpoint({
    id: "inference",
    replace: "inference",
    name: "Updated elsewhere",
    kind: "openai-endpoint",
    baseUrl: "https://other.example.com/v1",
    model: "model-large",
  });
  const latest = rendered.provider.agents.modelEndpoint("inference")!;
  const state = rendered.provider.models!;
  await act(async () =>
    rendered.provider.setModels({
      ...state,
      personal: { ...state.personal, connections: [latest] },
    }),
  );
  await changeValue(panel()!.querySelector('input[type="text"]')!, "Old draft");
  await click(action(panel()!, "addEndpoint")!);
  expect(panel()?.querySelector('[role="alert"]')).not.toBeNull();
  expect(rendered.provider.agents.modelEndpoint("inference")).toEqual(latest);
});

test("a custom endpoint without model discovery saves a manual model and rotates its key", async () => {
  const rendered = await render(mockModels.empty);
  rendered.provider.agents.endpoint.addFails = "cmux.agents.endpoint_check";
  await pick("endpoint");
  const form = () => panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  await changeValue(form().querySelector('input[type="text"]')!, "Private endpoint");
  await changeValue(form().querySelector('input[type="url"]')!, "https://private.example.com/v1");
  await changeValue(form().querySelector('input[type="password"]')!, "fixture-initial-key");
  await click(action(form(), "addEndpoint")!);
  expect(form().querySelector('[role="alert"]')?.textContent).toContain("model list could not be read");
  await changeValue(form().querySelector(".models-manual-model input")!, "known-model");
  await click(action(form(), "addEndpoint")!);
  expect(panel()).toBeNull();
  expect(rendered.provider.agents.modelEndpoint("private-endpoint")?.endpoint?.models).toEqual(["known-model"]);

  await chooseAction(rendered, "private-endpoint", "edit");
  await changeValue(form().querySelector('input[type="password"]')!, "fixture-rotated-key");
  await click(action(form(), "addEndpoint")!);
  expect(panel()).toBeNull();
  expect(rendered.provider.agents.keys.get("private-endpoint")).toBe("fixture-rotated-key");
  expect(rendered.provider.agents.modelEndpoint("private-endpoint")?.endpoint?.models).toEqual(["known-model"]);
});

test.each([
  "https://inference.example.com/v1?api-version=2024-10-21",
  "https://team.openai.azure.com/openai/deployments/main?api-version=2024-10-21",
])("Settings can rename and rotate the key for %s", async (baseUrl) => {
  const rendered = (page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.agents.addEndpoint({
        kind: "openai-endpoint",
        id: "legacy-endpoint",
        name: "Legacy endpoint",
        baseUrl,
        model: "known-model",
        apiKey: "fixture-key",
      });
      provider.models = structuredClone(mockModels.empty);
      provider.models.personal.connections.push(provider.agents.modelEndpoint("legacy-endpoint")!);
    },
  }));
  await chooseAction(rendered, "legacy-endpoint", "rename");
  const renameForm = card(rendered).querySelector<HTMLFormElement>('[data-connection-rename="legacy-endpoint"]')!;
  await changeValue(renameForm.querySelector("input")!, "Renamed endpoint");
  await click(renameForm.querySelector<HTMLButtonElement>('button[type="submit"]')!);
  expect(rendered.provider.agents.modelEndpoint("legacy-endpoint")).toMatchObject({
    label: "Renamed endpoint",
    endpoint: { baseUrl },
  });
  expect(rendered.provider.agents.keys.get("legacy-endpoint")).toBe("fixture-key");

  await chooseAction(rendered, "legacy-endpoint", "edit");
  expect(panel()!.querySelector('input[type="url"]')).toHaveProperty("value", baseUrl);
  await changeValue(panel()!.querySelector('input[type="password"]')!, "fixture-rotated-key");
  expect(action(panel()!, "addEndpoint")?.disabled).toBe(false);
  await click(action(panel()!, "addEndpoint")!);
  expect(panel()).toBeNull();
  expect(rendered.provider.agents.keys.get("legacy-endpoint")).toBe("fixture-rotated-key");
  expect(rendered.provider.agents.modelEndpoint("legacy-endpoint")?.endpoint).toMatchObject({
    baseUrl,
    models: ["known-model"],
  });
  await chooseAction(rendered, "legacy-endpoint", "edit");
  await changeValue(panel()!.querySelector('input[type="url"]')!, baseUrl.replace("2024-10-21", "2024-10-22"));
  await changeValue(panel()!.querySelector('input[type="password"]')!, "fixture-other-key");
  if (baseUrl.includes("/deployments/")) {
    expect(panel()?.querySelector('[role="alert"]')?.textContent).toContain("/openai/v1");
  } else {
    expect(panel()?.querySelector('[role="alert"]')?.textContent).toContain("query string");
  }
  expect(action(panel()!, "addEndpoint")?.disabled).toBe(true);
});

test("a custom endpoint can use the same display name as an API-key connection", async () => {
  const rendered = await render(mockModels.empty, "/settings/models?focus=models.add.openai");
  await changeValue(panel()!.querySelector('input[type="password"]')!, "fixture-openai-key");
  await click(action(panel()!, "addKey")!);
  await pick("endpoint");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  await changeValue(form.querySelector('input[type="text"]')!, "OpenAI Key");
  await changeValue(form.querySelector('input[type="url"]')!, "https://endpoint.example.com/v1");
  await changeValue(form.querySelector(".models-manual-model input")!, "custom-model");
  await click(action(form, "addEndpoint")!);
  expect(panel()).toBeNull();
  expect(connectionIds(rendered)).toEqual(["openai-key", "openai-key-2"]);
  expect(row(rendered, "openai-key-2").textContent).toContain("OpenAI Key");
});

test("Rename changes only a saved connection's name", async () => {
  const rendered = await render(mockModels.macLogins);
  const menu = card(rendered).querySelector('[data-menu="connection-openrouter-key"]')!;
  await click(menu);
  await click(document.querySelector('[role="menuitem"][data-value="rename"]')!);
  const renameForm = card(rendered).querySelector<HTMLFormElement>('[data-connection-rename="openrouter-key"]')!;
  await changeValue(renameForm.querySelector("input")!, "Research");
  await click(renameForm.querySelector<HTMLButtonElement>('button[type="submit"]')!);
  expect(rendered.provider.modelRuns).toEqual([
    { action: "rename", id: "openrouter-key", instance: "fixture-openrouter", name: "Research" },
  ]);
  expect(card(rendered).querySelector('[data-connection="openrouter-key"]')?.textContent).toContain("Research");
});

test("a stale Rename keeps the replacement account's label after the original row disappears", async () => {
  const rendered = await render(mockModels.macLogins, "/settings/cloud");
  await chooseAction(rendered, "chatgpt", "rename");
  const state = rendered.provider.models!;
  const original = state.personal.connections.find((c) => c.id === "chatgpt")!;
  const remaining = state.personal.connections.filter((c) => c !== original);
  await act(async () =>
    rendered.provider.setModels({ ...state, personal: { ...state.personal, connections: remaining } }),
  );
  expect(connectionIds(rendered)).not.toContain(original.id);
  const replacement = { ...original, credentialInstance: "replacement", label: "New account" };
  await act(async () =>
    rendered.provider.setModels({
      ...state,
      personal: { ...state.personal, connections: [...remaining, replacement] },
    }),
  );
  await changeValue(panel()!.querySelector("input")!, "Research");
  await click(action(panel()!, "rename")!);
  expect(rendered.provider.modelRuns).toEqual([
    { action: "rename", id: original.id, instance: "fixture-chatgpt", name: "Research" },
  ]);
  expect(panel()?.querySelector('[role="alert"]')).not.toBeNull();
  expect(row(rendered, replacement.id).textContent).toContain(replacement.label);
});

test("Disconnect confirms in a dialog and returns focus to Connect when the row goes away", async () => {
  const rendered = await render(mockModels.macLogins);
  await chooseAction(rendered, "openrouter-key", "remove");
  expect(panel()?.querySelector("h2")?.textContent).toBe("Disconnect OpenRouter API key");
  const button = action(panel()!, "confirmRemove")!;
  expect(button.hasAttribute("data-danger")).toBe(true);
  expect(rendered.provider.modelRuns).toEqual([]);
  await click(button);
  await settle();
  expect(connectionIds(rendered)).toEqual(["codex-login", "chatgpt", "claude-login", "claude-token"]);
  expect(document.activeElement).toBe(add());
});

test("Disconnect reports a failed write and can retry with the same connection", async () => {
  const rendered = await render(mockModels.macLogins);
  const run = jest.spyOn(rendered.store, "runModels").mockResolvedValueOnce({ failure: "Write failed" });
  try {
    await chooseAction(rendered, "openrouter-key", "remove");
    await click(action(panel()!, "confirmRemove")!);
    expect(panel()?.querySelector('[role="alert"]')?.textContent).toContain("Write failed");
    expect(connectionIds(rendered)).toContain("openrouter-key");
    const retry = action(panel()!, "confirmRemove")!;
    expect(retry.disabled).toBe(false);
    await click(retry);
    expect(run.mock.calls).toEqual([
      [{ action: "remove", id: "openrouter-key", instance: "fixture-openrouter" }],
      [{ action: "remove", id: "openrouter-key", instance: "fixture-openrouter" }],
    ]);
    expect(panel()).toBeNull();
    expect(connectionIds(rendered)).not.toContain("openrouter-key");
  } finally {
    run.mockRestore();
  }
});

test.each(["/settings/models", "/settings/cloud"])(
  "ChatGPT Disconnect describes local and Cloud access from %s",
  async (path) => {
    const rendered = await render(mockModels.chatgptForCloud, path);
    await chooseAction(rendered, "chatgpt", "remove");
    expect(panel()?.querySelector(".models-dialog-heading p")?.textContent).toBe(
      "This removes the saved ChatGPT sign-in. Local Codex and Cloud chats using it will lose access to this connection.",
    );
    expect(rendered.provider.modelRuns).toEqual([]);
  },
);

test("a stale Disconnect keeps the replacement even after the original row disappears", async () => {
  const rendered = await render(mockModels.macLogins);
  await chooseAction(rendered, "openrouter-key", "remove");
  const state = rendered.provider.models!;
  const original = state.personal.connections.find((c) => c.id === "openrouter-key")!;
  const remaining = state.personal.connections.filter((c) => c !== original);
  await act(async () =>
    rendered.provider.setModels({ ...state, personal: { ...state.personal, connections: remaining } }),
  );
  expect(connectionIds(rendered)).not.toContain(original.id);
  const replacement = { ...original, credentialInstance: "replacement", label: "New connection" };
  await act(async () =>
    rendered.provider.setModels({
      ...state,
      personal: { ...state.personal, connections: [...remaining, replacement] },
    }),
  );
  await click(action(panel()!, "confirmRemove")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "remove", id: original.id, instance: "fixture-openrouter" }]);
  expect(panel()?.querySelector('[role="alert"]')).not.toBeNull();
  expect(row(rendered, replacement.id).textContent).toContain(replacement.label);
});

test("disconnecting Copilot links to the GitHub app revocation page", async () => {
  const models = structuredClone(mockModels.empty);
  models.personal.connections.push({
    id: "copilot-plan",
    credentialInstance: "fixture-copilot",
    label: "GitHub Copilot",
    provider: "copilot",
    kind: "copilot-plan",
    families: ["github-copilot"],
    enabled: true,
    signedIn: true,
    servesCloud: true,
    defaultFor: [],
    email: null,
    plan: null,
  });
  const rendered = await render(models);
  await chooseAction(rendered, "copilot-plan", "remove");
  const link = panel()?.querySelector<HTMLAnchorElement>("a");
  expect(link?.href).toBe("https://github.com/settings/applications");
  expect(link?.textContent).toBe("Revoke the app in GitHub settings.");
  await click(action(panel()!, "confirmRemove")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "remove", id: "copilot-plan", instance: "fixture-copilot" }]);
});

test("Edit leaves a blank key alone and replaces a filled key on the same connection", async () => {
  const rendered = await render(mockModels.macLogins);
  await chooseAction(rendered, "openrouter-key", "edit");
  expect(panel()?.querySelector("h2")?.textContent).toBe("Edit OpenRouter");
  expect(panel()?.textContent).toContain("Leave empty to keep the current key.");
  const field = () => panel()!.querySelector<HTMLInputElement>('input[type="password"]')!;
  expect(field().value).toBe("");
  await click(action(panel()!, "addKey")!);
  expect(rendered.provider.modelRuns).toEqual([]);
  await chooseAction(rendered, "openrouter-key", "edit");
  await changeValue(field(), "fixture-replacement");
  await click(action(panel()!, "addKey")!);
  expect(rendered.provider.modelRuns).toEqual([
    {
      action: "addKey",
      provider: "openrouter",
      key: "fixture-replacement",
      verifyAccess: true,
      replace: "openrouter-key",
      replaceInstance: "fixture-openrouter",
    },
  ]);
  expect(connectionIds(rendered)).toEqual(["codex-login", "chatgpt", "claude-login", "claude-token", "openrouter-key"]);
  expect(row(rendered, "openrouter-key").querySelector(".models-row-plan")?.textContent).toBe("API key");
  expect(status(rendered, "openrouter-key")?.textContent).toBe("Turned off");
});

test("an API key draft keeps its original connection identity when Settings receives a replacement row", async () => {
  const rendered = await render(mockModels.macLogins);
  await chooseAction(rendered, "openrouter-key", "edit");
  const state = rendered.provider.models!;
  const connections = state.personal.connections.map((connection) =>
    connection.id === "openrouter-key"
      ? { ...connection, credentialInstance: "new-instance", label: "New connection" }
      : connection,
  );
  await act(async () => rendered.provider.setModels({ ...state, personal: { ...state.personal, connections } }));
  await changeValue(panel()!.querySelector('input[type="password"]')!, "stale-fixture-key");
  await click(action(panel()!, "addKey")!);
  expect(rendered.provider.modelRuns.at(-1)).toMatchObject({
    action: "addKey",
    replace: "openrouter-key",
    replaceInstance: "fixture-openrouter",
  });
  expect(panel()?.querySelector('[role="alert"]')).not.toBeNull();
  expect(rendered.provider.models?.personal.connections).toEqual(connections);
});

test.each([false, true])("local Models can save after a failed verification (rotation: %s)", async (rotate) => {
  const failure = "The model list is unavailable.";
  const rendered = (page = await renderPage({
    path: rotate ? "/settings/models" : "/settings/models?focus=models.add.openrouter",
    mock: { modelAccess: { failure } },
    setup: (provider) => {
      provider.models = rotate ? mockModels.macLogins : mockModels.empty;
    },
  }));
  if (rotate) await chooseAction(rendered, "openrouter-key", "edit");
  await changeValue(panel()!.querySelector('input[type="password"]')!, "fixture-key");
  await click(action(panel()!, "addKey")!);
  expect(panel()?.querySelector('[role="alert"]')?.textContent).toBe(failure);
  expect(action(panel()!, "addKey")?.textContent).toContain("Save Without Verification");
  await click(action(panel()!, "addKey")!);
  expect(panel()).toBeNull();
  expect(connectionIds(rendered)).toContain("openrouter-key");
  expect(rendered.provider.modelRuns).toEqual(
    [true, false].map((verifyAccess) => ({
      action: "addKey",
      provider: "openrouter",
      key: "fixture-key",
      verifyAccess,
      ...(rotate ? { replace: "openrouter-key", replaceInstance: "fixture-openrouter" } : { servesCloud: false }),
    })),
  );
});

test("a saved key shows a spinner while Check access runs and reports results in the menu", async () => {
  const rendered = await render(mockModels.macLogins);
  const pending = Promise.withResolvers<void>();
  rendered.provider.holdModelAccess = pending.promise;
  await chooseAction(rendered, "openrouter-key", "checkAccess");
  expect(row(rendered, "openrouter-key").querySelector('[aria-label="Checking access…"]')).not.toBeNull();
  await act(async () => pending.resolve());
  await settle();
  expect(row(rendered, "openrouter-key").querySelector("[data-models-access]")).toBeNull();
  await click(menuButton(rendered, "openrouter-key"));
  expect(document.querySelector('[data-models-access="ok"]')?.textContent).toContain("Access OK, 2 models");
  expect(rendered.provider.modelRuns).toEqual([{ action: "checkAccess", id: "openrouter-key" }]);
  expect(rendered.store.getSnapshot().models).toEqual(mockModels.macLogins);
});

test("changing the endpoint URL clears a draft key", async () => {
  const rendered = await render(mockModels.empty, "/settings/models?focus=models.add.endpoint");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  const url = form.querySelector<HTMLInputElement>('input[type="url"]')!;
  await changeValue(url, "https://models.example.com/v1/chat/completions");
  expect(url.value).toBe("https://models.example.com/v1");
  await changeValue(form.querySelector('input[type="password"]')!, "example-key");
  await click(form.querySelector('[aria-label="Show secret"]')!);
  expect(rendered.provider.log.some((call) => call.op === "cmux.chief.backend.add")).toBe(false);
  await changeValue(url, "https://other.example.com/v1");
  expect(form.querySelector<HTMLInputElement>('input[type="password"]')?.value).toBe("");
  expect(action(form, "addEndpoint")!.disabled).toBe(true);
});

test.each(["grok", "copilot"])("Connect opens %s sign-in dialog", async (provider) => {
  await render(mockModels.empty);
  await click(add());
  await click(choice(provider)!);
  expect(panel()?.dataset.modelsDialog).toBe(provider);
});

test("SuperGrok names a missing sign-in link instead of a bare failure", async () => {
  const rendered = await render(mockModels.empty);
  await click(add());
  await click(choice("grok")!);
  await act(async () =>
    rendered.provider.setModels({
      ...mockModels.empty,
      deviceProvider: "grok",
      chatgptDevice: { phase: "failed", error: "no_url" },
    }),
  );
  await click(action(panel()!, "connectChatGPTDevice")!);
  await act(async () =>
    rendered.provider.setModels({
      ...mockModels.empty,
      deviceProvider: "grok",
      chatgptDevice: { phase: "failed", error: "no_url" },
    }),
  );
  expect(panel()?.textContent).toContain("Grok didn't show a sign-in link. Update Grok and try again.");
  expect(panel()?.textContent).not.toContain("That did not finish");
});

test("SuperGrok waits on its browser page when the unified Grok CLI shows no code", async () => {
  const rendered = await render(mockModels.empty);
  await click(add());
  await click(choice("grok")!);
  await act(async () =>
    rendered.provider.setModels({
      ...mockModels.empty,
      deviceProvider: "grok",
      chatgptDevice: { phase: "waiting", userCode: "", verificationURL: "", expiresAt: Date.now() / 1000 + 900 },
    }),
  );
  expect(panel()?.querySelector("code")).toBeNull();
  expect(panel()?.querySelector('[data-chatgpt-device="waiting"]')).not.toBeNull();
  expect(panel()?.textContent).not.toContain("That did not finish");
});

test.each(["nvidia", "mistral", "groq"])("a fixed %s endpoint connects with its key alone", async (id) => {
  const rendered = await render({ ...mockModels.empty, connectionTools: true });
  await pick(id);
  const form = panel()!;
  expect(form.querySelector('input[type="url"]')).toBeNull();
  expect(form.querySelector("[data-models-check]")).toBeNull();
  expect(form.querySelector(".models-add-model")).toBeNull();
  const connect = action(form, "addEndpoint")!;
  expect(connect.disabled).toBe(true);
  await changeValue(form.querySelector('input[type="password"]')!, "fixture-key");
  await click(connect);
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).toMatchObject({
    apiKey: "fixture-key",
    model: "*",
  });
});

test("MiniMax coding plan saves its Anthropic endpoint on OpenCode", async () => {
  const rendered = await render(mockModels.empty);
  await pick("minimax-coding-plan");
  const form = panel()!;
  const key = form.querySelector<HTMLInputElement>('input[type="password"]')!;
  expect(key.placeholder).toContain("sk-cp-");
  await changeValue(key, "sk-cp-fixture");
  await click(action(form, "addEndpoint")!);
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).toMatchObject({
    kind: "openai-endpoint",
    preset: "minimax-coding-plan",
    baseUrl: "https://api.minimax.io/anthropic",
    model: "MiniMax-M3.1-Flash",
  });
});

test("Cerebras shows its API key prefix", async () => {
  await render(mockModels.empty);
  await pick("cerebras");
  expect(panel()?.querySelector<HTMLInputElement>('input[type="password"]')?.placeholder).toContain("csk-");
});

test("Morph opens its Ultra endpoint with the two plan models", async () => {
  const rendered = await render(mockModels.empty);
  await pick("morph");
  const form = panel()!.querySelector<HTMLFormElement>("[data-models-endpoint-form]")!;
  await changeValue(form.querySelector('input[type="password"]')!, "morph-fixture");
  await click(action(form, "addEndpoint")!);
  expect(rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params).toMatchObject({
    baseUrl: "https://api.morphllm.com/v1",
    model: "morph-kimik31,morph-dsv41flash",
    preset: "morph",
  });
});

const providerDialogCopy = [
  // ChatGPT: the browser way first (its own button, below); the device code way's footer is Connect.
  ["chatgpt", "Connect with ChatGPT", "", "Connect"],
  ["claude", "Connect with Claude", "", "Connect"],
  [
    "kimi-code",
    "Connect with Kimi Code",
    "cmux will use your subscription to access Kimi Code supported models. Sign in with Kimi Code to connect your account.",
    "Connect",
  ],
  [
    "glm-coding-plan",
    "Connect with GLM Coding Plan",
    "cmux will use your GLM Coding Plan to access GLM models. Paste a Coding Plan API key to connect.",
    "Connect",
  ],
  [
    "minimax-coding-plan",
    "Connect with MiniMax",
    "cmux will use your MiniMax Coding Plan to access MiniMax models. Paste a Coding Plan key to connect.",
    "Connect",
  ],
  [
    "opencode-go",
    "Connect with OpenCode Go",
    "cmux will use your OpenCode Go plan to access its open models. Paste your OpenCode API key to connect.",
    "Connect",
  ],
  [
    "ollama-cloud",
    "Connect with Ollama Cloud",
    "cmux will use your Ollama account to run cloud models. Paste an Ollama API key to connect.",
    "Connect",
  ],
  [
    "morph",
    "Connect with Morph Ultra",
    "cmux will use your Morph Ultra plan for its coding models. Paste a Morph API key to connect.",
    "Connect",
  ],
  ["openrouter", "Connect with OpenRouter", "cmux will use your OpenRouter credits to access its models.", "Connect"],
  [
    "anthropic",
    "Connect Anthropic API",
    "cmux will use your API key to access Claude models. Usage bills to your Claude Console account.",
    "Connect",
  ],
  ["openai", "Connect OpenAI API", "cmux will use your OpenAI API key. Usage bills to the key's project.", "Connect"],
  [
    "google",
    "Connect Gemini API",
    "cmux will use your Google AI Studio key to access Gemini models. Free tier limits apply until billing is on.",
    "Connect",
  ],
  [
    "xai",
    "Connect xAI API",
    "cmux will use your xAI API key to access Grok models. Usage bills to your xAI account.",
    "Connect",
  ],
  [
    "deepseek",
    "Connect with DeepSeek",
    "cmux will use your DeepSeek API key. Usage comes from your DeepSeek balance.",
    "Connect",
  ],
  ["mistral", "Connect with Mistral", "cmux will use your Mistral API key.", "Connect"],
  ["groq", "Connect with Groq", "cmux will use your Groq API key for fast open models.", "Connect"],
  [
    "together",
    "Connect with Together AI",
    "cmux will use your Together AI key to run open models. Usage bills per token.",
    "Connect",
  ],
  [
    "fireworks",
    "Connect with Fireworks",
    "cmux will use your Fireworks key to run open models. Usage bills per token.",
    "Connect",
  ],
  ["cerebras", "Connect with Cerebras", "cmux will use your Cerebras key for very fast open models.", "Connect"],
  [
    "moonshot",
    "Connect with Kimi Platform",
    "cmux will use your Kimi API key. Usage comes from your platform balance.",
    "Connect",
  ],
  [
    "qwen",
    "Connect with Qwen",
    "cmux will use your Model Studio key to access Qwen models. Pick the region that issued the key.",
    "Connect",
  ],
  ["zai", "Connect with Z.ai", "cmux will use your Z.ai API balance to access GLM models.", "Connect"],
  [
    "minimax",
    "Connect with MiniMax API",
    "cmux will use your MiniMax API key to access MiniMax models. Usage bills to your MiniMax account.",
    "Connect",
  ],
  [
    "baseten",
    "Connect with Baseten",
    "cmux will use your Baseten account to run Model APIs. Paste a Baseten API key.",
    "Connect",
  ],
  [
    "nvidia",
    "Connect with NVIDIA",
    "cmux will use your NVIDIA developer account to access models on NVIDIA Build. Paste an API key from NVIDIA Build.",
    "Connect",
  ],
  [
    "hugging-face",
    "Connect with Hugging Face",
    "cmux will use your Hugging Face account to call Inference Providers. Paste a token with Inference Providers permission.",
    "Connect",
  ],
  [
    "meta",
    "Connect Meta Model API",
    "cmux will use your Meta developer account to access Muse models. Paste a key from the Model API dashboard.",
    "Connect",
  ],
  [
    "vercel",
    "Connect Vercel AI Gateway",
    "cmux will use your team's AI Gateway credits to access its models. Paste an AI Gateway API key.",
    "Connect",
  ],
  [
    "vercel-token-pass",
    "Connect with Vercel Token Pass",
    "Use the models included with your Token Pass, with no paid AI Gateway fallback. Paste a Token Pass key.",
    "Connect",
  ],
  [
    "cloudflare",
    "Connect with Cloudflare AI Gateway",
    "cmux will send requests through your gateway and use your Cloudflare credits. Paste a token with AI Gateway Run permission.",
    "Connect",
  ],
  [
    "bedrock",
    "Connect Amazon Bedrock",
    "cmux will use your AWS account to access Bedrock models. Paste a Bedrock API key and choose its region.",
    "Connect",
  ],
  [
    "azure",
    "Connect Azure OpenAI",
    "cmux will use the models you deployed in your Azure resource. Paste its endpoint, a key and the deployment names.",
    "Connect",
  ],
  ["ollama", "Connect Ollama", "cmux will use models that run on this Mac through Ollama.", "Connect"],
  ["lm-studio", "Connect LM Studio", "cmux will use models that run on this Mac through LM Studio.", "Connect"],
  [
    "endpoint",
    "Add a custom provider",
    "cmux will connect to any service that uses the OpenAI API. Enter its base URL and key.",
    "Connect",
  ],
] as const;

test.each(providerDialogCopy)("%s shows its own connection dialog copy", async (id, title, description, primary) => {
  const focus = id === "ollama" || id === "lm-studio" ? `provider=${id}` : `focus=models.add.${id}`;
  await render(mockModels.empty, `/settings/models?${focus}`);
  const dialog = panel()!;
  expect(dialog.querySelector("h2")?.textContent).toBe(title);
  expect(dialog.querySelector(".models-dialog-heading p")?.textContent ?? "").toBe(description);
  if (id === "chatgpt") {
    // The first way is Sign in in the browser: one solid primary, before any code.
    const browser = dialog.querySelector<HTMLElement>('[data-models-inline-add="codex"]')!;
    const solid = [...browser.querySelectorAll<HTMLButtonElement>('button[data-variant="solid"]')];
    expect(solid).toHaveLength(1);
    expect(solid[0]?.textContent).toContain("Sign in with");
    const deviceTab = [...dialog.querySelectorAll<HTMLButtonElement>(".models-method-card")].find((btn) =>
      btn.textContent?.includes("Device code"),
    )!;
    await click(deviceTab);
  }
  const buttons = Array.from(dialog.querySelectorAll<HTMLButtonElement>(".models-footer-buttons button"));
  expect(buttons).toHaveLength(2);
  expect(buttons[0]?.textContent).toContain("Cancel");
  expect(buttons[1]?.textContent).toContain(primary);
  expect(buttons[1]?.type).toBe("submit");
});

test.each([
  ["glm-coding-plan", "zaiChina", "https://open.bigmodel.cn/api/coding/paas/v4"],
  ["minimax-coding-plan", "minimaxChina", "https://api.minimaxi.com/anthropic"],
  ["minimax", "minimaxChina", "https://api.minimaxi.com/v1"],
  ["mistral", "europe", "https://api.eu.mistral.ai/v1"],
  ["mistral", "unitedStates", "https://api.us.mistral.ai/v1"],
  ["moonshot", "mainlandChina", "https://api.moonshot.cn/v1"],
  ["qwen", "virginia", "https://dashscope-us.aliyuncs.com/compatible-mode/v1"],
  ["qwen", "beijing", "https://dashscope.aliyuncs.com/compatible-mode/v1"],
  ["zai", "zaiChina", "https://open.bigmodel.cn/api/paas/v4"],
])("%s saves and reopens the selected region %s", async (id, region, baseUrl) => {
  const rendered = await render(mockModels.empty, `/settings/models?focus=models.add.${id}`);
  const dialog = panel()!;
  await changeRegion(dialog.querySelector("select")!, region);
  await changeValue(dialog.querySelector('input[type="password"]')!, "region-fixture");
  await click(action(dialog, "addEndpoint")!);
  const saved = rendered.provider.log.find(({ op }) => op === "cmux.chief.backend.add")?.params;
  expect(saved).toMatchObject({ preset: id, baseUrl });
  await chooseAction(rendered, (saved as { id: string }).id, "edit");
  expect(panel()?.querySelector("select")?.value).toBe(region);
});

test("Kimi Code forwards the selected region to sign-in", async () => {
  const rendered = await render(mockModels.empty);
  await pick("kimi-code");
  const dialog = panel()!;
  await changeRegion(dialog.querySelector("select")!, "kimiChina");
  await click(action(dialog, "connectChatGPTDevice")!);
  expect(rendered.provider.modelRuns).toEqual([
    { action: "connectChatGPTDevice", provider: "kimi", openBrowser: true, region: "kimiChina" },
  ]);
  expect(dialog.querySelector("input[type=password]")).toBeNull();
  await press(dialog, "Escape");
  expect(rendered.provider.modelRuns.at(-1)).toEqual({ action: "cancelChatGPTDevice" });
});

test("OpenRouter opens on its key and saves it through the existing API-key operation", async () => {
  const rendered = await render(mockModels.empty);
  await pick("openrouter");
  const dialog = panel()!;
  await changeValue(dialog.querySelector("input[type=password]")!, "sk-or-fixture");
  await click(action(dialog, "addKey")!);
  expect(rendered.provider.modelRuns).toEqual([
    {
      action: "addKey",
      provider: "openrouter",
      key: "sk-or-fixture",
      verifyAccess: true,
      servesCloud: false,
    },
  ]);
});

test("older local account links retain their exact Models row", async () => {
  const rendered = await render(mockModels.macOnly, "/settings/models?focus=claude-login");
  expect(rendered.history.location.search).toContain("focus=models.connection.claude-login");
  expect(row(rendered, "claude-login").getAttribute("tabindex")).toBe("-1");
  expect(rendered.container.querySelector("[data-link-missing]")).toBeNull();
});

// Leo, 2026-11-30: "it keeps trying to send me to the gemini cli which has long since been deprecated in
// favour of antigravity" (paraphrased in the PR). Connect with Antigravity on this Mac runs agy's own sign-in.
test("Antigravity on this Mac signs in with agy, never Gemini CLI or an Accounts reauth", async () => {
  const rendered = await renderPage({
    path: "/settings/models?focus=models.add.antigravity",
    setup: (provider) => {
      provider.models = structuredClone(mockModels.macOnly);
      provider.harnesses = {
        ...provider.harnesses,
        harnesses: [
          ...provider.harnesses.harnesses,
          { id: "antigravity", name: "Antigravity", kind: "acp", source: "path", problem: null, auth: "signedOut" },
        ],
      };
    },
  });
  page = rendered;
  expect(panel()?.textContent).toContain("Antigravity");
  expect(panel()?.textContent).not.toContain("Gemini CLI");
  await click(action(panel()!, "localSignIn")!);
  await settle();
  expect(rendered.provider.harnessRuns.filter((run) => run.action !== "refresh")).toEqual([
    { action: "signIn", id: "antigravity" },
  ]);
  expect(rendered.provider.accountRuns.filter((run) => run.action === "reauth")).toEqual([]);
});

test("Cancel and esc close the Antigravity connect", async () => {
  await render(mockModels.macOnly, "/settings/models?focus=models.add.antigravity");
  const cancel = [...panel()!.querySelectorAll("button")].find((b) => b.textContent?.startsWith("Cancel"))!;
  await click(cancel);
  expect(panel()).toBeNull();
});

test("Antigravity with no agy on this Mac offers Install and Connect, which installs then signs in", async () => {
  const rendered = await render(mockModels.macOnly, "/settings/models?focus=models.add.antigravity");
  const connect = action(panel()!, "localSignIn")!;
  expect(connect.textContent).toContain("Install and Connect");
  await click(connect);
  await settle();
  expect(rendered.provider.harnessRuns.filter((run) => run.action !== "refresh")).toEqual([
    { action: "signIn", id: "antigravity" },
  ]);
});

// Detected accounts, the retired Gemini entry and local presets are not separate Connect choices.
const separateConnections = providerCatalog.filter(
  (provider) => !provider.detectedOnly && !["gemini", "ollama", "lm-studio"].includes(provider.id),
);

test.each(separateConnections.map((provider) => provider.id))(
  "Connect opens the matching provider form for %s",
  async (id) => {
    await render(mockModels.empty);
    await pick(id);
    expect(panel()?.dataset.modelsDialog).toBe(id);
  },
);

const agentChoices = () =>
  [...catalog().querySelectorAll<HTMLElement>('[data-models-group="agents"] [data-models-agent]')].map(
    (row) => row.dataset.modelsAgent,
  );
const choiceNames = () =>
  [...catalog().querySelectorAll<HTMLElement>("[data-models-choice]")].map((row) => row.textContent?.trim());

test("Connect providers lists every picker harness once, beside the catalog, and none inline", async () => {
  const rendered = await render(mockModels.empty);
  await settle();
  const root = card(rendered);
  expect(root.querySelector("[data-model-harness]")).toBeNull();
  await click(add());
  // Harnesses a catalog provider covers stay that provider's one row.
  for (const id of ["cursor", "muse", "pi", "kiro", "factory-droid", "openclaw"]) expect(agentChoices()).toContain(id);
  for (const id of ["claude", "codex", "antigravity", "grok", "github-copilot-cli", "opencode", "deepseek"]) {
    expect(agentChoices()).not.toContain(id);
  }
  expect(choice("grok")).toBeTruthy();
  const names = choiceNames();
  expect(names.length).toBe(new Set(names).size);
  expect(catalog().querySelector('[data-models-agent="openclaw"] .models-provider-mark')?.textContent).toBe("O");
});

test("A provider with an account leaves Connect providers; its stack adds more", async () => {
  const rendered = await render(mockModels.macLogins);
  await settle();
  const root = card(rendered);
  expect(root.querySelector('[data-models-stack="codex"] .models-stack-parent [data-stack-add]')).toBeTruthy();
  await click(add());
  expect(catalog().querySelector('[data-models-choice="chatgpt"]')).toBeNull();
  expect(catalog().querySelector('[data-models-choice="claude"]')).toBeNull();
  expect(catalog().querySelector('[data-models-choice="openai"]')).toBeTruthy();
});

test("An installed coding agent signs in from Connect providers", async () => {
  page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = structuredClone(mockModels.empty);
      provider.harnesses.harnesses.push({ id: "kiro", name: "Kiro", kind: "acp", source: "path", problem: null });
    },
  });
  await settle();
  await click(add());
  await click(catalog().querySelector('[data-models-agent="kiro"]')!);
  await settle();
  expect(ops(page.provider, "cmux.settings.harnesses.run")).toContainEqual({ action: "signIn", id: "kiro" });
});

test("Muse Code's own sign-in is its own stack with the account name, and leaves Connect providers", async () => {
  const models = structuredClone(mockModels.empty);
  models.personal.connections.push({
    id: "muse-native-login",
    kind: "native-login",
    // The daemon sends Muse with provider "openai": it must not land in the Codex stack.
    provider: "openai",
    families: ["muse"],
    label: "Ada Lovelace",
    email: null,
    plan: null,
    signedIn: true,
    enabled: true,
    defaultFor: [],
    servesCloud: false,
  });
  const rendered = await render(models);
  await settle();
  const stack = card(rendered).querySelector<HTMLElement>('[data-models-stack="muse"]')!;
  expect(stack.querySelector(".models-stack-parent")?.textContent).toContain("Muse Code");
  expect(stack.textContent).toContain("Ada Lovelace");
  expect(card(rendered).querySelector('[data-models-stack="codex"]')).toBeNull();
  await click(add());
  expect(agentChoices()).not.toContain("muse");
});

test("Cloud connections do not request local picker harnesses", async () => {
  const rendered = await render(mockModels.macOnly, "/settings/cloud");
  expect(card(rendered).querySelector("[data-model-harness]")).toBeNull();
  expect(ops(rendered.provider, "cmux.chief.backend.list")).toEqual([]);
});
