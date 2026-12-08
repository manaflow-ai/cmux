// l10n-allow-file: test fixtures, not shipped UI.
// Included inference as the page knows it (cloudV2Inference.ts): the bridge's answer read asked and unasked, the
// picker's included row placed first under the backend's own name, a new Cloud chat's default for everyone, and the consent, revoke and checkout asks, each on the person's press.
import { expect, test } from "bun:test";
import {
  CloudInferenceStore,
  cloudInferenceOf,
  includedFirst,
  includedNeedsConsent,
  includedNoteFor,
  includedNoteKey,
  includedEntryId,
  includedEntryOf,
  includedOffer,
  includedOfferFor,
  includedOffers,
  includedPick,
  includedRowName,
  withIncludedEntries,
  type InferenceBridge,
  includedAsk,
  includedIsDefault,
} from "./cloudV2Inference";
import { translate } from "./i18n";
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

const four = (over: Partial<Record<string, "zdr" | "retained">> = {}) =>
  tiers("zdr", {
    offer: [
      ["particle-ai/particle-1", "Particle-1"],
      ["deepseek-ai/deepseek-v41-flash-1017", "DeepSeek V4.1 Flash"],
      ["moonshotai/kimi-k3.1-pro", "Kimi K3.1 Pro"],
      ["particle-ai/glm-5.3-flash", "GLM 5.3 Flash (Particle)"],
    ].map(([model, name], rank) => ({
      id: `included:${model}`,
      agent: "claude",
      model: model!,
      name: name!,
      provider: "Particle",
      tier: over[model!] ?? ("zdr" as const),
      rank,
      ...(rank === 0 ? { preselect: "no_login" } : {}),
      // The backend lists the first model's reasoning levels; the rest list none (an earlier backend).
      ...(rank === 0 ? { efforts: ["none", "low", "medium", "high"], default_effort: "medium" } : {}),
    })),
  });
const note = (tier: "zdr" | "retained") =>
  tier === "zdr" ? "Included · zero data retention" : "Included · shared-data";

test("the picker lists the included models under their provider's own entry, first, and never inside the agent's", () => {
  const entries = [
    { id: "codex", name: "Codex", models: [{ id: "gpt-5", name: "GPT-5" }], top: ["gpt-5"] },
    {
      id: "claude",
      name: "Claude Code",
      // A machine that reports an included model as one of Claude Code's: it is still not listed there.
      models: [
        { id: "particle-ai/particle-1", name: "particle-ai/particle-1" },
        { id: "opus", name: "Opus" },
      ],
      top: ["particle-ai/particle-1", "opus"],
    },
  ];
  const offers = includedOffers(four({ "moonshotai/kimi-k3.1-pro": "retained" }));
  expect(offers.map((offer) => offer.preselect)).toEqual([true, false, false, false]);
  const listed = withIncludedEntries(entries, offers, note);
  // Particle leads the rail (the picker draws its entries in this order, under the star), ahead of Claude.
  expect(listed.map((entry) => entry.id)).toEqual(["particle", "codex", "claude"]);
  expect(listed[0] as unknown).toEqual({
    id: "particle",
    name: "cmux",
    // The provider's brand under an id no harness can have (shared/harnessIcons.ts providerMarkId).
    mark: "provider:cmux",
    pickable: true,
    models: [
      // The row carries the offer's reasoning levels and default: the picker's Reasoning column lists them, since the
      // agent that runs the model offers none for it. A model the backend lists no levels for has none.
      {
        id: "particle-ai/particle-1",
        name: "Particle-1",
        shortName: "Particle-1",
        included: note("zdr"),
        efforts: ["none", "low", "medium", "high"],
        defaultEffort: "medium",
      },
      {
        id: "deepseek-ai/deepseek-v41-flash-1017",
        name: "DeepSeek V4.1 Flash",
        shortName: "DeepSeek V4.1 Flash",
        included: note("zdr"),
      },
      // Each row's note is its own tier's.
      { id: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro", shortName: "Kimi K3.1 Pro", included: note("retained") },
      // Inside Particle's entry the name does not say Particle again.
      { id: "particle-ai/glm-5.3-flash", name: "GLM 5.3 Flash", shortName: "GLM 5.3 Flash", included: note("zdr") },
    ],
  });
  // Claude Code lists only its own models.
  expect(listed[2]!.models.map((model) => model.id)).toEqual(["opus"]);
  expect(listed[2]!.top).toEqual(["opus"]);
  expect(listed.some((entry) => entry.id === CLOUD_V2_HARNESS || /cloud v2/i.test(entry.name))).toBe(false);
  // No offer (This Mac's picker, a plan with none): the list is the person's own, unchanged.
  expect(withIncludedEntries(entries, [], note)).toEqual(entries);
  // The agent that runs the offer is not listed: no entry is made up for a model nothing here can start.
  expect(withIncludedEntries([entries[0]!], offers, note)).toEqual([entries[0]!]);
  // Listed twice, it is one entry with each model once.
  const twice = withIncludedEntries(listed, offers, note);
  expect(twice.map((entry) => entry.id)).toEqual(["particle", "codex", "claude"]);
  expect(twice[0]!.models).toHaveLength(4);
});

test("an included entry is a view: its pick starts the agent that runs it, and that agent's chat reads as the entry's", () => {
  const offers = includedOffers(four({ "moonshotai/kimi-k3.1-pro": "retained" }));
  expect(includedEntryId("Particle")).toBe("particle");
  expect(includedEntryId("Moonshot AI")).toBe("moonshot-ai");
  // A pick of a row, and of the entry alone (its first model).
  expect(includedPick(offers, "particle", "moonshotai/kimi-k3.1-pro")).toMatchObject({
    harness: "claude",
    model: "moonshotai/kimi-k3.1-pro",
    offer: { tier: "retained" },
  });
  expect(includedPick(offers, "particle")).toMatchObject({ harness: "claude", model: "particle-ai/particle-1" });
  // Any other pick is itself, with no offer.
  expect(includedPick(offers, "claude", "opus")).toEqual({ harness: "claude", model: "opus" });
  expect(includedPick(offers, "codex")).toEqual({ harness: "codex" });
  expect(includedPick([], "particle", "particle-ai/particle-1")).toEqual({
    harness: "particle",
    model: "particle-ai/particle-1",
  });
  // The running row: a Claude chat on an included model is checked in Particle's entry, on its own in Claude's.
  expect(includedEntryOf(offers, "claude", "particle-ai/particle-1")).toBe("particle");
  expect(includedEntryOf(offers, "claude", "opus")).toBe("claude");
  expect(includedEntryOf(offers, "codex", "particle-ai/particle-1")).toBe("codex");
  expect(includedEntryOf(offers, undefined, undefined)).toBeUndefined();
  expect(includedOfferFor(offers, "claude", "particle-ai/glm-5.3-flash")?.name).toBe("GLM 5.3 Flash (Particle)");
  expect(includedRowName({ name: "GLM 5.3 Flash (Particle)", provider: "Particle" })).toBe("GLM 5.3 Flash");
  expect(includedRowName({ name: "(Particle)", provider: "Particle" })).toBe("(Particle)");
});

test("the included model is a new Cloud chat's default for everyone, whatever login they have", () => {
  const offer = includedOffer(tiers("zdr"))!;
  // Nothing about the person's own Claude or ChatGPT login is asked: with one, without one or not known yet, the
  // first included model is the default.
  expect(includedIsDefault(offer, undefined)).toBe(true);
  expect(includedIsDefault({ ...offer, preselect: false }, undefined)).toBe(false);
  expect(includedIsDefault(undefined, undefined)).toBe(false);
});

test("a person's own Cloud pick is kept over the included default", () => {
  const offer = includedOffer(tiers("zdr"))!;
  // Picked on this page, or Cloud's remembered pick from an earlier one.
  expect(includedIsDefault(offer, { harness: "codex" })).toBe(false);
  expect(includedIsDefault(offer, { harness: "claude", model: "opus" })).toBe(false);
});

test("a new page starts from the answer the last page heard, so its default shows as it opens", () => {
  const kept = new Map<string, string>();
  const before = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: (key: string) => kept.get(key) ?? null,
      setItem: (key: string, value: string) => void kept.set(key, value),
      removeItem: (key: string) => void kept.delete(key),
    },
  });
  const first = new CloudInferenceStore().keepAcrossPages();
  expect(first.get()).toBeUndefined();
  first.hear({ _meta: { "cmux.cloud": { inference: tiers("zdr") } } });
  const next = new CloudInferenceStore().keepAcrossPages();
  expect(includedOffer(next.get())?.name).toBe(includedOffer(first.get())!.name);
  // A store that does not keep answers starts with none.
  expect(new CloudInferenceStore().get()).toBeUndefined();
  next.resetForTests();
  expect(new CloudInferenceStore().keepAcrossPages().get()).toBeUndefined();
  if (before) Object.defineProperty(globalThis, "localStorage", before);
  else delete (globalThis as { localStorage?: unknown }).localStorage;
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
  expect(cloudV2TurnRefusal("s1", summary, 2, false)?.zdrTrialExhausted).toBeUndefined();
  const exhausted = {
    harness: CLOUD_V2_HARNESS,
    cloudV2: {
      refusal: {
        code: "cloud_inference_consent_needed",
        message: "Trial ended.",
        details: { reason: "consent", zdr_trial_used: 5, zdr_trial_limit: 5, zdr_trial_exhausted: true },
      },
    },
  };
  expect(cloudV2TurnRefusal("s1", exhausted, 2, false)).toMatchObject({
    consent: true,
    zdrTrialExhausted: true,
    setUp: false,
  });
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

test("in shared-data mode the models it serves say shared-data and how much more usage; the rest keep their tier", () => {
  const shared = () => four({ "moonshotai/kimi-k3.1-pro": "retained" });
  // Zero data retention (not in the mode): each row keeps the backend's tier and names no multiple.
  expect(includedOffers(shared()).map((offer) => [offer.model, offer.tier, offer.more])).toEqual([
    ["particle-ai/particle-1", "zdr", undefined],
    ["deepseek-ai/deepseek-v41-flash-1017", "zdr", undefined],
    ["moonshotai/kimi-k3.1-pro", "retained", undefined],
    ["particle-ai/glm-5.3-flash", "zdr", undefined],
  ]);
  // In the mode: the two models it serves run shared-data with the backend's multiple, also one a zero data
  // retention route could serve; a model the mode does not serve keeps zero data retention.
  const on = {
    ...shared(),
    retention: retention({
      active: true,
      retained_multiplier: 3,
      models: [
        { id: "particle-ai/particle-1", name: "Particle-1" },
        { id: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" },
      ],
    }),
  } as InferenceTiers;
  const offers = includedOffers(on);
  expect(offers.map((offer) => [offer.model, offer.tier, offer.more])).toEqual([
    ["particle-ai/particle-1", "retained", 3],
    ["deepseek-ai/deepseek-v41-flash-1017", "zdr", undefined],
    ["moonshotai/kimi-k3.1-pro", "retained", 3],
    ["particle-ai/glm-5.3-flash", "zdr", undefined],
  ]);
  // The row's note is given the multiple, so the picker can say it.
  const entries = [{ id: "claude", name: "Claude Code", models: [{ id: "sonnet", name: "Sonnet" }] }];
  const listed = withIncludedEntries(entries, offers, (tier, more) => (more ? `${tier} ${more}x` : tier));
  expect(listed[0]!.models.map((model) => (model as { included?: string }).included)).toEqual([
    "retained 3x",
    "zdr",
    "retained 3x",
    "zdr",
  ]);
  // No number from the backend: shared-data is still said, with no multiple made up.
  const bare = { ...on, retention: { ...on.retention!, retained_multiplier: null } } as InferenceTiers;
  expect(includedOffers(bare)[0]).toMatchObject({ tier: "retained" });
  expect(includedOffers(bare)[0]!.more).toBeUndefined();
});

test("a New Tab's Ask row names an included model's provider and its mark; any other pick is the agent's own", () => {
  const said = four();
  expect(includedAsk(said, true, "claude", "particle-ai/particle-1")).toEqual({
    agent: "cmux",
    mark: "provider:cmux",
    model: "Particle-1",
  });
  // The row's own name inside its provider's entry, without the provider again.
  expect(includedAsk(said, true, "claude", "particle-ai/glm-5.3-flash")?.model).toBe("GLM 5.3 Flash");
  // Claude Code's own model, another agent, this Mac, or no offer heard: the row stays the agent's.
  expect(includedAsk(said, true, "claude", "opus")).toBeUndefined();
  expect(includedAsk(said, true, "codex", "particle-ai/particle-1")).toBeUndefined();
  expect(includedAsk(said, false, "claude", "particle-ai/particle-1")).toBeUndefined();
  expect(includedAsk(undefined, true, "claude", "particle-ai/particle-1")).toBeUndefined();
});

test("the included entry carries what its account corner names in place of a harness login", () => {
  const entries = [{ id: "claude", name: "Claude Code", models: [{ id: "opus", name: "Opus" }] }];
  const listed = withIncludedEntries(entries, includedOffers(four()), () => "note", "Included with your plan");
  expect(listed[0]).toMatchObject({ id: "particle", accountName: "Included with your plan" });
  expect(listed[1]).not.toHaveProperty("accountName");
});

// Austin 2026-12-06, on the composer hint's "See how": "i have to click it a few times and wait for the modal to
// appear". The sheet waited on a status read (a round trip of the bridge's) before it drew anything.
test("with a known status the sheet shows on the press, before the bridge answers; the read behind it still decides", async () => {
  const gate: { open: (said: unknown) => void } = { open: () => undefined };
  let reads = 0;
  const slow: InferenceBridge = {
    ask: (value) => {
      if (value === "status") reads++;
      return new Promise((resolve) => (gate.open = resolve));
    },
    ticket: async (value) => `t:${value}`,
  };
  const store = new CloudInferenceStore();
  store.hear({ "cmux.cloud": { inference: tiers("retained") } });
  store.connect(slow);
  let agreed = 0;
  let closed = 0;
  const first = store.askConsent({ onAgreed: () => agreed++, onClosed: () => closed++ });
  // Shown synchronously: nothing was awaited.
  expect(store.consent()?.tiers.tier).toBe("retained");
  const shown = store.consent();
  // More presses while the read runs: the same sheet, one read.
  void store.askConsent();
  void store.askConsent();
  expect(store.consent()).toBe(shown);
  expect(reads).toBe(1);
  expect(await first).toBe("shown");
  // The read answers that the team's switch changed: the sheet redraws from it and stays open.
  gate.open(answer(tiers("retained", { retention: retention({ team_required: true, team_enabled: false }) })));
  await Promise.resolve();
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.consent()?.tiers.retention?.team_required).toBe(true);
  expect([agreed, closed]).toEqual([0, 0]);
  // A later read says the person agreed elsewhere: the sheet closes as agreed.
  void store.askConsent();
  gate.open(answer(tiers("retained", { retention: retention({ active: true, consented_at: 9 }) })));
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.consent()).toBeUndefined();
  expect([agreed, closed]).toEqual([1, 0]);
});

test("with nothing known, presses during the read share it and open one sheet", async () => {
  const gate: { open: (said: unknown) => void } = { open: () => undefined };
  let reads = 0;
  const store = new CloudInferenceStore();
  store.connect({
    ask: () => {
      reads++;
      return new Promise((resolve) => (gate.open = resolve));
    },
    ticket: async (value) => `t:${value}`,
  });
  const a = store.askConsent();
  const b = store.askConsent();
  expect(store.consent()).toBeUndefined();
  expect(reads).toBe(1);
  gate.open(answer(tiers("retained")));
  expect([await a, await b]).toEqual(["shown", "shown"]);
  expect(store.consent()?.tiers.tier).toBe("retained");
  // A read the person answered before it returned changes nothing after.
  store.closeConsent();
  expect(store.consent()).toBeUndefined();
});

test("a started chat's own entry: every included model on an included chat, none of them on a login chat", async () => {
  const { withCloudSwitchEntries } = await import("./cloudV2Inference");
  const offer = (model: string, name: string) => ({
    id: `included:${model}`,
    agent: "claude",
    model,
    name,
    provider: "Particle",
    tier: "zdr" as const,
    preselect: false,
  });
  const offers = [offer("particle-ai/particle-1", "Lil Cmux"), offer("moonshotai/kimi-k3.1-pro", "Kimi K3.1 Pro")];
  // The bridge's one list, as the chat's own entry draws it: the agent's models, then the plan's.
  const own = [
    {
      id: CLOUD_V2_HARNESS,
      name: "Claude Code",
      models: [
        { id: "claude/opus", name: "Opus 5.5", shortName: "Opus 5.5" },
        { id: "claude/particle-ai/particle-1", name: "Lil Cmux", shortName: "Lil Cmux" },
        { id: "claude/moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro", shortName: "Kimi K3.1 Pro" },
      ],
    },
  ];
  const ids = (entries: readonly { id: string; models: readonly { id: string }[] }[]) =>
    entries.map((entry) => [entry.id, entry.models.map((row) => row.id)]);
  const included = withCloudSwitchEntries(own, [], offers, "claude", "particle-ai/particle-1");
  expect(ids(included)).toEqual([
    [CLOUD_V2_HARNESS, ["claude/particle-ai/particle-1", "claude/moonshotai/kimi-k3.1-pro"]],
  ]);
  expect(included[0]!.name).toBe("cmux");
  const login = withCloudSwitchEntries(own, [], offers, "claude", "opus");
  expect(ids(login)).toEqual([[CLOUD_V2_HARNESS, ["claude/opus"]]]);
  expect(login[0]!.name).toBe("Claude Code");
});

test("a started chat's included rows take the offer's name and data tier, whatever the thread's list named them", async () => {
  const { withCloudSwitchEntries } = await import("./cloudV2Inference");
  const offers = [
    {
      id: "included:particle-ai/particle-1",
      agent: "claude",
      model: "particle-ai/particle-1",
      name: "Particle-1 (Lil Cmux)",
      provider: "Particle",
      tier: "retained" as const,
      more: 3,
      preselect: false,
    },
  ];
  const own = [
    {
      id: CLOUD_V2_HARNESS,
      name: "Claude Code",
      // The thread's list was read before the person turned shared-data mode on.
      models: [{ id: "claude/particle-ai/particle-1", name: "Big Cmux", shortName: "Big Cmux" }],
    },
  ];
  const [entry] = withCloudSwitchEntries(own, [], offers, "claude", "particle-ai/particle-1", (tier, more) =>
    tier === "retained" ? `Included · Non-ZDR (${more}x)` : "Included · ZDR",
  );
  expect<unknown>(entry!.models).toEqual([
    {
      id: "claude/particle-ai/particle-1",
      name: "Particle-1 (Lil Cmux)",
      shortName: "Particle-1 (Lil Cmux)",
      included: "Included · Non-ZDR (3x)",
    },
  ]);
});

test("a kept answer is a guess until the backend answers; an old answer is asked again on a press", async () => {
  const kept = new Map<string, string>();
  const before = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: (key: string) => kept.get(key) ?? null,
      setItem: (key: string, value: string) => void kept.set(key, value),
      removeItem: (key: string) => void kept.delete(key),
    },
  });
  try {
    new CloudInferenceStore().keepAcrossPages().hear(answer(tiers("zdr")));
    // The next page opens on the kept answer (zero data retention) after the person turned shared-data mode on.
    const page = new CloudInferenceStore().keepAcrossPages();
    expect(page.get()?.state).toBe("included");
    expect(page.known()).toBe(false);
    let asks = 0;
    page.connect({
      ask: async () => {
        asks += 1;
        return answer(tiers("retained"));
      },
      ticket: async () => undefined,
    });
    // A guess is always asked again, however lately it was kept.
    const fresh = await page.refreshIfOlder(15_000);
    expect(asks).toBe(1);
    expect(page.known()).toBe(true);
    expect(fresh && fresh.state !== "unavailable" ? fresh.tier : undefined).toBe("retained");
    // A fresh answer is not asked again.
    await page.refreshIfOlder(15_000);
    expect(asks).toBe(1);
    await page.refreshIfOlder(0);
    expect(asks).toBe(2);
    // An answer kept too long ago is no guess at all: the next page opens with none and asks.
    kept.set("cmux.acpmux.cloudIncluded.last.at", String(Date.now() - 31 * 60_000));
    expect(new CloudInferenceStore().keepAcrossPages().get()).toBeUndefined();
    page.resetForTests();
  } finally {
    if (before) Object.defineProperty(globalThis, "localStorage", before);
    else delete (globalThis as { localStorage?: unknown }).localStorage;
  }
});

test("this Mac: the cmux models endpoint reads as the cmux entry and keeps its id; other endpoints stay as named", async () => {
  const { withLocalCmuxEntry } = await import("./cloudV2Inference");
  const entries: { id: string; name: string; endpoint?: true; models?: { id: string; name?: string }[] }[] = [
    { id: "claude", name: "Claude Code" },
    { id: "cmux-models", name: "cmux Models", endpoint: true as const },
    { id: "my-proxy", name: "My Proxy", endpoint: true as const },
    // Not an endpoint: an agent that happens to be called cmux is not re-named.
    { id: "cmux", name: "Other" },
  ];
  expect<unknown>(withLocalCmuxEntry(entries, "Included with your plan")).toEqual([
    { id: "claude", name: "Claude Code" },
    { id: "cmux-models", name: "cmux", endpoint: true, mark: "provider:cmux", accountName: "Included with your plan" },
    { id: "my-proxy", name: "My Proxy", endpoint: true },
    { id: "cmux", name: "Other" },
  ]);
  const allFourOffers = [
    {
      id: "included:particle-ai/particle-1",
      agent: "claude",
      model: "particle-ai/particle-1",
      name: "Particle-1 (Lil Cmux)",
      provider: "Particle",
      tier: "zdr" as const,
      preselect: true,
      efforts: ["none", "low", "medium", "high"],
      defaultEffort: "medium",
    },
    {
      id: "included:deepseek-ai/deepseek-v41-flash-1017",
      agent: "claude",
      model: "deepseek-ai/deepseek-v41-flash-1017",
      name: "DeepSeek V4.1 Flash",
      provider: "Particle",
      tier: "zdr" as const,
      preselect: false,
    },
    {
      id: "included:moonshotai/kimi-k3.1-pro",
      agent: "claude",
      model: "moonshotai/kimi-k3.1-pro",
      name: "Kimi K3.1 Pro",
      provider: "Particle",
      tier: "zdr" as const,
      preselect: false,
    },
    {
      id: "included:particle-ai/glm-5.3-flash",
      agent: "claude",
      model: "particle-ai/glm-5.3-flash",
      name: "GLM 5.3 Flash (Particle)",
      provider: "Particle",
      tier: "zdr" as const,
      preselect: false,
    },
  ];
  const offers = [allFourOffers[0]!];
  // Empty built-in cmux-models with no offers is omitted (inert on deployments without included models).
  expect(
    withLocalCmuxEntry([{ id: "cmux-models", name: "cmux Models", endpoint: true, models: [] }], "Included", []),
  ).toEqual([]);
  // The built-in `cmux` harness (acpmux add_cmux_models):
  // 1. Before the backend answers (`offers === undefined`), keep its static declared Particle models so the local
  //    picker shows all 4 immediately on click #1 without waiting for a Cloud v2 bridge round-trip.
  const builtInDeclared = [
    {
      id: "cmux",
      name: "cmux",
      endpoint: true as const,
      models: [
        { id: "particle-ai/particle-1", name: "Particle-1 (Lil Cmux)" },
        { id: "deepseek-ai/deepseek-v41-flash-1017", name: "DeepSeek V4.1 Flash" },
        { id: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" },
        { id: "particle-ai/glm-5.3-flash", name: "GLM 5.3 Flash" },
      ],
    },
  ];
  expect<unknown>(withLocalCmuxEntry(builtInDeclared, "Free with your cmux account")).toEqual([
    {
      id: "cmux",
      name: "cmux",
      endpoint: true,
      mark: "provider:cmux",
      accountName: "Free with your cmux account",
      models: builtInDeclared[0]!.models,
    },
  ]);
  // An empty built-in `cmux` with no static models and no offers stays hidden.
  expect(withLocalCmuxEntry([{ id: "cmux", name: "cmux", endpoint: true as const, models: [] }], "Included")).toEqual(
    [],
  );
  // 2. When the backend explicitly says off/none (`offers === []`), omit built-in `cmux`.
  expect(withLocalCmuxEntry(builtInDeclared, "Free with your cmux account", [])).toEqual([]);
  // 3. When the backend returns offers, built-in `cmux` lists ALL backend offers in backend order (all 4 Particle
  //    models) even if `entry.models` only declared Particle-1, preserving any extra fields from matching rows.
  const builtInSingle = [
    {
      id: "cmux",
      name: "cmux",
      endpoint: true as const,
      models: [{ id: "particle-ai/particle-1", release: "particle-1" } as { id: string; release?: string }],
    },
  ];
  expect<unknown>(
    withLocalCmuxEntry(builtInSingle, "Free with your cmux account", allFourOffers, () => ({
      text: "ZDR",
      title: "Zero data retention — 5 of 5 free prompts left",
    })),
  ).toEqual([
    {
      id: "cmux",
      name: "cmux",
      endpoint: true,
      mark: "provider:cmux",
      accountName: "Free with your cmux account",
      models: [
        {
          id: "particle-ai/particle-1",
          release: "particle-1",
          name: "Particle-1 (Lil Cmux)",
          shortName: "Particle-1 (Lil Cmux)",
          included: "ZDR",
          includedTitle: "Zero data retention — 5 of 5 free prompts left",
          efforts: ["none", "low", "medium", "high"],
          defaultEffort: "medium",
        },
        {
          id: "deepseek-ai/deepseek-v41-flash-1017",
          name: "DeepSeek V4.1 Flash",
          shortName: "DeepSeek V4.1 Flash",
          included: "ZDR",
          includedTitle: "Zero data retention — 5 of 5 free prompts left",
        },
        {
          id: "moonshotai/kimi-k3.1-pro",
          name: "Kimi K3.1 Pro",
          shortName: "Kimi K3.1 Pro",
          included: "ZDR",
          includedTitle: "Zero data retention — 5 of 5 free prompts left",
        },
        {
          id: "particle-ai/glm-5.3-flash",
          name: "GLM 5.3 Flash",
          shortName: "GLM 5.3 Flash",
          included: "ZDR",
          includedTitle: "Zero data retention — 5 of 5 free prompts left",
        },
      ],
    },
  ]);
  // Empty built-in cmux-models with offers is filled with the backend's models, names and efforts.
  const filled = withLocalCmuxEntry(
    [{ id: "cmux-models", name: "cmux Models", endpoint: true, models: [] }],
    "Included",
    offers,
    () => ({ text: "Plan · ZDR", title: "Included with your plan · zero data retention" }),
  );
  expect<unknown>(filled).toEqual([
    {
      id: "cmux-models",
      name: "cmux",
      endpoint: true,
      mark: "provider:cmux",
      accountName: "Included",
      models: [
        {
          id: "particle-ai/particle-1",
          name: "Particle-1 (Lil Cmux)",
          shortName: "Particle-1 (Lil Cmux)",
          included: "Plan · ZDR",
          includedTitle: "Included with your plan · zero data retention",
          efforts: ["none", "low", "medium", "high"],
          defaultEffort: "medium",
        },
      ],
    },
  ]);
});

test("model picker labels: ZDR on free plan ZDR, Free · Non-ZDR after trial/opt-in, Plan · ZDR on paid plans", () => {
  const freeTrial: InferenceTiers = {
    state: "included",
    tier: "zdr",
    included: { plan: "free", zdr_trial: { limit: 5, used: 2, remaining: 3 } },
    zdr_trial: { limit: 5, used: 2, remaining: 3 },
    retention: retention({ free: true, retained_multiplier: null }),
  };
  expect(includedNoteFor(freeTrial, "zdr", undefined, translate)).toEqual({
    text: "ZDR",
    title: "Zero data retention — 3 of 5 free prompts left",
  });

  // Free plan on prepaid ZDR credits after trial ended.
  const freeCredits: InferenceTiers = {
    state: "included",
    tier: "zdr",
    included: { plan: "free", zdr_trial: { limit: 5, used: 5, remaining: 0 } },
    zdr_trial: { limit: 5, used: 5, remaining: 0 },
    retention: retention({ free: true, retained_multiplier: null }),
  };
  expect(includedNoteFor(freeCredits, "zdr", undefined, translate)).toEqual({
    text: "ZDR",
    title: "Zero data retention · paid with credits",
  });

  // Free plan after 5 prompts hit (transitions to Non-ZDR) or opted into shared-data.
  expect(includedNoteFor(freeCredits, "retained", undefined, translate)).toEqual({
    text: "Free · Non-ZDR",
    title: "Free while signed in · shared-data mode",
  });

  // Paid plan (`next_plus` / `next_pro` / `next_max`) in ZDR mode, even with `retention.free = true`.
  for (const plan of ["next_plus", "next_pro", "next_max"]) {
    const paid: InferenceTiers = {
      state: "included",
      tier: "zdr",
      included: { plan },
      retention: retention({ free: true, retained_multiplier: null }),
    };
    expect(includedNoteFor(paid, "zdr", undefined, translate)).toEqual({
      text: "Plan · ZDR",
      title: "Included with your plan · zero data retention",
    });
    // Paid plan opted into shared-data mode.
    expect(includedNoteFor(paid, "retained", undefined, translate)).toEqual({
      text: "Free · Non-ZDR",
      title: "Free while signed in · shared-data mode",
    });
  }

  // CloudInferenceStore exposes zdrTrial from status, included, or retention.
  const store = new CloudInferenceStore();
  store.hear(answer(freeTrial));
  expect(store.zdrTrial()).toEqual({ limit: 5, used: 2, remaining: 3 });
});
