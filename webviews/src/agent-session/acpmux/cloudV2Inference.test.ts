// l10n-allow-file: test fixtures, not shipped UI.
// Included inference as the page knows it (cloudV2Inference.ts): the bridge's answer read asked and unasked, the
// picker's included row placed first under the backend's own name, a new Cloud chat's default for everyone, and the consent, revoke and checkout asks, each on the person's press.
import { expect, test } from "bun:test";
import {
  CloudInferenceStore,
  cloudInferenceOf,
  includedFirst,
  includedNeedsConsent,
  includedNoteKey,
  includedEntryId,
  includedEntryOf,
  includedOffer,
  includedOfferFor,
  includedOffers,
  includedPick,
  resolveInferencePick,
  includedRowName,
  withIncludedEntries,
  withoutUnroutedCloudModels,
  type InferenceBridge,
  includedAsk,
  includedIsDefault,
  needsNewInferenceChat,
  expiredZdrChat,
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
import { CLOUD_TEAM_CHANGE_EVENT } from "./cloudMachines";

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
      inference_mode: tier === "retained" ? "free" : "zdr",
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

test("a cold Cloud picker cannot offer hosted Claude models through a personal login", async () => {
  const store = new CloudInferenceStore();
  // Match the bridge's isParticleModel reservations without shipping the server's pricing table to the pane.
  const pricing = new URL("../../../../cloud-ts/packages/protocol/src/ext/pricing.ts", import.meta.url);
  const { PRICES } = await import(pricing.href);
  const models: { id: string }[] = PRICES.filter((row: { provider: string }) => row.provider === "Particle").map(
    (row: { model: string }) => ({ id: row.model }),
  );
  expect(models.length).toBeGreaterThan(0);
  models.push({ id: "particle-ai/next" });
  const own = { id: "opus" };
  for (const { id } of models) {
    expect(() => store.modeForRequest("cloud", "claude/" + id)).toThrow();
    expect(store.modeForRequest("cloud", "opencode/" + id)).toBeUndefined();
  }
  const openCode = { id: "opencode", name: "OpenCode", models };
  const claude = { id: "claude", name: "Claude", models: [...models, own] };
  expect(withoutUnroutedCloudModels([claude, openCode], undefined)).toEqual([{ ...claude, models: [own] }, openCode]);
});

test("an old Particle catalog offers neither a Cloud default nor a choice until the route is known", () => {
  const particle = tiers("zdr").offer!.find((row) => row.provider === "Particle")!;
  const { inference_mode: _mode, ...legacy } = particle;
  const stale = tiers("zdr", { offer: [legacy] });
  expect(includedOffers(stale)).toEqual([]);
  expect(includedOffer(stale)).toBeUndefined();
  expect(includedAsk(stale, true, legacy.agent, legacy.model)).toBeUndefined();
  const current = { ...legacy, inference_mode: "free_zdr" as const };
  const mixed = tiers("zdr", { offer: [legacy, current] });
  expect(includedOffers(mixed)).toHaveLength(1);
  expect(includedOffer(mixed)?.inferenceMode).toBe("free_zdr");
  // Renaming the provider cannot unreserve a hosted Claude id. Other providers' own ids stay available.
  const renamed = { ...legacy, provider: "Other" };
  expect(includedOffers(tiers("zdr", { offer: [renamed] }))).toEqual([]);
  expect(includedOffers(tiers("zdr", { offer: [{ ...renamed, model: "other/model" }] }))).toHaveLength(1);
  const own = { id: "claude", name: "Claude", models: [{ id: legacy.model! }, { id: "opus" }], top: [legacy.model!] };
  const bridge = { id: CLOUD_V2_HARNESS, name: "Claude", models: [{ id: "claude/" + legacy.model }] };
  expect(withoutUnroutedCloudModels([own, bridge], stale)).toMatchObject([
    { models: [{ id: "opus" }], top: [] },
    { models: [] },
  ]);
  expect(withoutUnroutedCloudModels([own, bridge], mixed)).toEqual([own, bridge]);
  const store = new CloudInferenceStore();
  for (const inference_mode of [undefined, "unknown"]) {
    store.hear(answer({ ...stale, offer: [{ ...legacy, inference_mode }] }));
    expect(includedOffers(store.get())).toEqual([]);
    expect(() => store.modeForRequest("local", legacy.model)).toThrow();
    expect(() => store.modeForRequest("cloud", "claude/" + legacy.model)).toThrow();
    expect(store.modeForRequest("cloud", "claude/opus")).toBeUndefined();
  }
  store.hear(answer(mixed));
  expect(store.modeForRequest("cloud", "claude/" + legacy.model)).toBe("free_zdr");
});

test("the offer is the backend's lowest rank, under its name; no offer or an unavailable backend lists nothing", () => {
  expect(includedOffer(tiers("zdr"))).toEqual({
    id: "included:particle-ai/particle-1",
    agent: "claude",
    model: "particle-ai/particle-1",
    name: "Particle-1",
    provider: "Particle",
    tier: "zdr",
    inferenceMode: "zdr",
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
      inference_mode: over[model!] === "retained" ? ("free" as const) : ("zdr" as const),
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
        inferenceMode: "zdr",
        efforts: ["none", "low", "medium", "high"],
        defaultEffort: "medium",
      },
      {
        id: "deepseek-ai/deepseek-v41-flash-1017",
        name: "DeepSeek V4.1 Flash",
        shortName: "DeepSeek V4.1 Flash",
        included: note("zdr"),
        inferenceMode: "zdr",
      },
      // Each row's note is its own tier's.
      {
        id: "moonshotai/kimi-k3.1-pro",
        name: "Kimi K3.1 Pro",
        shortName: "Kimi K3.1 Pro",
        included: note("retained"),
        inferenceMode: "free",
      },
      // Inside Particle's entry the name does not say Particle again.
      {
        id: "particle-ai/glm-5.3-flash",
        name: "GLM 5.3 Flash",
        shortName: "GLM 5.3 Flash",
        included: note("zdr"),
        inferenceMode: "zdr",
      },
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

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => {
    resolve = done;
  });
  return { promise, resolve };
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
  const offers = [
    {
      id: "included:particle-ai/particle-1",
      agent: "claude",
      model: "particle-ai/particle-1",
      name: "Particle-1 (Lil Cmux)",
      provider: "Particle",
      tier: "zdr" as const,
      preselect: true,
      inferenceMode: "zdr" as const,
      efforts: ["none", "low", "medium", "high"],
      defaultEffort: "medium",
    },
  ];
  // Empty built-in cmux-models with no offers is omitted (inert on deployments without included models).
  expect(
    withLocalCmuxEntry([{ id: "cmux-models", name: "cmux Models", endpoint: true, models: [] }], "Included", []),
  ).toEqual([]);
  // The built-in one (id `cmux`, acpmux add_cmux_models) declares Particle-1 and shows only while the backend offers
  // models to this person: signed out or with nothing offered, a pick could only be refused.
  const builtIn = [{ id: "cmux", name: "cmux", endpoint: true as const, models: [{ id: "particle-ai/particle-1" }] }];
  expect(withLocalCmuxEntry(builtIn, "Free with your cmux account")).toEqual([]);
  expect(withLocalCmuxEntry(builtIn, "Free with your cmux account", [])).toEqual([]);
  expect<unknown>(
    withLocalCmuxEntry(
      builtIn,
      "Free with your cmux account",
      [{ ...offers[0]!, tier: "retained" as const, inferenceMode: "free" }],
      () => ({
        text: "Free · Non-ZDR",
        title: "Free while signed in · shared-data mode",
      }),
    ),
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
          name: "Particle-1 (Lil Cmux)",
          shortName: "Particle-1 (Lil Cmux)",
          included: "Free · Non-ZDR",
          includedTitle: "Free while signed in · shared-data mode",
          inferenceMode: "free",
          efforts: ["none", "low", "medium", "high"],
          defaultEffort: "medium",
        },
      ],
    },
  ]);
  // Empty built-in cmux-models with offers is filled with the backend's models, names and efforts.
  const filled = withLocalCmuxEntry(
    [{ id: "cmux-models", name: "cmux Models", endpoint: true, models: [] }],
    "Included",
    offers,
    () => ({ text: "Included · ZDR", title: "Included with your plan · zero data retention" }),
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
          included: "Included · ZDR",
          includedTitle: "Included with your plan · zero data retention",
          inferenceMode: "zdr",
          efforts: ["none", "low", "medium", "high"],
          defaultEffort: "medium",
        },
      ],
    },
  ]);
});

test("local rows follow the actual ranked offers and keep prepaid-only rows explicit", async () => {
  const { withLocalCmuxEntry } = await import("./cloudV2Inference");
  const status = four();
  const offer = status.offer!.map((row, i) => ({
    ...row,
    ...(i === 0 ? { credits_required: true, inference_mode: "zdr" as const } : { inference_mode: "free_zdr" as const }),
  }));
  const current = { ...status, offer };
  const offered = includedOffers(current);
  expect(offered).toHaveLength(4);
  expect(offered[0]).toMatchObject({ creditsRequired: true, inferenceMode: "zdr" });
  expect(offered.slice(1).every((row) => row.inferenceMode === "free_zdr")).toBe(true);
  expect(includedIsDefault(includedOffer(current), undefined)).toBe(false);
  const entries = [{ id: "cmux", name: "cmux", endpoint: true as const, models: [{ id: "stale" }] }];
  const local = withLocalCmuxEntry(entries, "Free", offered, note);
  expect(local[0]!.models.map((row) => row.id)).toEqual(offered.map((row) => row.model));
  expect(includedAsk(current, false, "cmux", offered[0]!.model)?.model).toBe(offered[0]!.name);
  expect(withLocalCmuxEntry(entries, "Free", [])).toEqual([]);
});

test("a dual offer stays the free default while exposing prepaid ZDR metadata", () => {
  const dual = tiers("retained", {
    offer: [
      {
        id: "included:particle-ai/particle-1",
        agent: "claude",
        model: "particle-ai/particle-1",
        name: "Particle-1",
        provider: "Particle",
        tier: "retained",
        rank: 0,
        preselect: "no_login",
        inference_mode: "free",
        prepaid_zdr: true,
      },
    ],
  });
  const offers = includedOffers(dual);
  expect(offers).toHaveLength(1);
  expect(offers[0]).toMatchObject({ inferenceMode: "free", prepaidZdr: true, preselect: true });
  expect(includedOffer(dual)).toMatchObject({ inferenceMode: "free" });
  expect(includedPick(offers, "particle", "particle-ai/particle-1").offer).toMatchObject({
    inferenceMode: "free",
    prepaidZdr: true,
  });
});

test("a change from included ZDR to prepaid ZDR during setup cannot authorize spending", () => {
  const included = { ...includedOffer(tiers("zdr"))!, inferenceMode: "zdr" as const };
  const prepaid = { ...included, creditsRequired: true };
  const dual = { ...included, tier: "retained" as const, inferenceMode: "free" as const, prepaidZdr: true };
  expect(resolveInferencePick(included, "zdr")).toBe(included);
  expect(resolveInferencePick(prepaid, "zdr")).toBeUndefined();
  expect(resolveInferencePick(prepaid)).toBeUndefined();
  expect(includedIsDefault(prepaid, undefined)).toBe(false);
  expect(resolveInferencePick(dual, "free")).toBe(dual);
  expect(resolveInferencePick(dual, "zdr")).toBeUndefined();
  expect(resolveInferencePick(dual, "zdr", true)).toMatchObject({
    tier: "zdr",
    inferenceMode: "zdr",
    creditsRequired: true,
  });
  expect(resolveInferencePick(prepaid, "zdr", true)).toEqual(prepaid);
  expect(resolveInferencePick(included, "zdr", true)).toBeUndefined();
  expect(resolveInferencePick(undefined, "zdr", true)).toBeUndefined();
  expect(resolveInferencePick(dual, "free", true)).toBeUndefined();
});

test("a prepaid-only row is never inferred or chosen by an unqualified provider pick", () => {
  const status = tiers("zdr", {
    offer: [
      {
        id: "included:particle-ai/particle-1",
        agent: "claude",
        model: "particle-ai/particle-1",
        name: "Particle-1",
        provider: "Particle",
        tier: "zdr",
        rank: 0,
        credits_required: true,
        inference_mode: "zdr",
      },
    ],
  });
  const offers = includedOffers(status);
  expect(includedOffer(status)).toBeUndefined();
  expect(includedPick(offers, "particle")).toEqual({ harness: "particle" });
  const store = new CloudInferenceStore();
  store.hear(answer(status));
  expect(store.modeFor("cloud", "claude/particle-ai/particle-1")).toBeUndefined();
  store.pin(offers[0]!, "cloud");
  expect(store.modeFor("cloud", "claude/particle-ai/particle-1")).toBe("zdr");
});

test("the exact paid draft is reactive and cannot cross places or agents", () => {
  const store = new CloudInferenceStore();
  const offer = includedOffer(tiers("retained"))!;
  let changes = 0;
  const stop = store.subscribe(() => {
    changes += 1;
  });
  try {
    store.pin({ ...offer, inferenceMode: "zdr" }, "cloud");
    const target = { place: "cloud" as const, agent: offer.agent, model: offer.model };
    expect(store.draftModeFor(target)).toBe("zdr");
    expect(store.draftModeFor({ ...target, place: "local" })).toBeUndefined();
    expect(store.draftModeFor({ ...target, agent: "other" })).toBeUndefined();
    expect(changes).toBe(1);
    store.clearDraftModes();
    expect(store.draftModeFor(target)).toBeUndefined();
    expect(changes).toBe(2);
  } finally {
    stop();
  }
});

test("the selected local and Cloud route stays pinned across status changes, including paid ZDR", () => {
  const store = new CloudInferenceStore();
  const selected = includedOffer(four())!;
  store.pin({ ...selected, inferenceMode: "free_zdr" }, "local");
  store.pin({ ...selected, inferenceMode: "zdr" }, "cloud");
  const bare = selected.model;
  const routed = selected.agent + "/" + bare;
  const fresh = four();
  store.hear(answer({ ...fresh, offer: fresh.offer!.map((row) => ({ ...row, inference_mode: "free" })) }));
  expect(store.modeFor("local", bare)).toBe("free_zdr");
  expect(store.modeFor("local", undefined)).toBe("free_zdr");
  store.pin({ ...selected, inferenceMode: "zdr", creditsRequired: true }, "local");
  expect(store.modeFor("local", undefined)).toBeUndefined();
  expect(store.modeFor("local", bare)).toBe("zdr");
  expect(store.modeFor("cloud", routed)).toBe("zdr");
  expect(store.modeFor("cloud", "claude/opus")).toBeUndefined();
  expect(store.modeFor("local", "other")).toBeUndefined();
  expect(store.modeFor("local", fresh.offer![1]!.model)).toBe("free");
});

test("verification runs before showing the refreshed free ZDR trial and never consumes a consent ticket", async () => {
  const { inferenceBridge } = await import("./inferenceBridge");
  const { zdrTrialOf } = await import("./inferenceConsent");
  const trial = { limit: 7, used: 3, remaining: 4 };
  const unverified = tiers("retained", {
    included: { plan: "free", hardware_attestation_required: true, zdr_trial: trial },
  });
  const verified = tiers("zdr", { included: { plan: "free", hardware_verified: true }, zdr_trial: trial });
  const legacy = fakeBridge(() => new Error("status must not need a gesture"));
  const calls: string[] = [];
  const bridge = inferenceBridge(legacy.bridge, async <T>(method: string) => {
    calls.push(method);
    return (method === "cloud.inference.verify" ? { verified: true } : calls.length === 1 ? unverified : verified) as T;
  });
  const store = new CloudInferenceStore();
  store.connect(bridge);
  const [first, second] = await Promise.all([store.refresh(), store.refresh()]);
  expect(first).toBe(second);
  expect(first?.tier).toBe("zdr");
  expect(zdrTrialOf(first)).toEqual(trial);
  expect(zdrTrialOf({ ...verified, included: { plan: "pro" } })).toBeUndefined();
  expect(zdrTrialOf({ ...verified, zdr_trial: { ...trial, remaining: -1 } })).toBeUndefined();
  expect(calls).toEqual(["cloud.inference.status", "cloud.inference.verify", "cloud.inference.status"]);
  expect(legacy.asked).toEqual([]);
  expect(legacy.tickets).toEqual([]);
});

test("legacy reads work, failed verification does not invent a trial, and consent is always ticketed", async () => {
  const { inferenceBridge } = await import("./inferenceBridge");
  const active = tiers("retained", {
    retention: retention({ active: true, free: true, hardware_attestation_required: true }),
  });
  const legacy = fakeBridge((value) => answer(value === "status" ? tiers("zdr") : active));
  const calls: string[] = [];
  const store = new CloudInferenceStore();
  store.connect(
    inferenceBridge(legacy.bridge, async <T>(method: string) => {
      calls.push(method);
      if (method === "cloud.inference.status") throw new Error("older host");
      return { verified: false } as T;
    }),
  );
  expect((await store.refresh())?.tier).toBe("zdr");
  const port = store.port();
  const ticket = await port.ticket("cloud_inference", "agree");
  await port.set("cloud_inference", "agree", { ticket: ticket! });
  expect(store.get()?.tier).toBe("retained");
  expect(calls).toEqual(["cloud.inference.status", "cloud.inference.verify"]);
  expect(legacy.asked).toEqual([{ value: "status" }, { value: "agree", pressed: "t:agree" }]);
});

test("a slow status read cannot overwrite consent and an inactive response cannot authorize sharing", async () => {
  const store = new CloudInferenceStore();
  let release!: (answer: unknown) => void;
  const delayed = new Promise<unknown>((resolve) => (release = resolve));
  const shared = tiers("retained", { retention: retention({ active: true }) });
  store.connect(fakeBridge((value) => (value === "status" ? delayed : answer(shared))).bridge);
  const reading = store.refresh();
  await store.port().set("cloud_inference", "agree", { ticket: "click" });
  release(answer(tiers("retained")));
  await reading;
  expect(store.get()?.retention?.active).toBe(true);
  store.connect(fakeBridge(() => answer(tiers("retained"))).bridge);
  await expect(store.port().set("cloud_inference", "agree", { ticket: "click" })).rejects.toThrow();
});

test("an account or team change clears paid drafts, consent and stale reads before fetching new offers", async () => {
  const target = new EventTarget();
  const store = new CloudInferenceStore();
  const oldStatus = deferred<unknown>();
  const old = fakeBridge((value) => (value === "status" ? oldStatus.promise : answer(tiers("retained"))));
  store.connect(old.bridge);
  const oldOffer = { ...includedOffer(tiers("retained"))!, inferenceMode: "zdr" as const };
  store.hear(answer(tiers("retained")));
  store.pin(oldOffer, "cloud");
  const consent = store.askConsent();
  expect(store.consent()).toBeDefined();
  const staleTicket = await store.port().ticket("cloud_inference", "agree");
  expect(staleTicket).toBe("t:agree");

  const stop = store.followAccountChange(target);
  try {
    target.dispatchEvent(new Event(CLOUD_TEAM_CHANGE_EVENT));
    expect(store.get()).toBeUndefined();
    expect(store.consent()).toBeUndefined();
    expect(store.modeFor("cloud", `${oldOffer.agent}/${oldOffer.model}`)).toBeUndefined();
    await expect(store.port().set("cloud_inference", "agree", { ticket: staleTicket! })).rejects.toThrow(
      "stale account",
    );

    // The new account's offer explicitly names the route. This proves the fresh status read wins
    // without relying on the old account's pinned inference mode.
    const fresh = tiers("zdr", {
      offer: tiers("zdr").offer?.map((entry) => ({ ...entry, inference_mode: "zdr" as const })),
    });
    const next = fakeBridge(() => answer(fresh));
    store.connect(next.bridge);
    await store.refresh(true);
    oldStatus.resolve(answer(tiers("retained")));
    await consent;
    expect(store.get()?.tier).toBe("zdr");
    expect(store.modeFor("cloud", `${oldOffer.agent}/${oldOffer.model}`)).toBe("zdr");
    expect(store.consent()).toBeUndefined();
  } finally {
    stop();
  }
});

test("a pending consent read from the old account cannot open its sheet after a team change", async () => {
  const target = new EventTarget();
  const store = new CloudInferenceStore();
  const oldStatus = deferred<unknown>();
  store.connect(fakeBridge(() => oldStatus.promise).bridge);
  const asking = store.askConsent();
  const stop = store.followAccountChange(target);
  try {
    target.dispatchEvent(new Event(CLOUD_TEAM_CHANGE_EVENT));
    oldStatus.resolve(answer(tiers("retained")));
    await expect(asking).resolves.toBe("unknown");
    expect(store.consent()).toBeUndefined();
    expect(store.get()).toBeUndefined();
  } finally {
    stop();
  }
});

test("a protected thread never changes to a shared route or starts spending when its trial ends", () => {
  const shared = { ...includedOffer(tiers("retained"))!, inferenceMode: "free" as const };
  const trialOffer = { ...includedOffer(tiers("zdr"))!, inferenceMode: "free_zdr" as const };
  expect(needsNewInferenceChat("free_zdr", shared)).toBe(true);
  expect(needsNewInferenceChat("zdr", shared)).toBe(true);
  expect(needsNewInferenceChat("free_zdr", { ...trialOffer, inferenceMode: "zdr" })).toBe(true);
  expect(needsNewInferenceChat("free_zdr", trialOffer)).toBe(false);
  expect(needsNewInferenceChat(undefined, shared)).toBe(true);
  expect(needsNewInferenceChat(undefined, trialOffer)).toBe(false);
  expect(needsNewInferenceChat("free", shared)).toBe(false);
});

test("an exhausted trial holds cmux sends but leaves forks on a personal login usable", () => {
  const exhausted = tiers("retained", {
    included: { plan: "free" },
    zdr_trial: { limit: 7, used: 7, remaining: 0 },
  });
  for (const harness of ["cmux", "cmux-models", CLOUD_V2_HARNESS]) {
    expect(expiredZdrChat(exhausted, { harness, inferenceMode: "free_zdr" })).toBe(true);
    expect(expiredZdrChat(exhausted, { harness, inferenceMode: "free" })).toBe(false);
    expect(expiredZdrChat(exhausted, { harness, inferenceMode: "zdr" })).toBe(false);
    expect(expiredZdrChat(undefined, { harness, inferenceMode: "free_zdr" })).toBe(false);
  }
  for (const harness of ["codex", "claude"]) {
    const fork = { harness, inferenceMode: "free_zdr" as const };
    expect(expiredZdrChat(exhausted, fork)).toBe(false);
    expect(needsNewInferenceChat(fork.inferenceMode, includedOffer(exhausted)!)).toBe(true);
  }
});
