// l10n-allow-file: test fixtures.
// cmux#59716 and its repeats: with Cloud picked, a pick of a provider not set up for Cloud left the chip on
// "Codex", and a send started Codex instead of asking to set the provider up. The real New Tab chips and
// model menu in JSDOM, with the host's Cloud readiness answer (cloudServed.ts):
//   1. no provider set up: each family's tab leads with its own Connect row, a model under it never becomes
//      the pick, and nothing falls back to Codex (the chip and the Cloud send keep the shown agent);
//   2. a send then names that agent, and the host's refusal draws Connect Claude to use Cloud with the
//      message kept, never a Codex chat;
//   3. a provider set up for Cloud: a picked model is what the chip names and what the send starts.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { until } from "./support/until";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "ResizeObserver",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
const added: string[] = [];
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  Object.assign(dom.window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: dom.window.Node,
    Element: dom.window.Element,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: (dom.window as unknown as { ResizeObserver: unknown }).ResizeObserver,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
  });
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key) && !(key in scope)) {
      added.push(key);
      scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
    }
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  (await import("../src/agent-session/acpmux/cloudAgentPick")).forgetCloudAgentPicksForTests();
  (await import("../src/agent-session/acpmux/cloudModePick")).clearCloudModePick();
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.document.body.querySelectorAll(".ui-popup").forEach((node) => node.remove());
  dom.window.localStorage.clear();
  delete (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions;
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const key of added) delete scope[key];
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;
type Summary = NonNullable<Snapshot["summary"]>;
type Call = { method: string; params: Record<string, unknown> };

const FOLDER = "/home/dev/cloud-no-fallback";

async function catalog(): Promise<Snapshot["catalog"]> {
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  return BUNDLED_MODEL_CATALOG.harnesses.map((harness) => ({
    id: harness.id,
    name: harness.name,
    family: harness.families[0],
    models: harness.models.map((model) => ({ id: model.id, name: model.name })),
  })) as Snapshot["catalog"];
}

/// A New Tab page on `harness` before its first send; `startsOnCloud`: Cloud is picked in Runs On.
async function newTab(startsOnCloud: boolean, harness: string): Promise<Snapshot> {
  return {
    type: "snapshot",
    protocolVersion: 1,
    origin: "local",
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog: await catalog(),
    summary: { sessionId: "", harness, turnCount: 0, cwd: FOLDER } as Summary,
    ...(startsOnCloud ? { startsOnCloud: true } : {}),
  } as Snapshot;
}

const calls: Call[] = [];
type CloudServed = import("../src/agent-session/acpmux/cloudServed").CloudServed;
/// The host's Cloud readiness answer: which families a connection serves on Cloud.
const readiness = (families: Record<string, boolean>): CloudServed => ({
  runnableFamilies: ["claude", "codex"],
  families,
});
let served: CloudServed = readiness({ claude: false, codex: false });
async function render(snapshot: Snapshot) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { NewTabComposerChips } = await import("../src/agent-session/acpmux/App");
  const { CloudServedContext } = await import("../src/agent-session/acpmux/cloudServed");
  (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions = new Proxy(
    {},
    {
      get:
        (_target, method) =>
        async (params: Record<string, unknown> = {}) =>
          void calls.push({ method: String(method), params }),
    },
  );
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <CloudServedContext.Provider
          value={{
            served,
            refresh: () => undefined,
            openSettings: (family: string) => void calls.push({ method: "openSettings", params: { family } }),
          }}
        >
          <NewTabComposerChips snapshot={snapshot} cwd={FOLDER} />
        </CloudServedContext.Provider>
      </QueryClientProvider>,
    ),
  );
  await settle();
}

const doc = () => dom.window.document;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const chip = () => host.querySelector<HTMLElement>('[data-menu="Model"]')!;
const chipFace = () => `${chip().textContent ?? ""} ${chip().getAttribute("title") ?? ""}`;
const cols = () => doc().querySelector<HTMLElement>(".acpmux-cols");
const nameOf = (row: Element) => row.querySelector(".acpmux-cols-name")?.textContent ?? "";
const click = async (target: HTMLElement) => {
  await act(async () => target.click());
  await settle();
};

const tabs = () => [...cols()!.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]')];
const rows = () => [...cols()!.querySelectorAll<HTMLElement>('.acpmux-cols-row[role="option"]')];
const connectRow = () => cols()!.querySelector<HTMLElement>(".acpmux-cols-unlock");

async function openMenu() {
  if (!cols()) await click(chip());
  await until(
    () => cols() !== null,
    () => settle(),
  );
}

async function openTab(name: string) {
  await openMenu();
  const tab = tabs().find((candidate) => candidate.getAttribute("aria-label") === name);
  expect(tab, `the ${name} tab`).toBeDefined();
  await click(tab!);
}

/// The agent, model and level the next Cloud send starts (cloudAgentPick.ts `cloudStartPick`, which both
/// Cloud sends read): what the chips drew.
async function sendPick(harness: string) {
  const { cloudStartPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  return cloudStartPick({ harness });
}

for (const page of ["claude", "codex"])
  test(`no provider set up for Cloud (a ${page} page): each family shows its Connect row, and a model under it is no pick`, async () => {
    calls.length = 0;
    served = readiness({ claude: false, codex: false });
    await render(await newTab(true, page));
    const before = chipFace();
    for (const [family, name] of [
      ["claude", "Claude Code"],
      ["codex", "Codex"],
    ] as const) {
      await openTab(name);
      // The tab leads with its own way in, named for it, over Not connected.
      const connect = connectRow();
      expect(connect?.textContent).toContain(`Connect ${name}`);
      expect(connect?.textContent).toContain("Not connected");
      // A model under it is not a pick: clicking one changes nothing the chip or the send names. Not the
      // running model's row, whose click is a no-op anyway.
      const model = rows().find((row) => row.getAttribute("aria-selected") !== "true");
      expect(model, `a model row under ${name}`).toBeDefined();
      await click(model!);
      expect(chipFace()).toBe(before);
      // The Connect row asks for that family's own setup, never another's.
      await click(connectRow()!);
      expect(calls.filter((call) => call.method === "openSettings").at(-1)?.params).toEqual({ family });
    }
    const { cloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
    expect(cloudAgentPick()).toBeUndefined();
    // The send starts the agent the page shows. On the Claude page this is the no-fallback guard: Claude
    // stays Claude, never Codex in its place.
    expect((await sendPick(page)).harness).toBe(page);
    if (page === "claude") expect(chipFace()).not.toContain("GPT");
    // This Mac starts nothing for a chat the Cloud machine runs.
    expect(calls.filter((call) => call.method.startsWith("chat."))).toEqual([]);
  });

// The send itself is the host's (CloudSetup.swift refuses it as cloud_setup_required): here the pick the send
// names, then what the pane draws for that refusal.
test("with Claude not set up, the send names Claude, and its refusal draws Connect Claude to use Cloud with the message kept, never Codex", async () => {
  calls.length = 0;
  served = readiness({ claude: false, codex: false });
  await render(await newTab(true, "claude"));
  const pick = await sendPick("claude");
  expect(pick.harness).toBe("claude");
  const { renderToStaticMarkup } = await import("react-dom/server");
  const { CloudStartView } = await import("../src/agent-session/acpmux/CloudStartView");
  const { cloudStartBegun, cloudStartEnded } = await import("../src/agent-session/acpmux/cloudStartProgress");
  const { translate } = await import("../src/agent-session/acpmux/i18n");
  // The host refuses a start no connection serves with the family and model the send named (CloudSetup.swift).
  const begun = cloudStartBegun("k", "hi", FOLDER, pick.harness);
  const ended = cloudStartEnded(begun, "k", {
    ok: false,
    code: "cloud_setup_required",
    details: {
      family: pick.harness,
      ...(pick.model ? { model: pick.model } : {}),
    },
  });
  expect(ended?.cloudSetup?.family).toBe("claude");
  const html = renderToStaticMarkup(<CloudStartView start={ended!} onSetUp={() => undefined} />);
  expect(html).toContain(translate("cloudSetup.familyTitle", { name: "Claude" }));
  // The message is kept, said so, and shown: it sends once Claude is connected.
  expect(html).toContain(translate("cloudSetup.body", { name: "Claude" }));
  expect(html).toContain(">hi<");
  expect(html).not.toContain("Codex");
  expect(html).not.toContain(translate("cloudSetup.familyTitle", { name: "Codex" }));
});

for (const [model, name] of [
  ["claude-fable-5-2", "Fable 5.2"],
  ["claude-opus-5-5", "Opus 5.5"],
] as const)
  test(`with Claude set up for Cloud, ${name} picked on a Codex page is what the chip names and the send starts`, async () => {
    calls.length = 0;
    served = readiness({ claude: true, codex: true });
    await render(await newTab(true, "codex"));
    expect(chipFace()).toContain("GPT");
    await openTab("Claude Code");
    expect(connectRow()).toBeNull();
    const row = rows().find((candidate) => nameOf(candidate) === name);
    expect(row, `the ${name} row`).toBeDefined();
    await click(row!);
    // A few renders for the pick to reach the chip; a chip that never names it fails the assertion below.
    for (let turn = 0; turn < 20 && !chipFace().includes(name); turn += 1) await settle();
    // The chip names the picked model under its own provider, never Codex or a bare harness name.
    expect(chipFace()).toContain(`Claude ${name}`);
    expect(chipFace()).not.toContain("GPT");
    expect(chipFace()).not.toContain("Codex");
    const pick = await sendPick("codex");
    expect(pick.harness).toBe("claude");
    expect(pick.model).toBe(model);
    expect(calls.filter((call) => call.method.startsWith("chat."))).toEqual([]);
  });
