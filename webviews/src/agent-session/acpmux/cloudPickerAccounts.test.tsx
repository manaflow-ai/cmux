// A Cloud chat's model picker lists only what its Cloud machine runs (cmux#66503): this Mac's own
// launch profiles (`claude-sr2`, a Claude Code profile only this Mac's acpmux has) and a folder's
// profile never list there, as a harness or as an account in the Claude tab's card ("Other Claude Code
// accounts"). The host's served-readiness path (cmux#54956) once skipped that filter. A chat on this
// Mac keeps them all.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { heldFork } from "./forkHold";
import { OnNewTab } from "./newTabComposer";
import { setNativeHost } from "./native";
import { takeHandedCloudStart } from "./commandPlace";
import { CLOUD_TEAM_CHANGE_EVENT, setCloudMachinesForTestAccount } from "./cloudMachines";
import { setExperimentSwitches } from "../../experiments/switches";
import type { InferenceTiers } from "./inferenceConsent";
import type { AcpmuxSnapshot } from "./model";
import type { CloudServed } from "./cloudServed";
import { settleReact } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";

const { ComposerPickers } = await importWithDom(() => import("./ComposerPickers"));
const { composerSettingsSnapshot, setComposerSettings } = await importWithDom(() => import("./composerSettings"));
const { CloudServedContext } = await importWithDom(() => import("./cloudServed"));
const { cloudPickerEntries, cloudServedEntries } = await importWithDom(() => import("./cloudPickerEntries"));
const { chipProbe } = await importWithDom(() => import("./chipProbe"));
const { resetStartModesForTests } = await importWithDom(() => import("./startMode"));
const { clearCloudModePick } = await importWithDom(() => import("./cloudModePick"));
const { cloudInference } = await importWithDom(() => import("./cloudV2Inference"));
const { linkScheme, setLinkScheme, settingsLink } = await importWithDom(() => import("./links"));
const { requestModelConsent } = await importWithDom(() => import("./inferenceBridge"));
const { sessionEntry } = await importWithDom(() => import("./sessionList"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "MouseEvent",
    "ShadowRoot",
    "HTMLElement",
    "Element",
    "localStorage",
    "IS_REACT_ACT_ENVIRONMENT",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "getComputedStyle",
    "MutationObserver",
    "ResizeObserver",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    MouseEvent: dom.window.MouseEvent,
    ShadowRoot: dom.window.ShadowRoot,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  resetStartModesForTests();
  clearCloudModePick();
  return dom.window.document.getElementById("root")!;
}

async function teardown(): Promise<void> {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  resetStartModesForTests();
  clearCloudModePick();
  cloudInference.hear({ "cmux.cloud": { inference: { state: "none", tier: "zdr", offer: [] } } });
}

afterEach(teardown);

const MODELS = [{ id: "opus", name: "Opus" }];
/// This Mac's acpmux catalog, as acpmux reports it: the machine agents; this Mac's launch profiles of
/// them (`claude-sr2` as its harness file declares it: its own family, Claude's icon; `claude-sr` and
/// `codex-acp` with no family); a folder's profile; and other products Cloud lists as "Runs on Cloud soon".
const CATALOG: AcpmuxSnapshot["catalog"] = [
  { id: "claude", name: "Claude Code", models: MODELS },
  { id: "claude-sr", name: "Claude through the subrouter account pool", models: MODELS },
  { id: "claude-sr2", name: "Claude Code (sr2 internal)", family: "claude-sr2", icon: "claude", models: MODELS },
  { id: "codex", name: "Codex", models: [] },
  { id: "codex-acp", name: "Codex (same as codex)", models: [] },
  { id: "claude-repo", name: "Claude Code (repo)", models: [], folder: { folder: "/r", state: "enabled" } },
  { id: "gemini", name: "Gemini CLI", models: [] },
  { id: "github-copilot", name: "GitHub Copilot", models: [] },
];
const LOCAL_ONLY = ["claude-sr", "claude-sr2", "codex-acp", "claude-repo"];

const SERVED: CloudServed = { runnableFamilies: ["claude", "codex"], families: { claude: true, codex: true } };

function chat(cloud: boolean): AcpmuxSnapshot {
  return {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog: CATALOG,
    origin: "local",
    summary: { sessionId: "", harness: "claude", turnCount: 0, cwd: "/Users/test/p" },
    ...(cloud ? { startsOnCloud: true as const } : {}),
  };
}

/// The harnesses the composer hands its model picker (chipProbe's `pickerHarnesses`).
async function pickerHarnesses(snapshot: AcpmuxSnapshot, served?: CloudServed, status?: unknown): Promise<string[]> {
  await teardown();
  chipProbe.last = null;
  root = createRoot(installDom());
  if (status) cloudInference.hear({ "cmux.cloud": { inference: status } });
  const pickers = (
    <ComposerPickers
      snapshot={snapshot}
      harnessesListed
      onModel={() => undefined}
      onMode={() => undefined}
      onEffort={() => undefined}
      showPlan
    />
  );
  await act(async () => {
    root!.render(
      served ? <CloudServedContext.Provider value={{ served }}>{pickers}</CloudServedContext.Provider> : pickers,
    );
  });
  // Read through the probe's type: the reset above would narrow `last` to null.
  const probe: { last: Record<string, unknown> | null } = chipProbe;
  return [...((probe.last?.pickerHarnesses as string[] | undefined) ?? [])];
}

test("a Cloud chat's picker lists none of this Mac's launch profiles when the host says what Cloud serves", async () => {
  const listed = await pickerHarnesses(chat(true), SERVED);
  expect(listed).toEqual(["claude", "codex", "github-copilot"]);
  expect(listed).not.toContain("gemini"); // The retired Gemini CLI stays hidden even with a cached catalog.
  for (const id of LOCAL_ONLY) expect(listed).not.toContain(id);
});

test("a Cloud chat's picker lists only the machine's agents before the host answers", async () => {
  const listed = await pickerHarnesses(chat(true));
  expect(listed).toEqual(["claude", "codex"]);
});

test("a chat on this Mac keeps its launch profiles", async () => {
  const listed = await pickerHarnesses(chat(false));
  for (const id of ["claude-sr", "claude-sr2", "codex-acp"]) expect(listed).toContain(id);
});

test("every Cloud entry list drops local-only profiles; host-named harnesses stay", () => {
  const entries = CATALOG as Parameters<typeof cloudServedEntries>[0];
  for (const list of [cloudServedEntries(entries, SERVED), cloudPickerEntries(entries)])
    for (const id of LOCAL_ONLY) expect(list.map((entry) => entry.id)).not.toContain(id);
  // A harness the host says Cloud serves (an endpoint it reaches) is listed whatever its id.
  const served = cloudServedEntries(entries, { ...SERVED, servedHarnesses: ["codex-acp"] });
  expect(served.map((entry) => entry.id)).toContain("codex-acp");
});

/// The backend's offer on a plan with included models (cloud-ts `GET /v1/model-route/inference`).
const INCLUDED = {
  state: "included",
  tier: "zdr",
  default: { agent: "claude", model: "particle-ai/particle-1", tier: "zdr", consent_needed: false },
  offer: [
    ["particle-ai/particle-1", "Particle-1"],
    ["moonshotai/kimi-k3.1-pro", "Kimi K3.1 Pro"],
  ].map(([model, name], rank) => ({
    id: `included:${model}`,
    agent: "claude",
    model,
    name,
    provider: "Particle",
    tier: "zdr",
    inference_mode: "zdr",
    rank,
  })),
  retention: null,
};
/// Cloud v2 is on when the catalog lists its bridge (cloudV2.ts `cloudV2On`).
const V2 = { id: "cloud-v2", name: "Cloud V2", models: [{ id: "claude/default", name: "Claude Code default" }] };

test("Cloud lists included models under Particle first, while local picks use the cmux endpoint", async () => {
  const onParticle = (cloud: boolean): AcpmuxSnapshot => ({
    ...chat(cloud),
    catalog: [...CATALOG, V2],
    summary: { sessionId: "", harness: "claude", model: "particle-ai/particle-1", turnCount: 0, cwd: "/Users/test/p" },
  });
  await teardown();
  cloudInference.hear({ "cmux.cloud": { inference: INCLUDED } });
  const hear = () => cloudInference.hear({ "cmux.cloud": { inference: INCLUDED } });
  // `pickerHarnesses` tears the last render down (which clears the offer), so it is said again after.
  const render = async (snapshot: AcpmuxSnapshot) => {
    await teardown();
    hear();
    chipProbe.last = null;
    root = createRoot(installDom());
    hear();
    await act(async () => {
      root!.render(
        <ComposerPickers
          snapshot={snapshot}
          harnessesListed
          onModel={() => undefined}
          onMode={() => undefined}
          onEffort={() => undefined}
          showPlan
        />,
      );
    });
    const probe: { last: Record<string, unknown> | null } = chipProbe;
    return [...((probe.last?.pickerHarnesses as string[] | undefined) ?? [])];
  };
  // Particle leads, ahead of Claude Code; the bridge is never listed.
  expect(await render(onParticle(true))).toEqual(["particle", "claude", "codex"]);
  // The chip and its cmux tab agree even though Claude Code runs the Cloud agent.
  const chip = dom!.window.document.querySelector(".acpmux-chips")!;
  expect(chip.textContent).toContain("Particle-1");
  expect(chip.textContent).not.toContain("particle-ai/particle-1");
  expect(chip.querySelector(".agent-mark")?.getAttribute("data-agent")).toBe("cmux");
  // This Mac uses a separate endpoint, never the synthetic Cloud provider entry.
  expect(await render(onParticle(false))).not.toContain("particle");
});

test("an installed Mac endpoint uses the live offer's reasoning default until the user chooses a level", async () => {
  const snapshot: AcpmuxSnapshot = {
    ...chat(false),
    catalog: [...CATALOG, { id: "cmux", name: "cmux", endpoint: true, requiresInferenceMode: true, models: [] }],
    summary: { sessionId: "", harness: "cmux", model: "particle-ai/particle-1", turnCount: 0 },
  };
  const levelled = {
    ...INCLUDED,
    offer: INCLUDED.offer.map((row) => ({
      ...row,
      tier: "retained",
      inference_mode: "free",
      efforts: ["none", "low", "medium", "high"],
      default_effort: "medium",
    })),
  };
  await pickerHarnesses(snapshot, undefined, levelled);
  const chip = () => dom!.window.document.querySelector(".acpmux-chips")!;
  expect(chip().textContent).toContain("Particle-1");
  expect(chip().textContent).toContain("Medium");
  expect(chip().querySelector(".agent-mark")?.getAttribute("data-agent")).toBe("cmux");
  await pickerHarnesses({ ...snapshot, summary: { ...snapshot.summary!, pendingEffort: "high" } }, undefined, levelled);
  expect(chip().textContent).toContain("High");
  expect(chip().textContent).not.toContain("Medium");
});

test("a new Cloud chat on an included model offers that model's own reasoning levels before it starts", async () => {
  // The offer carries the levels (no agent's catalog lists the model): the chip names the offer's default one,
  // which it only can when the picker's Reasoning column has the offer's levels to list.
  const levelled = {
    ...INCLUDED,
    offer: INCLUDED.offer.map((entry) => ({
      ...entry,
      efforts: ["none", "low", "medium", "high"],
      default_effort: "medium",
    })),
  };
  await teardown();
  chipProbe.last = null;
  root = createRoot(installDom());
  cloudInference.hear({ "cmux.cloud": { inference: levelled } });
  await act(async () => {
    root!.render(
      <ComposerPickers
        snapshot={{
          ...chat(true),
          catalog: [...CATALOG, V2],
          summary: {
            sessionId: "",
            harness: "claude",
            model: "particle-ai/particle-1",
            turnCount: 0,
            cwd: "/Users/test/p",
          },
        }}
        harnessesListed
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={() => undefined}
        showPlan
      />,
    );
  });
  const chip = dom!.window.document.querySelector(".acpmux-chips")!;
  expect(chip.textContent).toContain("Particle-1");
  expect(chip.textContent).toContain("Medium");
});

test("a started Cloud chat's picker lists the other Cloud entries around its own: Particle first, its own in its agent's place", async () => {
  const started = (model: string): AcpmuxSnapshot => ({
    ...chat(false),
    catalog: [
      ...CATALOG,
      {
        ...V2,
        models: [
          { id: "claude/opus", name: "Opus" },
          { id: "claude/particle-ai/particle-1", name: "particle-ai/particle-1" },
        ],
      },
    ],
    summary: { sessionId: "s1", harness: "cloud-v2", model, turnCount: 1, cwd: "/Users/test/p" },
  });
  const render = async (snapshot: AcpmuxSnapshot) => {
    await teardown();
    chipProbe.last = null;
    root = createRoot(installDom());
    cloudInference.hear({ "cmux.cloud": { inference: INCLUDED } });
    await act(async () => {
      root!.render(
        <ComposerPickers
          snapshot={snapshot}
          harnessesListed
          onModel={() => undefined}
          onMode={() => undefined}
          onEffort={() => undefined}
          showPlan
        />,
      );
    });
    const probe: { last: Record<string, unknown> | null } = chipProbe;
    return [...((probe.last?.pickerHarnesses as string[] | undefined) ?? [])];
  };
  // On its own Claude login: Particle leads, the chat's own entry stands where Claude Code's would.
  expect(await render(started("claude/opus"))).toEqual(["particle", "cloud-v2", "codex"]);
  // On an included model the chat's own entry is Particle's, and Claude Code is one more entry to switch to.
  expect(await render(started("claude/particle-ai/particle-1"))).toEqual(["cloud-v2", "claude", "codex"]);
});

test("local cmux lists a live offer, including a clean Mac with no launcher, but stays off peers and signed-out accounts", async () => {
  const endpoint = { id: "cmux", name: "cmux", endpoint: true as const, models: [{ id: "stale" }] };
  const local = { ...chat(false), catalog: [...CATALOG, V2, endpoint] };
  expect(await pickerHarnesses(local, undefined, INCLUDED)).toContain("cmux");
  expect(await pickerHarnesses(local, undefined, { state: "unavailable" })).not.toContain("cmux");
  const clean = { ...chat(false), catalog: [V2], summary: { sessionId: "", turnCount: 0 } };
  expect(await pickerHarnesses(clean, undefined, INCLUDED)).toContain("cmux");
  expect(await pickerHarnesses({ ...clean, catalog: [] }, undefined, INCLUDED)).toContain("cmux");
  expect(await pickerHarnesses({ ...clean, catalog: [] }, undefined, { state: "unavailable" })).not.toContain("cmux");
  const cloud = { ...clean, startsOnCloud: true as const };
  expect(await pickerHarnesses(cloud, undefined, INCLUDED)).toEqual(["particle"]);
  expect(await pickerHarnesses({ ...clean, origin: "peer" }, undefined, INCLUDED)).not.toContain("cmux");
  const prepaid = { ...INCLUDED, offer: INCLUDED.offer.map((entry) => ({ ...entry, credits_required: true })) };
  // Credit-only offers remain visible for an explicit ZDR choice, but are never selected as the default.
  expect(await pickerHarnesses(clean, undefined, prepaid)).toContain("cmux");
});

test("a peer identified only by the selected session row cannot use this Mac's included models", async () => {
  const sessionId = "attached";
  const attached: AcpmuxSnapshot = {
    ...chat(false),
    catalog: [V2],
    summary: { sessionId, harness: "claude", turnCount: 0 },
    sessions: [sessionEntry({ sessionId: "other", peer: "studio" }), sessionEntry({ sessionId, harness: "claude" })],
  };
  expect(await pickerHarnesses(attached, undefined, INCLUDED)).toContain("cmux");
  const peer = { ...attached, sessions: [sessionEntry({ sessionId, harness: "claude", peer: "studio" })] };
  expect(await pickerHarnesses(peer, undefined, INCLUDED)).not.toContain("cmux");
});

const particle = "particle-ai/particle-1";
function sharedStatus(active: boolean): InferenceTiers {
  return {
    state: "included",
    offer: [
      {
        id: "included:" + particle,
        agent: "claude",
        provider: "Particle",
        name: "Particle-1",
        model: particle,
        rank: 0,
        tier: "retained",
        inference_mode: "free",
      },
    ],
    retention: {
      available: true,
      providers: ["Particle"],
      models: [{ id: particle, name: "Particle-1" }],
      consented_at: active ? 1 : null,
      team_required: false,
      team_enabled: true,
      can_manage_team: true,
      active,
      quota: [],
      free: true,
    },
  };
}

test.each([
  "agree",
  "unmarked agree",
  "before first turn",
  "debug switching",
  "decline",
  "account changed",
  "stale reply",
  "storage failed",
  "same chat",
  "fork",
  "in place",
])("a started Cloud conversation and the Free picker action stay separate (%s)", async (action) => {
  const opened: unknown[] = [];
  const changed: unknown[] = [];
  const warnings: unknown[] = [];
  root = createRoot(installDom());
  const stop = cloudInference.followAccountChange(window);
  const { harnessSwitch } = composerSettingsSnapshot();
  setNativeHost(async (method, params) => {
    if (method === "pane.toast" && params.group === "inference") warnings.push(params.message);
    if (method === "action.run" && params.id === "palette.newCloudChat") opened.push(params.handoff);
  });
  try {
    if (action === "debug switching") setComposerSettings({ harnessSwitch: true });
    const same = action === "same chat";
    const fork = action === "fork";
    const legacy = fork || action === "in place";
    const model = legacy ? "opus" : same ? "claude/particle-ai/private" : "claude/opus";
    const snapshot: AcpmuxSnapshot = {
      ...chat(action === "in place"),
      catalog: fork
        ? [...CATALOG, { id: "cmux", name: "cmux", endpoint: true, requiresInferenceMode: true, models: [] }]
        : [
            ...CATALOG,
            {
              ...V2,
              models: [
                { id: model, name: same ? "Private" : "Opus" },
                { id: "claude/" + particle, name: "Particle-1" },
              ],
            },
          ],
      summary: {
        sessionId: "started",
        harness: legacy ? "claude" : "cloud-v2",
        model,
        turnCount: action === "before first turn" ? 0 : 2,
        ...(action === "decline" || action === "unmarked agree" ? {} : { inferenceMode: "zdr" as const }),
      },
    };
    const status = sharedStatus(false);
    if (same)
      status.offer!.push({
        id: "included:particle-ai/private",
        agent: "claude",
        provider: "Particle",
        name: "Private",
        model: "particle-ai/private",
        rank: 1,
        tier: "zdr",
        inference_mode: "zdr",
      });
    cloudInference.hear({ "cmux.cloud": { inference: status } });
    await act(async () => {
      root!.render(
        <ComposerPickers
          snapshot={snapshot}
          harnessesListed
          showPlan
          fork={fork}
          startsChat={action === "in place"}
          onModel={(id) => {
            changed.push(id);
          }}
          onHarness={(id) => {
            changed.push(id);
          }}
          onMode={() => undefined}
          onEffort={() => undefined}
        />,
      );
    });
    const click = async (element: HTMLElement | null | undefined) => {
      if (!element) throw new Error("Missing picker control: " + document.body.textContent?.slice(0, 400));
      await act(async () => {
        element.click();
      });
    };
    await click(document.querySelector(".acpmux-model-name"));
    if (!same)
      await click(
        [...document.querySelectorAll<HTMLElement>('[role="tab"]')].find((tab) =>
          (tab.getAttribute("aria-label") ?? tab.textContent)?.includes("cmux"),
        ),
      );
    await click(
      [...document.querySelectorAll<HTMLElement>('[role="option"]')].find((row) =>
        row.textContent?.includes("Particle-1"),
      ),
    );
    expect(opened).toEqual([]);
    expect(Boolean(cloudInference.consent())).toBe(!same && !legacy);
    await act(async () => {
      if (action === "decline" || same || legacy) return cloudInference.closeConsent();
      if (action === "account changed") window.dispatchEvent(new window.Event(CLOUD_TEAM_CHANGE_EVENT));
      if (action === "storage failed")
        dom!.window.Storage.prototype.setItem = () => {
          throw new Error("full");
        };
      const tiers = sharedStatus(true);
      cloudInference.hear({ "cmux.cloud": { inference: tiers } });
      if (action === "stale reply") cloudInference.hear({ "cmux.cloud": { inference: sharedStatus(false) } });
      cloudInference.closeConsent({ tiers });
    });
    expect(changed).toEqual([]);
    expect(heldFork("started")).toBeUndefined();
    expect(warnings).toHaveLength(same || legacy || action === "storage failed" ? 1 : 0);
    if (["agree", "unmarked agree", "before first turn", "debug switching"].includes(action)) {
      expect(opened).toHaveLength(1);
      expect(takeHandedCloudStart(localStorage, String(opened[0]), Date.now())).toEqual({
        agent: { harness: "claude", model: particle, inferenceMode: "free" },
      });
    } else expect(opened).toEqual([]);
  } finally {
    stop();
    setNativeHost(undefined);
    await act(async () => {
      setComposerSettings({ harnessSwitch });
      cloudInference.closeConsent();
    });
    cloudInference.clearDraftModes();
  }
});

test.each(["legacy", "missing", "cloud", "signed out", "off", "cloud off", "peer", "remote", "custom", "offline"])(
  "the cmux rail tab is independent of launch eligibility (%s)",
  async (scenario) => {
    root = createRoot(installDom());
    const cloud = scenario === "cloud" || scenario === "cloud off";
    const legacy = { ...INCLUDED, offer: INCLUDED.offer.map(({ inference_mode: _mode, ...row }) => row) };
    const local = {
      id: "cmux",
      name: "cmux",
      endpoint: true as const,
      requiresInferenceMode: scenario !== "custom",
      models: [{ id: "stale", name: "Stale discovery model" }],
    };
    const launcher = scenario === "missing" ? [] : cloud ? [V2] : [local];
    const snapshot: AcpmuxSnapshot = {
      ...chat(cloud),
      catalog: [
        ...CATALOG,
        { id: "antigravity", name: "Antigravity", models: MODELS },
        { id: "opencode", name: "OpenCode", models: MODELS },
        { id: "particle", name: "Particle-1", family: "opencode", models: [{ id: "custom" }] },
        ...launcher,
      ],
      ...(scenario === "peer" || scenario === "remote" ? { origin: scenario } : {}),
      summary: { sessionId: cloud ? "" : "running", harness: "claude", model: "opus", turnCount: cloud ? 0 : 2 },
    };
    const calls: unknown[] = [];
    const reads: string[] = [];
    setNativeHost(async (method, params) => {
      if (method === "action.run") calls.push(params.id);
    });
    try {
      setCloudMachinesForTestAccount(scenario === "signed out" ? false : undefined);
      cloudInference.hear({
        "cmux.cloud": {
          inference: scenario === "legacy" ? legacy : { state: "unavailable" },
        },
      });
      const disabled = scenario === "off" || scenario === "cloud off";
      if (disabled) setExperimentSwitches({ particleInferenceRelease: false });
      cloudInference.connect({
        ticket: async () => {
          throw new Error("No consent from a rail action");
        },
        ask: async (value) => {
          reads.push(value);
          if (scenario === "offline") throw new Error("offline");
          // A successful Cloud read from an older server still has no usable billing or privacy route.
          if (cloud && reads.length === 1) return { "cmux.cloud": { inference: legacy } };
          return { "cmux.cloud": { inference: sharedStatus(false) } };
        },
      });
      await act(async () => {
        root!.render(
          <ComposerPickers
            snapshot={snapshot}
            harnessesListed
            showPlan
            fork={!cloud}
            onModel={(id) => {
              calls.push(id);
            }}
            onHarness={(id) => {
              calls.push(id);
            }}
            onMode={() => undefined}
            onEffort={() => undefined}
          />,
        );
      });
      const click = async (node: HTMLElement | undefined | null) => {
        expect(node).toBeTruthy();
        await act(async () => {
          node!.click();
        });
      };
      await click(document.querySelector<HTMLElement>(".acpmux-model-name"));
      const managed = () =>
        [...document.querySelectorAll<HTMLElement>('[role="tab"]')].filter(
          (tab) => tab.querySelector('[data-agent="cmux"]') && tab.getAttribute("aria-label") === "cmux",
        );
      if (disabled || ["peer", "remote", "custom"].includes(scenario)) {
        expect(document.querySelector('[role="tab"][title*="cmux · Unavailable"]')).toBeNull();
        if (scenario === "custom") {
          const own = document.querySelector<HTMLElement>('[data-tab-key="cmux"]');
          await click(own);
          expect(document.body.textContent).toContain("Stale discovery model");
        } else expect(managed()).toHaveLength(0);
        return;
      }
      expect(managed()).toHaveLength(1);
      const tab = managed()[0]!;
      if (!cloud) {
        const keys = [...document.querySelectorAll<HTMLElement>("[data-tab-key]")].map((el) => el.dataset.tabKey);
        expect(keys.indexOf("cmux")).toBe(keys.indexOf("gemini") + 1);
        expect(keys.indexOf("cmux")).toBeLessThan(keys.indexOf("opencode"));
      }
      await click(tab);
      expect(document.querySelector('[role="option"]')).toBeNull();
      expect(document.body.textContent).not.toContain("Stale discovery model");
      const signIn = scenario === "signed out";
      const accessButton = () =>
        [...document.querySelectorAll<HTMLElement>('[role="button"],button')].find(
          (el) => el.textContent?.trim() === (signIn ? "Sign in to cmux" : "Refresh models"),
        );
      await click(accessButton());
      expect(calls).toEqual(signIn ? ["palette.auth.signIn"] : []);
      expect(reads).toEqual(signIn ? [] : ["status"]);
      expect(cloudInference.consent()).toBeUndefined();
      if (scenario === "offline" || cloud) {
        expect(document.body.textContent).toContain("Couldn’t refresh models");
        expect(document.querySelector('[role="option"]')).toBeNull();
      }
      if (cloud) {
        await click(accessButton());
        expect(reads).toEqual(["status", "status"]);
        expect(calls).toEqual([]);
      }
      if (scenario === "legacy" || cloud) {
        expect(managed()).toHaveLength(1);
        expect(managed()[0]!.getAttribute("aria-selected")).toBe("true");
        expect(
          [...document.querySelectorAll('[role="option"]')].some((row) => row.textContent?.includes("Particle-1")),
        ).toBe(true);
      }
    } finally {
      cloudInference.connect(undefined);
      setNativeHost(undefined);
      await teardown();
      setExperimentSwitches({});
      setCloudMachinesForTestAccount(undefined);
    }
  },
);

function captureSettingsLinks() {
  const links: string[] = [];
  document.addEventListener("click", (event) => {
    const link = (event.target as Element).closest("a");
    if (!link) return;
    event.preventDefault();
    links.push(link.href);
  });
  return links;
}

test("a held send opens this Mac build's Settings only for a current offer and never replays", () => {
  installDom();
  const links = captureSettingsLinks();
  const previous = linkScheme();
  const sent: unknown[] = [];
  const ask = () => requestModelConsent({ localWithoutBridge: true, onAgreed: (tiers) => sent.push(tiers) });
  try {
    setLinkScheme("cmux-particle-test");
    cloudInference.hear({ "cmux.cloud": { inference: { state: "unavailable" } } });
    ask();
    expect(links).toEqual([]);
    cloudInference.hear({ "cmux.cloud": { inference: sharedStatus(false) } });
    ask();
    expect(links).toEqual(["cmux-particle-test://settings/models"]);
    expect(cloudInference.consent()).toBeUndefined();
    cloudInference.hear({ "cmux.cloud": { inference: sharedStatus(true) } });
    expect(sent).toEqual([]);
  } finally {
    setLinkScheme(previous);
  }
});

test.each(["focus", "visible", "retry"])("a held Send rereads consent after Settings (%s)", async (via) => {
  installDom();
  const links = captureSettingsLinks();
  const requests: string[] = [];
  const sent: unknown[] = [];
  const ask = () => requestModelConsent({ localWithoutBridge: true, onAgreed: (tiers) => sent.push(tiers) });
  const before = Promise.withResolvers<unknown>();
  const after = Promise.withResolvers<unknown>();
  try {
    cloudInference.connect({
      ticket: async () => undefined,
      ask: async (value) => {
        requests.push(value);
        return requests.length === 1 ? before.promise : after.promise;
      },
    });
    const status = (active: boolean) => ({ "cmux.cloud": { inference: sharedStatus(active) } });
    cloudInference.hear(status(false));
    const stale = cloudInference.refresh(true);
    ask();
    expect(links).toEqual([settingsLink("models")]);
    // Settings has its own storage origin. Return without reopening the picker or writing chat storage.
    if (via === "focus") window.dispatchEvent(new window.Event("focus"));
    if (via === "visible") document.dispatchEvent(new window.Event("visibilitychange"));
    if (via === "retry") ask();
    expect(requests).toEqual(["status", "status"]);
    // A second Send racing the read stays in the composer without bouncing back to Settings.
    ask();
    expect(links).toHaveLength(1);
    after.resolve(status(true));
    await cloudInference.refresh(true);
    before.resolve(status(false));
    await stale;
    expect(cloudInference.get()?.retention?.active).toBe(true);
    expect(sent).toEqual([]);
    window.dispatchEvent(new window.Event("focus"));
    expect(requests).toHaveLength(2);
  } finally {
    before.resolve(undefined);
    after.resolve(undefined);
    cloudInference.connect(undefined);
  }
});

test.each(["draft", "started", "settings", "dialog", "member"])("local cmux gates Free (%s)", async (chatState) => {
  root = createRoot(installDom());
  const draft = chatState !== "started";
  const needsConsent = chatState !== "draft" && chatState !== "started";
  const target = { place: "local" as const, agent: "claude", model: particle };
  const changed: unknown[] = [];
  const links = captureSettingsLinks();
  const snapshot: AcpmuxSnapshot = {
    ...chat(false),
    catalog: [
      ...CATALOG,
      ...(chatState === "dialog" ? [V2] : []),
      {
        id: "cmux",
        name: "cmux",
        endpoint: true,
        requiresInferenceMode: true,
        models: [{ id: "stale", name: "Stale discovery model" }],
      },
    ],
    summary: draft
      ? { sessionId: "", harness: "claude", model: "opus", turnCount: 0 }
      : { sessionId: "local-particle", harness: "cmux", model: "stale", inferenceMode: "free", turnCount: 1 },
  };
  try {
    cloudInference.clearDraftModes();
    const status = sharedStatus(!needsConsent);
    if (chatState === "member") {
      status.retention = { ...status.retention!, team_required: true, team_enabled: false, can_manage_team: false };
    }
    cloudInference.hear({ "cmux.cloud": { inference: status } });
    await act(async () => {
      root!.render(
        <ComposerPickers
          snapshot={snapshot}
          harnessesListed
          showPlan
          onModel={(id) => changed.push(["model", id, cloudInference.draftModeFor(target)])}
          onHarness={(id, model) => changed.push(["harness", id, model, cloudInference.draftModeFor(target)])}
          onMode={() => undefined}
          onEffort={() => undefined}
        />,
      );
    });

    await act(async () => {
      document.querySelector<HTMLElement>(".acpmux-model-name")!.click();
    });
    const tab = document.querySelector<HTMLElement>('[role="tab"][aria-label="cmux"]');
    expect(tab?.querySelector('[data-agent="cmux"]')).toBeTruthy();
    await act(async () => tab!.click());
    expect(cloudInference.draftModeFor(target)).toBeUndefined();
    // An existing chat can still name its previous model on its chip, but the picker may only offer live rows.
    const rows = [...document.querySelectorAll<HTMLElement>('[role="option"]')];
    expect(rows.some((option) => option.textContent?.includes("Stale discovery model"))).toBe(false);
    const row = rows.find((option) => option.textContent?.includes("Particle-1"));
    expect(row).toBeTruthy();
    await act(async () => row!.click());

    if (needsConsent) {
      expect(links).toEqual(chatState === "settings" ? [settingsLink("models")] : []);
      expect(Boolean(cloudInference.consent())).toBe(chatState !== "settings");
      expect(cloudInference.draftModeFor(target)).toBeUndefined();
      expect(changed).toEqual([]);
      if (chatState === "settings") {
        // The compact picker stays open after a row click.
        const chip = document.querySelector<HTMLElement>(".acpmux-model-name")!;
        await act(async () => chip.click());
        // Reopen right away without a cross-page storage event. Read the new
        // status even though the pre-Settings answer is only milliseconds old.
        const requests: string[] = [];
        cloudInference.connect({
          ticket: async () => undefined,
          ask: async (value) => {
            requests.push(value);
            return { "cmux.cloud": { inference: sharedStatus(true) } };
          },
        });
        await act(async () => chip.click());
        expect(requests).toEqual(["status"]);
        expect(changed).toEqual([]);
        expect(cloudInference.draftModeFor(target)).toBeUndefined();
        await act(async () => document.querySelector<HTMLElement>('[role="tab"][aria-label="cmux"]')!.click());
        const fresh = [...document.querySelectorAll<HTMLElement>('[role="option"]')];
        await act(async () => fresh.find((option) => option.textContent?.includes("Particle-1"))!.click());
        expect(changed).toEqual([["harness", "cmux", particle, "free"]]);
        expect(links).toHaveLength(1);
        return;
      }
      // A setting changed in another page is not a second click on a model.
      await act(async () => {
        cloudInference.closeConsent();
        cloudInference.hear({ "cmux.cloud": { inference: sharedStatus(true) } });
      });
      expect(changed).toEqual([]);
      expect(cloudInference.draftModeFor(target)).toBeUndefined();
      return;
    }
    expect(links).toEqual([]);
    expect(changed).toEqual([draft ? ["harness", "cmux", particle, "free"] : ["model", particle, "free"]]);
    expect(cloudInference.draftModeFor({ ...target, place: "cloud" })).toBeUndefined();
  } finally {
    cloudInference.connect(undefined);
    cloudInference.closeConsent();
    await teardown();
    cloudInference.clearDraftModes();
  }
});

test("a clean Mac with no default can discover cmux before installing an agent", async () => {
  root = createRoot(installDom());
  setCloudMachinesForTestAccount(false);
  cloudInference.hear({ "cmux.cloud": { inference: { state: "unavailable" } } });
  try {
    await act(async () => {
      root!.render(
        <OnNewTab.Provider value={true}>
          <ComposerPickers
            snapshot={{ ...chat(false), catalog: [], summary: { sessionId: "", turnCount: 0 } }}
            harnessesListed
            showPlan
            onModel={() => undefined}
            onMode={() => undefined}
            onEffort={() => undefined}
            onAddAgent={() => undefined}
          />
        </OnNewTab.Provider>,
      );
    });
    await act(async () => {
      document.querySelector<HTMLElement>(".acpmux-model .acpmux-picker-button")!.click();
    });
    expect(document.querySelector('[role="tab"][aria-label="cmux"] [data-agent="cmux"]')).toBeTruthy();
    expect(document.body.textContent).toContain("Sign in to cmux");
    expect(document.querySelector('[role="option"]')).toBeNull();
  } finally {
    await teardown();
    setCloudMachinesForTestAccount(undefined);
  }
});
