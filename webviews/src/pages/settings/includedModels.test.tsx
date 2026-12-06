// Settings > Cloud > Included models (components/IncludedModelsSection.tsx): drawn only from the backend's answer
// (`cmux.settings.cloud.inference.get`), hidden where the host has none; the model under the backend's own name
// with its tier; "N× more, free" from `retained_multiplier`; the switch turns shared-data mode on only through the
// consent sheet and off at once; a team member whose admin has not allowed it sees why, an admin sees the team's
// switch.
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
    retained_multiplier: 5,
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
const sheet = (id: string) => document.querySelector<HTMLButtonElement>(`[data-testid="${id}"]`);

test("a host with no Included models part, or a backend that offers none, draws nothing", async () => {
  expect(section(await render(null))).toBeNull();
  page!.unmount();
  expect(section(await render({ state: "unavailable" }))).toBeNull();
});

test("the model is listed under the backend's name with its tier, and the multiple is the backend's number", async () => {
  const rendered = await render(status());
  const element = section(rendered)!;
  expect(element.querySelector("h3")?.textContent).toBe("Included models");
  expect(element.querySelector("[data-included-model]")?.textContent).toBe("Particle-1Zero data retention");
  expect(element.querySelector("[data-included-more]")?.textContent).toBe("5× more, free");
  expect(element.querySelector("[data-included-shared]")?.getAttribute("data-included-shared")).toBe("off");
  expect(element.querySelector("[data-included-team]")).toBeNull();
  page!.unmount();
  // No multiple from the backend: none is said.
  const plain = await render(status({ retained_multiplier: null }));
  expect(section(plain)!.querySelector("[data-included-more]")).toBeNull();
});

test("turning the switch on opens the consent sheet; only Agree records it, Not now changes nothing", async () => {
  const rendered = await render(status());
  const toggle = () => section(rendered)!.querySelector<HTMLElement>('[data-included-action="shared"]')!;
  await click(toggle());
  expect(sheet("inference-consent-agree")).not.toBeNull();
  expect(sets(rendered)).toEqual([]);
  await click(sheet("inference-consent-not-now")!);
  await settle();
  expect(sets(rendered)).toEqual([]);
  expect(section(rendered)!.querySelector("[data-included-shared]")?.getAttribute("data-included-shared")).toBe("off");
  await click(toggle());
  await click(sheet("inference-consent-agree")!);
  await settle();
  expect(sets(rendered)).toEqual(["agree"]);
  expect(sheet("inference-consent-agree")).toBeNull();
  expect(section(rendered)!.querySelector("[data-included-shared]")?.getAttribute("data-included-shared")).toBe("on");
});

test("turning it off revokes at once, with no sheet", async () => {
  const rendered = await render(status({ active: true, consented_at: 1 }));
  await click(section(rendered)!.querySelector('[data-included-action="shared"]')!);
  await settle();
  expect(sheet("inference-consent-agree")).toBeNull();
  expect(sets(rendered)).toEqual(["revoke"]);
  expect(section(rendered)!.querySelector("[data-included-shared]")?.getAttribute("data-included-shared")).toBe("off");
});

test("a team member whose admin has not enabled it sees why and cannot switch", async () => {
  const rendered = await render(status({ team_required: true, team_enabled: false, can_manage_team: false }));
  const element = section(rendered)!;
  expect(element.querySelector("[data-included-shared-note]")?.textContent).toBe(
    "Your team admin has not enabled this.",
  );
  const toggle = element.querySelector<HTMLButtonElement>('[data-included-action="shared"]')!;
  expect(
    toggle.disabled || toggle.getAttribute("aria-disabled") === "true" || toggle.hasAttribute("data-disabled"),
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
  await click(section(rendered)!.querySelector('[data-included-action="shared"]')!);
  await settle();
  expect(section(rendered)!.querySelector("[data-included-failed]")).not.toBeNull();
  expect(section(rendered)!.querySelector("[data-included-shared]")?.getAttribute("data-included-shared")).toBe("on");
});
