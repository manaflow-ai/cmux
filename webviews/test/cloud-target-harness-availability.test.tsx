// l10n-allow-file: test fixtures.
// With Cloud as the target, the composer's model chip and the Cloud start name only an agent Cloud runs
// (cloudRunnablePick, cloudPickerEntries.ts `cloudAgentFor`). A pick made for this Mac (`claude-sr2`, a
// launch profile only this Mac's acpmux has) never carries over: the chip read "Claude Code (sr2
// internal)" while the picker under it, which lists only Cloud's agents, read "Claude Code".
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
  "MutationObserver",
  "ResizeObserver",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let window: JSDOM["window"];
let host: HTMLElement;

beforeAll(() => {
  window = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "http://localhost/" })
    .window;
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    localStorage: window.localStorage,
    MutationObserver: window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  host = window.document.getElementById("root")!;
});

afterEach(async () => {
  const { forgetCloudAgentPicksForTests } = await import("../src/agent-session/acpmux/cloudAgentPick");
  forgetCloudAgentPicksForTests();
  window.localStorage.clear();
  host.replaceChildren();
});

afterAll(async () => {
  await teardownDom(saved, { scope });
});

const OPUS = { id: "claude-opus-5-5", name: "Opus 5.5" };
/// This Mac's catalog as acpmux lists it: Claude Code, its sr2 launch profile (Claude's icon, its own
/// family), Codex, and Gemini CLI, which a Cloud machine does not carry.
const CATALOG = [
  { id: "claude", name: "Claude Code", family: "claude", models: [OPUS] },
  { id: "claude-sr2", name: "Claude Code (sr2 internal)", family: "claude-sr2", icon: "claude", models: [OPUS] },
  { id: "codex", name: "Codex", family: "codex", models: [{ id: "gpt-6.2-sol", name: "GPT-6.2 Sol" }] },
  { id: "gemini", name: "Gemini CLI", family: "gemini", models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }] },
];

function snapshot(place: "local" | "cloud", harness: string, model = OPUS.id) {
  return {
    ...noChat(),
    catalog: CATALOG,
    summary: { sessionId: "", harness, model, turnCount: 0, cwd: "/Users/you/src/cmuxterm-hq" },
    ...(place === "cloud" ? { startsOnCloud: true as const } : {}),
  };
}

/// Draws the composer chips for `snap` and returns the agent they name (the picker probe's chip harness),
/// the agent the Cloud send would start, and every chip's text.
async function chips(snap: ReturnType<typeof snapshot>, served?: unknown, openMenu = false) {
  const { createRoot } = await import("react-dom/client");
  const { ChatComposerChips } = await import("../src/agent-session/acpmux/App");
  const { CloudServedContext } = await import("../src/agent-session/acpmux/cloudServed");
  const { chipProbe } = await import("../src/agent-session/acpmux/chipProbe");
  const { cloudStartPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const mount = window.document.createElement("div");
  host.replaceChildren(mount);
  const root: Root = createRoot(mount);
  const body = (
    <QueryClientProvider client={new QueryClient()}>
      <ChatComposerChips snapshot={snap} />
    </QueryClientProvider>
  );
  await act(async () =>
    root.render(
      served ? (
        <CloudServedContext.Provider value={{ served: served as never }}>{body}</CloudServedContext.Provider>
      ) : (
        body
      ),
    ),
  );
  if (openMenu) {
    await act(async () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!.click());
  }
  const probe: { last: Record<string, unknown> | null } = chipProbe;
  const out = {
    chip: probe.last?.chipHarness as string | undefined,
    pickerHarnesses: probe.last?.pickerHarnesses as string[] | undefined,
    send: cloudStartPick({ harness: snap.summary.harness }).harness,
    text: window.document.body.textContent ?? "",
    account: window.document.querySelector(".acpmux-cols-profile")?.getAttribute("aria-label"),
  };
  await act(async () => root.unmount());
  return out;
}

const SERVED = { runnableFamilies: ["claude", "codex"], families: { claude: true, codex: true } };

test("a Cloud pick of this Mac's launch profile reads as the agent Cloud runs, in the chip, the picker and the send", async () => {
  const { holdCloudAgentPick, cloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  // A pick handed over from this Mac's sr2 chat (a split, an older build's remembered pick).
  holdCloudAgentPick({ harness: "claude-sr2", model: OPUS.id, effort: "high" });
  expect(cloudAgentPick()).toEqual({ harness: "claude", model: OPUS.id, effort: "high" });
  for (const served of [undefined, SERVED]) {
    const drawn = await chips(snapshot("cloud", "claude-sr2"), served);
    expect(drawn.chip).toBe("claude");
    expect(drawn.pickerHarnesses).toContain("claude");
    expect(drawn.pickerHarnesses).not.toContain("claude-sr2");
    expect(drawn.pickerHarnesses).toContain(drawn.chip!);
    expect(drawn.send).toBe("claude");
    expect(drawn.text).not.toContain("sr2");
  }
});

test("Cloud's remembered pick of a local-only harness, written by an older build, falls back when read", async () => {
  window.localStorage.setItem(
    "cmux.acpmux.cloudLastPick",
    JSON.stringify({ pick: { harness: "claude-sr2", model: OPUS.id }, picked: true }),
  );
  const { cloudPickShown, cloudStartPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  expect(cloudPickShown(undefined)).toEqual({ harness: "claude", model: OPUS.id });
  expect(cloudStartPick(undefined).harness).toBe("claude");
  const drawn = await chips(snapshot("cloud", "claude-sr2"), SERVED);
  expect(drawn.chip).toBe("claude");
  expect(drawn.text).not.toContain("sr2");
});

test("with no Cloud pick yet, this Mac's sr2 chat starts Cloud on Claude Code, not on sr2", async () => {
  const drawn = await chips(snapshot("cloud", "claude-sr2"), SERVED);
  expect(drawn.chip).toBe("claude");
  expect(drawn.send).toBe("claude");
});

test("an agent the host says Cloud does not serve falls back to Cloud's default agent and drops its model", async () => {
  const { holdCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  window.localStorage.setItem(
    "cmux.acpmux.cloudLastPick",
    JSON.stringify({ pick: { harness: "gemini", model: "gemini-4-neon" }, picked: true }),
  );
  const drawn = await chips(snapshot("cloud", "gemini", "gemini-4-neon"), SERVED);
  expect(drawn.chip).toBe("claude");
  expect(drawn.pickerHarnesses).toContain(drawn.chip!);
  expect(drawn.text).not.toContain("Gemini 4 Neon");
  // A harness the host names as served is kept, whatever its id.
  holdCloudAgentPick({ harness: "gemini" });
  const named = await chips(snapshot("cloud", "gemini", "gemini-4-neon"), { ...SERVED, servedHarnesses: ["gemini"] });
  expect(named.chip).toBe("gemini");
});

test("switching the target back to This Mac shows this Mac's own pick again, sr2 included", async () => {
  const { holdCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  holdCloudAgentPick({ harness: "codex", model: "gpt-6.2-sol" });
  expect((await chips(snapshot("cloud", "claude-sr2"), SERVED)).chip).toBe("codex");
  const local = await chips(snapshot("local", "claude-sr2"));
  expect(local.chip).toBe("claude-sr2");
  expect(local.pickerHarnesses).toContain("claude-sr2");
  expect((await chips(snapshot("cloud", "claude-sr2"), SERVED)).chip).toBe("codex");
});

test("a v2 Cloud target drops old machine agents from the picker and normalizes their remembered pick", async () => {
  const { holdCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  holdCloudAgentPick({ harness: "pi", model: "old-pi-model" });
  const snap = snapshot("cloud", "pi", "old-pi-model");
  snap.catalog = [
    ...CATALOG,
    { id: "cloud-v2", name: "Cloud V2", family: "cloud-v2", models: [] },
    { id: "pi", name: "pi", family: "pi", models: [] },
    { id: "opencode", name: "OpenCode", family: "opencode", models: [] },
  ];
  const drawn = await chips(snap, SERVED);
  expect(drawn.pickerHarnesses).toEqual(["claude", "codex"]);
  expect(drawn.chip).toBe("claude");
  expect(drawn.send).toBe("claude");
  expect(drawn.text).not.toContain("old-pi-model");
});

test("the full composer of an opened v2 chat keeps its setup-token account and selectable models", async () => {
  const snap = snapshot("local", "cloud-v2", "claude/claude-opus-5-5");
  snap.summary.sessionId = "cloud-open";
  snap.summary.turnCount = 2;
  snap.catalog = [
    ...CATALOG,
    {
      id: "cloud-v2",
      name: "Cloud V2",
      family: "cloud-v2",
      models: [{ id: "claude/claude-opus-5-5", name: "Opus 5.5" }],
    },
  ];
  const drawn = await chips(
    snap,
    { ...SERVED, accounts: { claude: { id: "work-token", label: "Work token", kind: "claude-token" } } },
    true,
  );
  expect(drawn.account).toBe("Claude Code · Account: Work token");
  expect(drawn.text).toContain("Opus 5.5");
  expect(drawn.text).not.toContain("Runs on Cloud soon");
  expect(drawn.text).not.toContain("Not connected");
});
