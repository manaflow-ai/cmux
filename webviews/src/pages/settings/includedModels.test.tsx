// Settings > Models > Included models (components/IncludedModelsSection.tsx): drawn only from the backend's answer
// (`cmux.settings.cloud.inference.get`), hidden where the host has none; the model under the backend's own name
// with its tier; a "Zero data retention" switch, on by default, that turns off only through the warning sheet (with
// no multiplier copy) and back on at once; a team member whose admin has not allowed
// sharing sees why, an admin sees the team's switch.
import { afterAll, afterEach, expect, test } from "bun:test";
import type { InferenceTiers } from "../../agent-session/acpmux/inferenceConsent";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderCard, click, settle } = await import("./testing");
const { IncludedModelsSection } = await import("./components/IncludedModelsSection");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const status = (over: Partial<NonNullable<InferenceTiers["retention"]>> = {}): InferenceTiers => ({
  state: "included",
  tier: over.active ? "retained" : "zdr",
  default: { agent: "claude", model: "particle-ai/particle-1", tier: "zdr", consent_needed: false },
  offer: [
    {
      id: "included:particle-ai/particle-1",
      agent: "claude",
      model: "particle-ai/particle-1",
      name: "Particle-1",
      provider: "Particle",
      tier: over.active ? "retained" : "zdr",
      rank: 1,
      preselect: "no_login",
    },
  ],
  retention: {
    available: true,
    providers: ["Particle"],
    models: [{ id: "particle-ai/particle-1", name: "Particle-1" }],
    consented_at: null,
    team_required: false,
    team_enabled: false,
    can_manage_team: false,
    active: false,
    quota: [],
    retained_multiplier: 7.5,
    ...over,
  },
});
const render = async (inference: InferenceTiers | null) => {
  page = await renderCard(<IncludedModelsSection />, { setup: (provider) => void (provider.inference = inference) });
  return page;
};
const section = (rendered: Rendered) => rendered.container.querySelector<HTMLElement>('[data-card="cloudIncluded"]');
const sets = (rendered: Rendered) =>
  rendered.provider.log
    .filter((call) => call.op === "cmux.settings.cloud.inference.set")
    .map((call) => (call.params as { change: string }).change);
const zdr = (rendered: Rendered) => section(rendered)!.querySelector<HTMLElement>("[data-included-zdr]")!;
const toggle = (rendered: Rendered) => section(rendered)!.querySelector<HTMLElement>('[data-included-action="zdr"]')!;
const sheet = (id: string) => document.querySelector<HTMLButtonElement>(`[data-testid="${id}"]`);

test("a host with no Included models part, or a backend that offers none, draws nothing", async () => {
  expect(section(await render(null))).toBeNull();
  page!.unmount();
  expect(section(await render({ state: "unavailable" }))).toBeNull();
});

test("included models collapse to one provider row (Particle) with the cmux logo, and Zero data retention is on by default", async () => {
  const rendered = await render({
    ...status(),
    offer: [
      {
        id: "included:particle-ai/particle-1",
        agent: "claude",
        model: "particle-ai/particle-1",
        name: "Particle-1 (Lil Cmux)",
        provider: "Particle",
        tier: "zdr",
        rank: 0,
        preselect: "no_login",
      },
      {
        id: "included:deepseek-ai/deepseek-v41-flash-1017",
        agent: "claude",
        model: "deepseek-ai/deepseek-v41-flash-1017",
        name: "DeepSeek V4.1 Flash",
        provider: "Particle",
        tier: "zdr",
        rank: 1,
      },
      {
        id: "included:moonshotai/kimi-k3.1-pro",
        agent: "claude",
        model: "moonshotai/kimi-k3.1-pro",
        name: "Kimi K3.1 Pro",
        provider: "Particle",
        tier: "zdr",
        rank: 2,
      },
      {
        id: "included:particle-ai/glm-5.3-flash",
        agent: "claude",
        model: "particle-ai/glm-5.3-flash",
        name: "GLM 5.3 Flash (Particle)",
        provider: "Particle",
        tier: "zdr",
        rank: 3,
      },
    ],
  });
  const element = section(rendered)!;
  expect(element.querySelector("h3")?.textContent).toBe("Included models");
  const rows = element.querySelectorAll("[data-included-model]");
  expect(rows).toHaveLength(1);
  expect(rows[0]?.textContent).toBe("ParticleZero data retention");
  expect(rows[0]?.textContent).not.toContain("Particle-1");
  expect(rows[0]?.textContent).not.toContain("Lil Cmux");
  const mark = element.querySelector("[data-included-model] .models-provider-mark svg");
  expect(mark).not.toBeNull();
  expect(mark?.getAttribute("data-agent")).toBe("cmux");
  expect(zdr(rendered).getAttribute("data-included-zdr")).toBe("on");
  expect(toggle(rendered).getAttribute("aria-checked")).toBe("true");
  // Even when a backend sends a legacy retained_multiplier, no multiplier copy is shown.
  expect(element.querySelector("[data-included-zdr-note]")?.textContent).not.toContain("more included usage");
  expect(element.querySelector("[data-included-zdr-note]")?.textContent).not.toMatch(/\d/);
  expect(element.querySelector("[data-included-team]")).toBeNull();
  page!.unmount();
  // No multiple from the backend: none is said.
  const plain = await render(status({ retained_multiplier: null }));
  expect(section(plain)!.querySelector("[data-included-zdr-note]")?.textContent).not.toMatch(/\d/);
});

test("free for everyone signed in: the help and the switch say shared-data mode is free and zero data retention is paid", async () => {
  // cmux issue https://github.com/manaflow-ai/cmux/issues/74496: the backend's `free`, with no multiple.
  const rendered = await render(status({ free: true, retained_multiplier: null }));
  const element = section(rendered)!;
  expect(element.textContent).toContain("Free in shared-data mode for everyone signed in.");
  const note = element.querySelector("[data-included-zdr-note]")?.textContent ?? "";
  expect(note).toContain("usage comes from your plan or credits");
  expect(note).toContain("Turn this off to use Particle free.");
  expect(note).not.toContain("more included usage");
});

test("turning it off warns first: only 'Turn off and share data' changes it, 'Keep zero data retention' does not", async () => {
  const rendered = await render(status({ estimated_prompts: { zdr: 80, retained: 600 } }));
  await click(toggle(rendered));
  const confirm = sheet("inference-consent-agree")!;
  expect(confirm.textContent).toContain("Turn off and share data");
  expect(sheet("inference-consent-not-now")!.textContent).toContain("Keep zero data retention");
  const words = document.querySelector('[data-testid="inference-consent-points"]')!.textContent!;
  // With whom, what, what for: no multiplier bullet is shown, and the two quotas stay side by side.
  expect(document.body.textContent).toContain("Particle may retain and use your prompts and outputs.");
  expect(words).not.toContain("more included usage");
  expect(words).not.toContain("7.5×");
  expect(words).toContain("about 80 agent prompts a month with zero data retention, about 600 with data sharing");
  expect(sets(rendered)).toEqual([]);
  await click(sheet("inference-consent-not-now")!);
  await settle();
  expect(sets(rendered)).toEqual([]);
  expect(zdr(rendered).getAttribute("data-included-zdr")).toBe("on");
  await click(toggle(rendered));
  await click(sheet("inference-consent-agree")!);
  await settle();
  expect(sets(rendered)).toEqual(["agree"]);
  expect(sheet("inference-consent-agree")).toBeNull();
  expect(zdr(rendered).getAttribute("data-included-zdr")).toBe("off");
  expect(section(rendered)!.querySelector("[data-included-zdr-note]")?.textContent).toContain("Particle may retain");
});

test("turning it back on is immediate, with no sheet", async () => {
  const rendered = await render(status({ active: true, consented_at: 1 }));
  expect(toggle(rendered).getAttribute("aria-checked")).toBe("false");
  await click(toggle(rendered));
  await settle();
  expect(sheet("inference-consent-agree")).toBeNull();
  expect(sets(rendered)).toEqual(["revoke"]);
  expect(zdr(rendered).getAttribute("data-included-zdr")).toBe("on");
});

test("a team member whose admin has not enabled sharing keeps zero data retention and sees why", async () => {
  const rendered = await render(status({ team_required: true, team_enabled: false, can_manage_team: false }));
  const element = section(rendered)!;
  expect(element.querySelector("[data-included-zdr-note]")?.textContent).toBe("Your team admin has not enabled this.");
  const control = toggle(rendered) as HTMLButtonElement;
  expect(control.getAttribute("aria-checked")).toBe("true");
  expect(
    control.disabled || control.getAttribute("aria-disabled") === "true" || control.hasAttribute("data-disabled"),
  ).toBe(true);
  expect(element.querySelector("[data-included-team]")).toBeNull();
});

test("a team admin has the team's switch, and it sets the team's mode", async () => {
  const rendered = await render(status({ team_required: true, team_enabled: false, can_manage_team: true }));
  const team = () => section(rendered)!.querySelector<HTMLElement>("[data-included-team]")!;
  expect(team().getAttribute("data-included-team")).toBe("off");
  await click(team().querySelector('[data-included-action="team"]')!);
  await settle();
  expect(sets(rendered)).toEqual(["team:on"]);
  expect(team().getAttribute("data-included-team")).toBe("on");
  await click(team().querySelector('[data-included-action="team"]')!);
  await settle();
  expect(sets(rendered)).toEqual(["team:on", "team:off"]);
});

test("a change the backend refuses says so and leaves the switch as it was", async () => {
  const rendered = await render(status({ active: true, consented_at: 1 }));
  rendered.provider.inferenceRefuses = true;
  await click(toggle(rendered));
  await settle();
  expect(section(rendered)!.querySelector("[data-included-failed]")).not.toBeNull();
  expect(zdr(rendered).getAttribute("data-included-zdr")).toBe("off");
});

test("the section is on the Models page, under Your connections and above Policy, and not on Cloud's", async () => {
  const { renderPage } = await import("./testing");
  const setup = (provider: Rendered["provider"]) => void (provider.inference = status());
  page = await renderPage({ path: "/settings/models", setup });
  await settle();
  const here = section(page);
  expect(here).not.toBeNull();
  const connections = page.container.querySelector<HTMLElement>('[data-models-section="personal"]');
  expect(connections).not.toBeNull();
  expect(connections!.compareDocumentPosition(here!) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  const policy = page.container.querySelector<HTMLElement>('[data-models-section="policy"]');
  expect(policy).not.toBeNull();
  expect(here!.compareDocumentPosition(policy!) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  page.unmount();
  page = await renderPage({ path: "/settings/cloud", setup });
  await settle();
  expect(section(page)).toBeNull();
});

test("Included models loads Settings' paneStrings table and renders no raw keys", async () => {
  const { readFileSync } = await import("node:fs");
  expect(readFileSync(new URL("./components/IncludedModelsSection.tsx", import.meta.url), "utf8")).toContain(
    'import "../paneStrings"',
  );
  const subset = JSON.parse(readFileSync(new URL("./generated/pane-strings.json", import.meta.url), "utf8"));
  const before = globalThis.__cmuxPaneStrings;
  globalThis.__cmuxPaneStrings = subset;
  try {
    const rendered = await render(status({ team_required: true, team_enabled: true, can_manage_team: true }));
    const element = section(rendered)!;
    expect(element.textContent).toContain("Included models");
    expect(element.textContent).toContain("Zero data retention");
    expect(element.textContent).toContain("Allow shared-data mode for your team");
    expect(element.textContent).not.toContain("cloudIncluded.");
    expect(element.textContent).not.toContain("inferenceConsent.");
  } finally {
    globalThis.__cmuxPaneStrings = before;
  }
});

test("switching the active team refetches Included models for the newly selected team", async () => {
  const { act } = await import("react");
  const rendered = await render({ state: "unavailable" });
  expect(section(rendered)).toBeNull();
  const nextTeam = rendered.provider.accounts.teams!.options.find((option) => !option.active)!;
  rendered.provider.inference = status();
  await act(async () => {
    await rendered.store.runAccounts({ action: "selectTeam", team: nextTeam.id });
  });
  await settle();
  expect(section(rendered)).not.toBeNull();
  expect(
    rendered.provider.log.filter((call) => call.op === "cmux.settings.cloud.inference.get").length,
  ).toBeGreaterThanOrEqual(2);
});

test("free plan 5-prompt ZDR trial shows remaining prompts, exhausted state, and Pay for ZDR button", async () => {
  const trialActive: InferenceTiers = {
    ...status({ free: true, retained_multiplier: null }),
    included: { plan: "free", zdr_trial: { limit: 5, used: 2, remaining: 3 } },
    zdr_trial: { limit: 5, used: 2, remaining: 3 },
  };
  const activePage = await render(trialActive);
  const activeEl = section(activePage)!;
  expect(activeEl.querySelector("[data-included-zdr-note]")?.textContent).toContain("3 of 5 free ZDR prompts left.");
  expect(activeEl.querySelector('[data-included-action="pay-zdr"]')?.textContent).toBe("Pay for ZDR");
  activePage.unmount();

  const trialEnded: InferenceTiers = {
    ...status({ free: true, retained_multiplier: null }),
    included: { plan: "free", zdr_trial: { limit: 5, used: 5, remaining: 0 } },
    zdr_trial: { limit: 5, used: 5, remaining: 0 },
  };
  const endedPage = await render(trialEnded);
  const endedEl = section(endedPage)!;
  expect(endedEl.querySelector("[data-included-zdr-note]")?.textContent).toContain("All 5 free ZDR prompts used.");
  expect(endedEl.querySelector('[data-included-action="pay-zdr"]')?.textContent).toBe("Pay for ZDR");
  endedPage.unmount();

  // Paid plan with retention.free = true does not show free ZDR trial note or Pay for ZDR button.
  const paid: InferenceTiers = {
    ...status({ free: true, retained_multiplier: null }),
    included: { plan: "next_pro" },
  };
  const paidPage = await render(paid);
  expect(section(paidPage)!.querySelector('[data-included-action="pay-zdr"]')).toBeNull();
});
