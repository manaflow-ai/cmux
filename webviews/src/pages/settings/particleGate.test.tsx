// Particle's release gate (`particleInferenceRelease`) on every surface that lists harnesses or model connections
// (cmux issue https://github.com/manaflow-ai/cmux/issues/82812). #79237 gated included inference and the cmux
// models preset only, so a Particle endpoint the person had added (`~/.config/cmux-next/harnesses/particle.toml`:
// id `particle`, "Particle-1", OpenCode at https://api.particle.ai/v1) stayed in Settings > Models > Your
// connections on Nightly with the gate closed. Each surface below is checked with the gate closed (gone) and open
// (listed), and the inventory at the end fails for a new file that mentions Particle until it is reviewed here.
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import type { ReactNode } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import { setExperimentSwitches } from "../../experiments/switches";
import { isParticle, particleHidden } from "../../experiments/particleGate";
import { isPickerHarness } from "../../agent-session/acpmux/routerKinds";
import { readMachineHarnesses } from "../../agent-session/acpmux/machineHarnesses";
import { normalizeCatalog } from "../../agent-session/acpmux/direct/catalog";
import { parseBackends } from "../home-channels/chiefEditing";
import fixture from "../home-channels/chiefBackendList.fixture.json";
import { mockModels } from "./mockModels";
import type { HarnessRow, ModelConnection } from "./ops";

const restore = installDom();
afterAll(() => restore());
const { renderCard, renderPage, settle } = await import("./testing");
const { HarnessesCard } = await import("./components/HarnessesCard");
const { AgentHarnesses } = await import("./components/AgentHarnesses");
const { QueryClientProvider } = await import("@tanstack/react-query");
const { useStore } = await import("./context");

afterEach(() => setExperimentSwitches({}));
const gate = (open: boolean) => setExperimentSwitches({ particleInferenceRelease: open });

/// The reported row as `_acpmux/harnesses` lists it (the shared fixture's, captured from a Mac with the profile).
const reportedHarness = (fixture.answer.harnesses as unknown as Record<string, Record<string, unknown>>).particle!;

/// The reported row as Settings > Models' `_mux/connections` lists it: an endpoint named Particle-1.
const reportedConnection: ModelConnection = {
  id: "particle",
  kind: "endpoint",
  provider: "particle",
  families: ["particle"],
  label: "Particle-1",
  email: null,
  plan: null,
  signedIn: true,
  enabled: true,
  defaultFor: [],
  servesCloud: false,
};

/// An endpoint at Particle's API under the person's own name: only acpmux's mark (or the URL) says Particle.
const renamedConnection: ModelConnection = {
  ...reportedConnection,
  id: "work-models",
  provider: "work-models",
  families: ["work-models"],
  label: "Work models",
  particle: true,
};

test("Particle rows: the daemon's mark, a Particle name, or Particle's host; nothing else", () => {
  expect(isParticle(reportedHarness, "particle")).toBe(true);
  expect(isParticle(reportedConnection)).toBe(true);
  expect(isParticle(renamedConnection)).toBe(true);
  expect(isParticle({ id: "x", endpoint: { baseUrl: "https://api.particle.ai/v1" } })).toBe(true);
  expect(isParticle({ id: "particle-2" })).toBe(true);
  expect(isParticle({ id: "particles" })).toBe(false);
  expect(isParticle({ id: "x", endpoint: { baseUrl: "https://notparticle.ai/v1" } })).toBe(false);
  expect(isParticle({ id: "claude", family: "claude", provider: "anthropic" })).toBe(false);
  // The gate decides: open (or a page with no host) lists it.
  expect(particleHidden(reportedConnection)).toBe(false);
  gate(false);
  expect(particleHidden(reportedConnection)).toBe(true);
  expect(particleHidden({ id: "claude" })).toBe(false);
});

test("pickers: the composer's catalog, a machine's agents and the Chief's Harness menu drop Particle while closed", () => {
  const answer = fixture.answer;
  gate(false);
  expect(isPickerHarness(reportedHarness, "particle")).toBe(false);
  expect(isPickerHarness({ kind: "acp", particle: true }, "work")).toBe(false);
  expect(readMachineHarnesses(answer)?.ids.has("particle")).toBe(false);
  expect(normalizeCatalog(answer).find((entry) => entry.id === "particle")?.pickable).toBe(false);
  expect(parseBackends({ harnesses: answer, models: { harnesses: [] } }).map((b) => b.id)).not.toContain("particle");
  // Nothing else leaves: the Chief's menu is the fixture's, less Particle.
  expect(parseBackends({ harnesses: answer, models: { harnesses: [] } }).map((b) => b.id)).toEqual(
    fixture.chiefBackends.filter((id) => id !== "particle"),
  );
  gate(true);
  expect(isPickerHarness(reportedHarness, "particle")).toBe(true);
  expect(readMachineHarnesses(answer)?.ids.has("particle")).toBe(true);
  expect(normalizeCatalog(answer).find((entry) => entry.id === "particle")?.pickable).not.toBe(false);
  expect(parseBackends({ harnesses: answer, models: { harnesses: [] } }).map((b) => b.id)).toContain("particle");
});

const modelsText = async (connections: ModelConnection[]) => {
  const page = await renderPage({
    path: "/settings/models",
    setup: (provider) => {
      provider.models = structuredClone({
        ...mockModels.macOnly,
        personal: {
          ...mockModels.macOnly.personal,
          connections: [...mockModels.macOnly.personal.connections, ...connections],
        },
      });
    },
  });
  await settle();
  const card = page.container.querySelector<HTMLElement>('[data-card="models"]');
  const text = card?.textContent ?? "";
  page.unmount();
  return text;
};

test("Settings > Models > Your connections: the reported Particle-1 endpoint and a renamed one leave while closed", async () => {
  gate(false);
  const closed = await modelsText([reportedConnection, renamedConnection]);
  expect(closed).toContain("Claude Code");
  expect(closed).not.toContain("Particle-1");
  expect(closed).not.toContain("Work models");
  gate(true);
  const open = await modelsText([reportedConnection, renamedConnection]);
  expect(open).toContain("Particle-1");
  expect(open).toContain("Work models");
});

const particleHarnessRow = (base: HarnessRow): HarnessRow => ({ ...base, id: "particle", name: "Particle-1" });

const harnessIds = async () => {
  const page = await renderCard(<HarnessesCard />, {
    setup: (provider) => {
      const base = provider.harnesses.harnesses[0]!;
      provider.harnesses = {
        ...provider.harnesses,
        harnesses: [...provider.harnesses.harnesses, particleHarnessRow(base)],
      };
    },
  });
  await settle();
  const ids = [...page.container.querySelectorAll<HTMLElement>("[data-harness]")].map((row) => row.dataset.harness);
  page.unmount();
  return ids;
};

test("Settings > Agents > Harnesses: the Particle profile leaves while closed", async () => {
  gate(false);
  const closed = await harnessIds();
  expect(closed.length).toBeGreaterThan(0);
  expect(closed).not.toContain("particle");
  gate(true);
  expect(await harnessIds()).toContain("particle");
});

function WithQuery({ children }: { children: ReactNode }) {
  const store = useStore();
  return <QueryClientProvider client={store.queryClient}>{children}</QueryClientProvider>;
}

const agentIds = async () => {
  const page = await renderCard(
    <WithQuery>
      <AgentHarnesses focus={null} />
    </WithQuery>,
    {
      setup: (provider) => {
        const base = provider.agents.state.harnesses.find((row) => row.removable)!;
        provider.agents.state = {
          ...provider.agents.state,
          harnesses: [
            ...provider.agents.state.harnesses,
            { ...base, id: "particle", name: "Particle-1", family: "particle" },
            // A Particle endpoint under the person's own name: only acpmux's mark says Particle.
            { ...base, id: "work-models", name: "Work models", family: "opencode", particle: true },
          ],
        };
      },
    },
  );
  await settle();
  const ids = [...page.container.querySelectorAll<HTMLElement>("[data-agent-harness]")].map(
    (row) => row.dataset.agentHarness,
  );
  page.unmount();
  return ids;
};

test("Settings > Agents > Your agents: the Particle profile leaves while closed", async () => {
  gate(false);
  const closed = await agentIds();
  expect(closed.length).toBeGreaterThan(0);
  expect(closed).not.toContain("particle");
  expect(closed).not.toContain("work-models");
  gate(true);
  expect(await agentIds()).toEqual(expect.arrayContaining(["particle", "work-models"]));
});

// Every shipped file that names Particle, and how its Particle surface is gated (or why it is none). A new file
// that names Particle fails here until it reads its rows through experiments/particleGate.ts or releaseFlags.ts
// and is listed: what a person sees of Particle stays behind the one gate.
const SURFACES: Record<string, string> = {
  "experiments/releaseFlags.ts": "the gate itself",
  "experiments/particleGate.ts": "the row rule every surface reads",
  "agent-session/acpmux/routerKinds.ts": "isPickerHarness: the composer, a machine's agents, the Chief's menu",
  "pages/settings/ops.ts": "the connection's `particle` mark",
  "pages/settings/components/HarnessesCard.tsx": "Settings > Agents > Harnesses: useReleaseFlag + isParticle",
  "pages/settings/components/AgentHarnesses.tsx": "Settings > Agents > Your agents: useReleaseFlag + isParticle",
  "pages/onboarding/AgentsStep.tsx": "onboarding's agents: useReleaseFlag + isParticle",
  "agent-session/acpmux/cloudV2Inference.ts": "included offers, consent and the local cmux entry: releaseFlagOn",
  "agent-session/acpmux/cmuxPickerAccess.ts": "the cmux sign-in and refresh tab reads particleInferenceRelease",
  "agent-session/acpmux/inferenceConsent.ts": "consent copy, shown only from cloudV2Inference's gated store",
  "agent-session/acpmux/ComposerPickers.tsx": "the included entry, from cloudV2Inference's gated offers",
  "agent-session/acpmux/chipFace.ts": "a mark for a chip already gated upstream",
  "agent-session/acpmux/App.tsx":
    "the cloud inference bridge and included usage surfaces read particleInferenceRelease",
  "agent-session/acpmux/model.ts": "catalog metadata for official Particle inference routes",
  "agent-session/acpmux/inferenceBridge.ts":
    "native inference status and verification are gated by particleInferenceRelease",
  "agent-session/acpmux/newtab/screenModel.ts": "a comment on the included entry",
  "agent-session/acpmux/newtab/NewTabScreen.tsx": "a comment on the included entry",
  "agent-session/acpmux/conversation/agentSignatureModel.ts": "a past chat's signature, not an offer",
  "agent-session/acpmux/conversation/thinkingLook.ts": "animation particles, not Particle",
  "agent-session/acpmux/conversation/thinkingGlyphModel.ts": "animation particles, not Particle",
  "agent-session/acpmux/conversation/ThinkingGlyph.tsx": "animation particles, not Particle",
  "agent-session/acpmux/conversation/thinkingGlyphSamples.ts": "animation particles, not Particle",
  "agent-session/shared/harnessIcons.ts": "brand marks, drawn only for rows already gated",
  "agent-session/shared/agentBrands.generated.ts": "generated brand table",
  "pages/settings/components/ModelsCard.tsx": "Your connections and Included models: useReleaseFlag + isParticle",
  "pages/settings/components/IncludedModelsSection.tsx": "mounted only by ModelsCard while the gate is open",
  "pages/settings/components/EndpointForm.tsx": "the cmux models preset: useReleaseFlag",
  "pages/settings/components/BillingCard.tsx": "included usage: useReleaseFlag",
  "pages/settings/mockBilling.ts": "mock data",
  "pages/chief-usage/UsageBillingPage.tsx": "included usage: useReleaseFlag",
  "pages/onboarding/immersive/SplashBezelBounceStage.tsx": "animation particles, not Particle",
};
// Tests, galleries, fixtures and generated code (protocol codegen: wire types, not a surface) are no surface.
const SKIP = /(\.test\.|\.gallery\.|\.fixture\.|\.css$|\/generated\/)/;
const SCENE = /^apps\/scene\//; // the scene renderer's particle effects, not Particle

function shippedFiles(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    return statSync(path).isDirectory() ? shippedFiles(path) : /\.(ts|tsx)$/.test(name) ? [path] : [];
  });
}

test("every shipped file that names Particle is a reviewed, gated surface", () => {
  const src = join(import.meta.dir, "../..");
  const naming = shippedFiles(src)
    .map((path) => relative(src, path))
    .filter((path) => !SKIP.test(path) && !SCENE.test(path))
    .filter((path) => /particle/i.test(readFileSync(join(src, path), "utf8")));
  const unreviewed = naming.filter((path) => !(path in SURFACES));
  expect(unreviewed).toEqual([]);
  // A listed file that no longer names Particle leaves the list, so it stays the true inventory.
  expect(Object.keys(SURFACES).filter((path) => !naming.includes(path))).toEqual([]);
});
