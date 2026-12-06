// l10n-allow-file: test fixtures, not shipped UI.
// Included inference as the page knows it (cloudV2Inference.ts): the bridge's answer read asked and unasked, the
// picker's included row placed first under the backend's own name, preselected only for a person with no model
// login, and the consent, revoke and checkout asks, each on the person's press.
import { expect, test } from "bun:test";
import {
  CloudInferenceStore,
  cloudInferenceOf,
  includedFirst,
  includedNeedsConsent,
  includedNoteKey,
  includedOffer,
  includedPreselected,
  ownCloudLogin,
  withIncludedOffer,
  type InferenceBridge,
} from "./cloudV2Inference";
import type { InferenceTiers } from "./inferenceConsent";
import { cloudStartEnded, type CloudStartProgress } from "./cloudStartProgress";
import {
  cloudV2ConsentAgreed,
  cloudV2ConsentCard,
  cloudV2ConsentDeclined,
  cloudV2RefusedCard,
  cloudV2TurnRefusal,
} from "./cloudV2StartRefused";
import { CLOUD_V2_HARNESS } from "./cloudV2";

const retention = (over: Partial<NonNullable<InferenceTiers["retention"]>> = {}) => ({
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
});
const tiers = (tier: "zdr" | "retained", over: Partial<InferenceTiers> = {}): InferenceTiers => ({
  state: "included",
  tier,
  default: { agent: "claude", model: "particle-ai/particle-1", tier, consent_needed: tier === "retained" },
  offer: [
    { id: "included:other", agent: "claude", model: "other/model", name: "Other", provider: "Other", tier, rank: 2 },
    {
      id: "included:particle-ai/particle-1",
      agent: "claude",
      model: "particle-ai/particle-1",
      name: "Particle-1",
      provider: "Particle",
      tier,
      rank: 1,
      preselect: "no_login",
    },
  ],
  retention: retention(),
  ...over,
});
const answer = (inference: unknown) => ({ _meta: { "cmux.cloud": { inference } } });

test("the status is read from an asked answer, a bare _meta, and beside the machine list; anything else is none", () => {
  expect(cloudInferenceOf(answer(tiers("zdr")))?.state).toBe("included");
  expect(cloudInferenceOf({ "cmux.cloud": { inference: tiers("zdr") } })?.tier).toBe("zdr");
  expect(cloudInferenceOf({ "cmux.cloud": { machines: { inference: tiers("retained") } } })?.tier).toBe("retained");
  expect(cloudInferenceOf({ "cmux.cloud": { machines: [] } })).toBeUndefined();
  expect(cloudInferenceOf(undefined)).toBeUndefined();
  expect(cloudInferenceOf({ _meta: { "cmux.cloud": { inference: { tier: "zdr" } } } })).toBeUndefined();
});

test("the offer is the backend's lowest rank, under its name; no offer or an unavailable backend lists nothing", () => {
  expect(includedOffer(tiers("zdr"))).toEqual({
    id: "included:particle-ai/particle-1",
    agent: "claude",
    model: "particle-ai/particle-1",
    name: "Particle-1",
    provider: "Particle",
    tier: "zdr",
    preselect: true,
  });
  expect(includedOffer({ state: "unavailable" })).toBeUndefined();
  expect(includedOffer(tiers("zdr", { offer: [] }))).toBeUndefined();
  // An offer that names no agent or model cannot be picked: it is not listed.
  expect(
    includedOffer(tiers("zdr", { offer: [{ id: "x", name: "X", provider: "P", tier: "zdr", rank: 0 }] })),
  ).toBeUndefined();
  expect(includedNoteKey("zdr")).toBe("cloudIncluded.noteZdr");
  expect(includedNoteKey("retained")).toBe("cloudIncluded.noteShared");
});

test("the picker lists the included model first, in its agent's entry, and never the bridge", () => {
  const entries = [
    { id: "codex", name: "Codex", models: [{ id: "gpt-5", name: "GPT-5" }], top: ["gpt-5"] },
    { id: "claude", name: "Claude Code", models: [{ id: "opus", name: "Opus" }], top: ["opus"] },
  ];
  const offer = includedOffer(tiers("zdr"))!;
  const listed = withIncludedOffer(entries, offer, "Included with your plan · zero data retention");
  expect(listed.map((entry) => entry.id)).toEqual(["claude", "codex"]);
  expect(listed[0]!.models[0] as unknown).toEqual({
    id: "particle-ai/particle-1",
    name: "Particle-1",
    shortName: "Particle-1",
    included: "Included with your plan · zero data retention",
  });
  expect(listed[0]!.models.map((model) => model.id)).toEqual(["particle-ai/particle-1", "opus"]);
  expect(listed[0]!.top).toEqual(["particle-ai/particle-1", "opus"]);
  // The entry is the agent's: its name is "Claude Code", no entry is the bridge harness or named for it.
  expect(listed.some((entry) => entry.id === CLOUD_V2_HARNESS || /cloud v2/i.test(entry.name))).toBe(false);
  // The person's own models stay, in their order; This Mac's list is not this function's (no offer: unchanged).
  expect(withIncludedOffer(entries, undefined, "")).toEqual(entries);
  // An agent the picker does not list: nothing is made up.
  expect(withIncludedOffer([entries[0]!], offer, "note")).toEqual([entries[0]!]);
  // Listed twice, the model is one row.
  const twice = withIncludedOffer(listed, offer, "note");
  expect(twice[0]!.models.filter((model) => model.id === offer.model)).toHaveLength(1);
});

test("the included model is preselected only for a person with no model login and no pick of their own", () => {
  const offer = includedOffer(tiers("zdr"))!;
  expect(includedPreselected(offer, false, undefined)).toBe(true);
  expect(includedPreselected(offer, true, undefined)).toBe(false);
  // Not known yet: never a guess in either direction.
  expect(includedPreselected(offer, undefined, undefined)).toBe(false);
  expect(includedPreselected(offer, false, { harness: "codex" })).toBe(false);
  expect(includedPreselected({ ...offer, preselect: false }, false, undefined)).toBe(false);
  expect(includedPreselected(undefined, false, undefined)).toBe(false);
  expect(ownCloudLogin({ families: { claude: false, codex: false } })).toBe(false);
  expect(ownCloudLogin({ families: { claude: false, codex: true } })).toBe(true);
  expect(ownCloudLogin({ families: {} })).toBeUndefined();
  expect(ownCloudLogin(null)).toBeUndefined();
});

test("only a shared-data model the person has not agreed to asks before it is used", () => {
  const shared = tiers("retained");
  expect(includedNeedsConsent(shared, includedOffer(shared))).toBe(true);
  const agreed = tiers("retained", { retention: retention({ active: true, consented_at: 1 }) });
  expect(includedNeedsConsent(agreed, includedOffer(agreed))).toBe(false);
  const zdr = tiers("zdr");
  expect(includedNeedsConsent(zdr, includedOffer(zdr))).toBe(false);
});

function fakeBridge(reply: (value: string) => unknown) {
  const asked: { value: string; pressed?: string }[] = [];
  const tickets: string[] = [];
  const bridge: InferenceBridge = {
    ask: async (value, pressed) => {
      asked.push({ value, ...(pressed ? { pressed } : {}) });
      const said = reply(value);
      if (said instanceof Error) throw said;
      return said;
    },
    ticket: async (value) => {
      tickets.push(value);
      return `t:${value}`;
    },
  };
  return { bridge, asked, tickets };
}

test("the consent ask reads the status first and shows the sheet only when there is something to agree to", async () => {
  const store = new CloudInferenceStore();
  // No bridge and nothing known: nothing can be shown.
  expect(await store.askConsent()).toBe("unknown");
  const shared = fakeBridge(() => answer(tiers("retained")));
  store.connect(shared.bridge);
  expect(await store.askConsent()).toBe("shown");
  expect(shared.asked).toEqual([{ value: "status" }]);
  expect(store.consent()?.tiers.tier).toBe("retained");
  let closed = 0;
  store.closeConsent();
  expect(store.consent()).toBeUndefined();
  // Agreed elsewhere: nothing is asked again and the caller goes on.
  const agreed = new CloudInferenceStore();
  agreed.connect(fakeBridge(() => answer(tiers("retained", { retention: retention({ active: true }) }))).bridge);
  let went = 0;
  expect(await agreed.askConsent({ onAgreed: () => went++, onClosed: () => closed++ })).toBe("agreed");
  expect([went, closed, agreed.consent()]).toEqual([1, 0, undefined]);
  // Not offered on this account.
  const none = new CloudInferenceStore();
  none.connect(fakeBridge(() => answer({ state: "unavailable", reason: "not_configured" })).bridge);
  expect(await none.askConsent()).toBe("unavailable");
  // A refused read (no press) keeps what the store last heard.
  const kept = new CloudInferenceStore();
  kept.hear({ "cmux.cloud": { inference: tiers("retained") } });
  kept.connect(fakeBridge(() => new Error("gesture required")).bridge);
  expect(await kept.askConsent()).toBe("shown");
});

test("the sheet's port records the agreement with the press's ticket, and the store keeps the new status", async () => {
  const store = new CloudInferenceStore();
  const on = tiers("retained", { retention: retention({ active: true, consented_at: 5 }) });
  const { bridge, asked, tickets } = fakeBridge((value) => answer(value === "agree" ? on : tiers("retained")));
  store.connect(bridge);
  const port = store.port();
  const ticket = await port.ticket("cloud_inference", "agree");
  expect(ticket).toBe("t:agree");
  const said = await port.set("cloud_inference", "agree", { ticket: ticket! });
  expect(asked).toEqual([{ value: "agree", pressed: "t:agree" }]);
  expect(tickets).toEqual(["agree"]);
  expect(said?.inference?.retention?.active).toBe(true);
  expect(store.get()?.retention?.active).toBe(true);
});

test("revoke and the team switch each take their ticket and ask once", async () => {
  const store = new CloudInferenceStore();
  const { bridge, asked } = fakeBridge(() => answer(tiers("zdr")));
  store.connect(bridge);
  expect((await store.revoke())?.tier).toBe("zdr");
  await store.team(true);
  await store.team(false);
  expect(asked).toEqual([
    { value: "revoke", pressed: "t:revoke" },
    { value: "team:on", pressed: "t:team:on" },
    { value: "team:off", pressed: "t:team:off" },
  ]);
});

test("a checkout is a page over TLS the bridge names; anything else is not available here", async () => {
  const store = new CloudInferenceStore();
  store.connect(
    fakeBridge(() => ({ _meta: { "cmux.cloud": { checkout: { url: "https://pay.example/c/1" } } } })).bridge,
  );
  expect(await store.checkout("inference")).toBe("https://pay.example/c/1");
  for (const said of [
    new Error("cloud_inference takes status, agree, revoke"),
    { _meta: { "cmux.cloud": { checkout: { url: "http://pay.example" } } } },
    { _meta: { "cmux.cloud": { checkout: { url: "javascript:alert(1)" } } } },
    { _meta: { "cmux.cloud": {} } },
  ]) {
    const refused = new CloudInferenceStore();
    refused.connect(fakeBridge(() => said).bridge);
    await expect(refused.checkout("inference")).rejects.toThrow();
  }
});

const begun: CloudStartProgress = { key: "k", task: "fix the build", state: "starting", folder: "paint" };
const consentCard = () =>
  cloudStartEnded(begun, "k", {
    ok: false,
    code: "cloud_inference_consent_needed",
    message: "Agree to shared-data mode first.",
    details: { reason: "consent" },
  })!;

test("a start that waits for consent is its own card: agreed it offers Retry, declined it is Set up Cloud", () => {
  const card = consentCard();
  expect(cloudV2ConsentCard(card)).toBe(true);
  expect(card.cloudSetup).toBeUndefined();
  const agreed = cloudV2ConsentAgreed(card, "s1")!;
  expect(cloudV2RefusedCard(agreed)).toBe(true);
  expect(agreed.task).toBe("fix the build");
  expect(agreed.code).toBe("cloud_start_failed");
  expect(agreed.cloudSetup).toBeUndefined();
  const declined = cloudV2ConsentDeclined(card, "s1")!;
  expect(declined.code).toBe("cloud_setup_required");
  expect(declined.cloudSetup?.family).toBe("claude");
  expect(declined.task).toBe("fix the build");
  // Any other card is left alone.
  const other = cloudStartEnded(begun, "k", { ok: false, code: "cloud_start_failed" })!;
  expect(cloudV2ConsentAgreed(other, "s1")).toBe(other);
  expect(cloudV2ConsentDeclined(other, "s1")).toBe(other);
});

test("a later turn that waits for consent says so on its line", () => {
  const summary = {
    harness: CLOUD_V2_HARNESS,
    cloudV2: { refusal: { code: "cloud_inference_consent_needed", message: "Agree first." } },
  };
  expect(cloudV2TurnRefusal("s1", summary, 2, false)).toMatchObject({ consent: true, setUp: false });
  expect(
    cloudV2TurnRefusal("s1", { ...summary, cloudV2: { refusal: { code: "cloud_setup_required" } } }, 2, false)?.consent,
  ).toBeUndefined();
});

test("the included row leads the picker's rows whichever section the order put it in", () => {
  const a: { id: string; included?: string } = { id: "opus" };
  const b: { id: string; included?: string } = { id: "sonnet" };
  const p = { id: "particle-ai/particle-1", included: "Included with your plan · shared-data" };
  expect(includedFirst([a, b], [p])).toEqual({ shown: [p, a, b], more: [] });
  expect(includedFirst([a, p, b], [])).toEqual({ shown: [p, a, b], more: [] });
  expect(includedFirst([a], [b])).toEqual({ shown: [a], more: [b] });
});

test("a status ask that keeps failing is not repeated by itself; a button's ask always goes", async () => {
  const store = new CloudInferenceStore();
  const { bridge, asked } = fakeBridge(() => new Error("unknown option"));
  store.connect(bridge);
  await store.refresh();
  await store.refresh();
  await store.refresh();
  expect(asked).toHaveLength(2);
  expect(await store.askConsent()).toBe("unknown");
  expect(asked).toHaveLength(3);
});
