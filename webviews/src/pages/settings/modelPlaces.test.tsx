// Settings > Models lists every model connection the person set up, on this Mac and on the Cloud machine, and each
// row says where it serves chats the same way (Local, Cloud, Both). Regression: Models listed acpmux's routes only,
// so a sign-in made on the Cloud machine (Claude Code, Antigravity, Gemini there) was missing, and no row said
// where it worked.
import { afterAll, afterEach, expect, test } from "bun:test";
import { setExperimentSwitches } from "../../experiments/switches";
import { canAddProvider, providerById } from "./providerCatalog";
import {
  bridgeRoute,
  allModelConnections,
  cloudMachineLogins,
  modelPlace,
  stackItemPlace,
} from "./components/modelPlaces";
import { buildProviderStacks } from "./components/modelStacks";
import { mockModels } from "./mockModels";
import type { ModelConnection, ModelsState, ProviderAccount } from "./ops";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, click } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
  setExperimentSwitches({});
});

const antigravityMac: ModelConnection = {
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

/** The person's setup: this Mac's CLI logins, a ChatGPT plan and a Claude token (both serve Cloud too), an API key
 * turned off for Cloud, Antigravity signed in on this Mac, and Claude Code and Antigravity signed in on the Cloud
 * machine. */
const chosen: ModelsState = {
  ...mockModels.macLogins,
  personal: {
    ...mockModels.macLogins.personal,
    connections: [...mockModels.macLogins.personal.connections, antigravityMac],
  },
  cloudClaudeLogin: { phase: "connected", error: null, machine: "vm_a" },
  cloudAntigravityLogin: { phase: "connected", error: null, machine: "vm_a" },
};

const CHOSEN_PLACES = {
  "codex-login": "local",
  "claude-login": "local",
  chatgpt: "both",
  "claude-token": "both",
  "openrouter-key": "local",
  "antigravity-login": "local",
  "claude-cloud-login": "cloud",
  "antigravity-cloud-login": "cloud",
} as const;

const render = async (models: ModelsState, path: string) => {
  page = await renderPage({
    path,
    setup: (provider) => {
      provider.models = structuredClone({
        cloudHarnesses: ["claude", "codex", "antigravity"],
        ...models,
      });
    },
  });
  return page;
};
const card = (rendered: Rendered, id: "models" | "cloudModels") =>
  rendered.container.querySelector<HTMLElement>(`[data-card="${id}"]`)!;
const rows = (scope: HTMLElement) => [...scope.querySelectorAll<HTMLElement>("[data-connection]")];
const places = (scope: HTMLElement) =>
  Object.fromEntries(
    rows(scope).map((row) => [
      row.dataset.connection,
      row.querySelector<HTMLElement>("[data-model-place]")?.dataset.modelPlace,
    ]),
  );
const badges = (scope: HTMLElement) =>
  Object.fromEntries(
    rows(scope).map((row) => [row.dataset.connection, row.querySelector("[data-model-place]")?.textContent]),
  );

test("the one list is every chosen connection, each with where it serves chats", () => {
  const list = allModelConnections(chosen);
  expect(list.map((c) => c.id).sort()).toEqual(Object.keys(CHOSEN_PLACES).sort());
  expect(Object.fromEntries(list.map((c) => [c.id, modelPlace(c)]))).toEqual(CHOSEN_PLACES);
});

test("a route turned off for Cloud is Local until it is turned back on", () => {
  const key = mockModels.macLogins.personal.connections.find((c) => c.id === "openrouter-key")!;
  expect(modelPlace({ ...key, servesCloud: false, canServeCloud: true })).toBe("local");
  expect(modelPlace({ ...key, servesCloud: true })).toBe("both");
});

test("a Models row that merges accounts of one email serves everywhere any of them does", () => {
  const codexLogin = mockModels.macLogins.personal.connections.find((c) => c.id === "codex-login")!;
  const chatgpt = mockModels.macLogins.personal.connections.find((c) => c.id === "chatgpt")!;
  // A Codex CLI login (this Mac) and a ChatGPT plan (this Mac and Cloud) of one email are one row.
  const stacks = buildProviderStacks([codexLogin, { ...chatgpt, email: codexLogin.email }], []);
  const codex = stacks.find((stack) => stack.id === "codex")!;
  expect(codex.items).toHaveLength(1);
  expect(stackItemPlace(codex.items[0]!)).toBe("both");
  // Apart, each keeps its own.
  const apart = buildProviderStacks([codexLogin, chatgpt], []).find((stack) => stack.id === "codex")!;
  expect(apart.items.map(stackItemPlace).sort()).toEqual(["both", "local"]);
});

test("the Cloud machine's Claude Code never takes this Mac's Claude Code account", () => {
  const macClaude: ProviderAccount = {
    id: "claude-builtin",
    family: "claude",
    name: "Claude Code",
    home: null,
    shadowOf: null,
    signedIn: true,
    plan: "max",
    email: "alex@example.com",
    enabled: true,
    builtin: true,
  };
  // Only the Cloud row is listed: the Mac's account stays its own row, Local.
  const [cloudClaude] = cloudMachineLogins(chosen, chosen.cloudClaudeLogin);
  const claude = buildProviderStacks([cloudClaude!], [macClaude]).find((stack) => stack.id === "claude")!;
  const places = Object.fromEntries(
    claude.items.map((item) => [
      item.kind === "connection" ? item.connection.id : item.account.id,
      stackItemPlace(item),
    ]),
  );
  expect(places).toEqual({ "claude-cloud-login": "cloud", "claude-builtin": "local" });
});

test("Models lists the Cloud machine's sign-ins with this Mac's, each row badged Local, Cloud or Both", async () => {
  const rendered = await render(chosen, "/settings/models");
  const models = card(rendered, "models");
  expect(places(models)).toEqual(CHOSEN_PLACES);
  expect(badges(models)).toMatchObject({
    "codex-login": "Local",
    chatgpt: "Both",
    "claude-cloud-login": "Cloud",
  });
  // The badge is not part of the row's name (a switch or menu named by it says only the connection).
  const chatgpt = models.querySelector<HTMLElement>('[data-connection="chatgpt"]')!;
  const name = chatgpt.querySelector(".models-connection-name")!;
  expect(name.textContent).not.toContain("Both");
  expect(name.contains(chatgpt.querySelector("[data-model-place]"))).toBe(false);
});

test("Models asks the host for the Cloud machine's sign-ins", async () => {
  const rendered = await render(chosen, "/settings/models");
  expect(rendered.provider.modelChecks).toContainEqual({ action: "checkClaudeLogin", cloud: true });
  expect(rendered.provider.modelChecks).toContainEqual({
    action: "checkGoogleLogin",
    agent: "antigravity",
  });
  expect(rendered.provider.modelChecks).toContainEqual({
    action: "checkGoogleLogin",
    agent: "gemini",
  });
});

test("Cloud badges its rows the same way, from the same list", async () => {
  const rendered = await render(chosen, "/settings/cloud");
  const cloud = card(rendered, "cloudModels");
  const shown = places(cloud);
  expect(Object.keys(shown)).toEqual(expect.arrayContaining(["claude-cloud-login", "antigravity-cloud-login"]));
  // A route Cloud can use once turned on for it shows here too, said Local until then.
  for (const [id, place] of Object.entries(shown)) expect(place).toBe(CHOSEN_PLACES[id as keyof typeof CHOSEN_PLACES]);
});

test("signing out of the Cloud machine's Claude Code from Models signs out there", async () => {
  const rendered = await render(chosen, "/settings/models");
  const models = card(rendered, "models");
  await click(models.querySelector('[data-menu="connection-claude-cloud-login"]')!);
  await click(document.querySelector('[role="menuitem"][data-value="signOutClaude"]')!);
  expect(rendered.provider.modelRuns.at(-1)).toEqual({
    action: "signOutClaude",
    cloud: true,
    machine: "vm_a",
  });
});

test("a closed Cloud gate hides places and does not query machine sign-ins", async () => {
  setExperimentSwitches({ cloudRelease: false });
  const rendered = await render(chosen, "/settings/models");
  const models = card(rendered, "models");
  expect(models.querySelector("[data-model-place]")).toBeNull();
  expect(models.querySelector('[data-connection="claude-cloud-login"]')).toBeNull();
  expect(
    rendered.provider.modelChecks.some(
      (c) => c.action === "checkGoogleLogin" || (c.action === "checkClaudeLogin" && c.cloud),
    ),
  ).toBe(false);
});

test("the bridge accepts managed subscriptions and direct keys only", () => {
  const rows = chosen.personal.connections;
  for (const id of ["chatgpt", "claude-token"]) expect(bridgeRoute(rows.find((c) => c.id === id)!)).toBe(true);
  for (const id of ["codex-login", "claude-login", "openrouter-key"])
    expect(bridgeRoute(rows.find((c) => c.id === id)!)).toBe(false);
  for (const id of ["chatgpt", "claude", "anthropic", "openai"])
    expect(canAddProvider(providerById(id)!, true, true)).toBe(true);
  for (const id of ["google", "copilot", "openrouter", "kimi-code"])
    expect(canAddProvider(providerById(id)!, true, true)).toBe(false);
});

test("two ChatGPT workspaces with the same email and plan have independent controls", () => {
  const plan = chosen.personal.connections.find((c) => c.kind === "chatgpt-plan")!;
  const other = { ...plan, id: "chatgpt-2", credentialInstance: "second", servesCloud: false };
  const [stack] = buildProviderStacks([plan, other], []);
  expect(stack!.items.map(stackItemPlace)).toEqual(["both", "local"]);
  expect(stack!.items.map((row) => row.members?.length)).toEqual([1, 1]);
});

test("Cloud filters unsupported routes even though the internal bridge is absent from the visible harnesses", async () => {
  page = await renderPage({
    path: "/settings/cloud",
    setup: (provider) => {
      provider.harnesses = { ...provider.harnesses, cloudBridge: true, harnesses: [] };
      provider.models = structuredClone(chosen);
    },
  });
  const cloud = card(page, "cloudModels");
  expect(places(cloud).chatgpt).toBe("both");
  expect(cloud.querySelector('[data-connection="openrouter-key"]')).toBeNull();
  await click(cloud.querySelector("[data-models-add]")!);
  expect(document.querySelector('[data-models-choice="chatgpt"]')).not.toBeNull();
  expect(document.querySelector('[data-models-choice="copilot"]')).toBeNull();
});
