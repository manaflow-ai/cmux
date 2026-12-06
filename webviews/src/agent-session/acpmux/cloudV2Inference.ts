// Included inference on Cloud v2, as the page knows it: the backend's answer (`cloud_inference status` through the
// bridge, cloud-ts protocol ext/model-route.ts `InferenceStatus`), kept in one store that the model picker, the
// consent sheet, the limit card and the start card all read. Nothing here decides a tier, a name or a number: the
// offer's name, its tier, the multiplier and whether consent is needed are all the backend's.
//
// The answer arrives two ways: asked (`cloud_inference status|agree|revoke|team:on|team:off`, each answered on
// `_meta["cmux.cloud"].inference`), and unasked when the bridge says it beside its machine list
// (`_meta["cmux.cloud"].machines.inference`). `hear` takes either.
import { useSyncExternalStore } from "react";
import { CLOUD_INFERENCE_OPTION, consentView, type ConsentPort, type InferenceTiers } from "./inferenceConsent";
import type { StringKey } from "./i18n";

const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;

/// The inference status in a bridge answer or one of its `_meta`s; undefined when it says none.
export function cloudInferenceOf(answer: unknown): InferenceTiers | undefined {
  const outer = record(answer);
  const meta = record(outer?._meta) ?? outer;
  const cloud = record(meta?.["cmux.cloud"]);
  const said = record(cloud?.inference) ?? record(record(cloud?.machines)?.inference);
  return said && typeof said.state === "string" ? (said as unknown as InferenceTiers) : undefined;
}

/// A model the plan includes, as a Cloud picker lists it: the agent that runs it, the model and what people read.
export type IncludedOffer = {
  id: string;
  agent: string;
  model: string;
  name: string;
  provider: string;
  /// The tier a chat on it runs in now: shared-data once the person is in shared-data mode and that mode serves it.
  tier: "zdr" | "retained";
  /// How many times more included usage it has in shared-data mode, when the person is in that mode and the backend
  /// says a number: the picker says so on the row.
  more?: number;
  /// The default only for a person with no model login of their own.
  preselect: boolean;
  /// The model's reasoning levels, lowest first, and the one it runs at with none picked. The agent that runs it
  /// offers none for it, so these are the picker's.
  efforts?: string[];
  defaultEffort?: string;
};
/// Every included model the backend offers, in its order (the lowest rank leads): each names its agent and model.
export function includedOffers(tiers: InferenceTiers | undefined): IncludedOffer[] {
  if (!tiers || tiers.state === "unavailable") return [];
  // The backend's offer says which route can serve each model. A person in shared-data mode runs every model that
  // mode serves in it, so those rows say shared-data, never zero data retention, and how much more usage it gives.
  const r = tiers.retention;
  const sharedOn = new Set(r?.available && r.active ? r.models.map((model) => model.id) : []);
  const times = typeof r?.retained_multiplier === "number" && r.retained_multiplier > 1 ? r.retained_multiplier : null;
  return [...(tiers.offer ?? [])]
    .filter((entry) => entry.agent && entry.model && entry.name)
    .sort((left, right) => left.rank - right.rank)
    .map((entry) => ({
      id: entry.id,
      agent: entry.agent!,
      model: entry.model!,
      name: entry.name,
      provider: entry.provider,
      tier: sharedOn.has(entry.model!) ? ("retained" as const) : entry.tier,
      ...(sharedOn.has(entry.model!) && times !== null ? { more: times } : {}),
      preselect: entry.preselect === "no_login",
      ...(entry.efforts?.length
        ? { efforts: [...entry.efforts], defaultEffort: entry.default_effort ?? entry.efforts[0]! }
        : {}),
    }));
}
/// The included model a new Cloud chat starts on: the offer's first.
export function includedOffer(tiers: InferenceTiers | undefined): IncludedOffer | undefined {
  return includedOffers(tiers)[0];
}

/// The picker entry an offer lists under: its provider's ("Particle" is `particle`), an entry of its own in the
/// rail, never a row inside the agent that runs it (Austin, 2026-12-05: "particle should be its own harness ... it
/// should not be categorized as inside of claude"). The id is also the entry's mark (shared/harnessIcons.ts).
export const includedEntryId = (provider: string): string =>
  provider
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-|-$/g, "");

/// An offer's name inside its provider's entry: "GLM 5.3 Flash (Particle)" is "GLM 5.3 Flash" there.
export function includedRowName(offer: Pick<IncludedOffer, "name" | "provider">): string {
  const suffix = ` (${offer.provider})`;
  return offer.name.endsWith(suffix) && offer.name.length > suffix.length
    ? offer.name.slice(0, -suffix.length)
    : offer.name;
}

/// The offer for `model` on `agent`, if the plan includes it.
export function includedOfferFor(
  offers: readonly IncludedOffer[],
  agent: string | undefined,
  model: string | undefined,
): IncludedOffer | undefined {
  return agent && model ? offers.find((offer) => offer.agent === agent && offer.model === model) : undefined;
}

/// The picker entry that shows `model` on `agent` as running: the included entry when the plan's offer names it,
/// else the agent's own.
export function includedEntryOf(
  offers: readonly IncludedOffer[],
  agent: string | undefined,
  model: string | undefined,
): string | undefined {
  const offer = includedOfferFor(offers, agent, model);
  return offer ? includedEntryId(offer.provider) : agent;
}

/// What a pick in the picker starts: an included entry is a view, so its pick is the agent that runs it with the
/// picked model (the entry's first when the entry alone was picked). Any other pick is itself.
export function includedPick(
  offers: readonly IncludedOffer[],
  entry: string,
  model?: string,
): { harness: string; model?: string; offer?: IncludedOffer } {
  const listed = offers.filter((offer) => includedEntryId(offer.provider) === entry);
  const offer = model ? listed.find((candidate) => candidate.model === model) : listed[0];
  if (!offer) return { harness: entry, ...(model ? { model } : {}) };
  return { harness: offer.agent, model: offer.model, offer };
}

/// The row's second line: the plan covers it, and which data tier it runs in.
export const includedNoteKey = (tier: "zdr" | "retained"): StringKey =>
  tier === "retained" ? "cloudIncluded.noteShared" : "cloudIncluded.noteZdr";

/// Whether picking `offer` must ask first: a shared-data model the person has not agreed to (or whose team has it off).
export function includedNeedsConsent(tiers: InferenceTiers | undefined, offer: IncludedOffer | undefined): boolean {
  return offer?.tier === "retained" && consentView(tiers).show;
}

type PickerModel = { id: string; name?: string; shortName?: string; included?: string };
type PickerEntry<M> = {
  id: string;
  name: string;
  models: M[];
  mark?: string;
  pickable?: boolean;
  top?: readonly string[];
  topModels?: readonly string[];
};

/// The Cloud picker's entries with the plan's included models listed first, under an entry of their provider's own
/// (its name, its mark): that entry leads the rail, and its rows are named as the backend names them, each with its
/// own tier's `note` beside it. The agent that runs them lists none of them. An offer whose agent the picker does not
/// list is left out (the offer is the machine's agent's; nothing starts it otherwise).
export function withIncludedEntries<M extends PickerModel, E extends PickerEntry<M>>(
  entries: readonly E[],
  offers: readonly IncludedOffer[],
  note: (tier: "zdr" | "retained", more?: number) => string,
): E[] {
  const runs = offers.filter((offer) => entries.some((entry) => entry.id === offer.agent));
  if (runs.length === 0) return [...entries];
  const led = new Map<string, E>();
  for (const offer of runs) {
    const id = includedEntryId(offer.provider);
    const name = includedRowName(offer);
    // The row's levels are the offer's (the picker's Reasoning column reads a row's `efforts` and `defaultEffort`).
    const levels = offer.efforts?.length ? { efforts: offer.efforts, defaultEffort: offer.defaultEffort } : {};
    const row = {
      id: offer.model,
      name,
      shortName: name,
      included: note(offer.tier, offer.more),
      ...levels,
    } as unknown as M;
    const entry = led.get(id) ?? ({ id, name: offer.provider, mark: id, pickable: true, models: [] } as unknown as E);
    led.set(id, { ...entry, models: [...entry.models.filter((model) => model.id !== offer.model), row] });
  }
  const rest = entries
    .filter((entry) => !led.has(entry.id))
    .map((entry) => {
      const own = new Set(runs.filter((offer) => offer.agent === entry.id).map((offer) => offer.model));
      if (!entry.models.some((model) => own.has(model.id))) return entry;
      return {
        ...entry,
        models: entry.models.filter((model) => !own.has(model.id)),
        ...(entry.top ? { top: entry.top.filter((id) => !own.has(id)) } : {}),
        ...(entry.topModels ? { topModels: entry.topModels.filter((id) => !own.has(id)) } : {}),
      };
    });
  return [...led.values(), ...rest];
}

/// The plan's included model leads whatever order the rest took (Austin, 2026-12-05: "particle harness is up at the
/// top for the ones that are set up if users select cloud machines").
export function includedFirst<T extends { included?: string }>(shown: readonly T[], more: readonly T[]) {
  const led = [...shown, ...more].filter((choice) => choice.included);
  if (led.length === 0) return { shown: [...shown], more: [...more] };
  return {
    shown: [...led, ...shown.filter((choice) => !choice.included)],
    more: more.filter((choice) => !choice.included),
  };
}

/// Whether the included model is what a new Cloud chat starts on before the person picked anything: only when the
/// backend says so (`preselect`), the person has no model login of their own for any agent, and no pick is held on
/// this page. `ownLogin` undefined (not known yet) never preselects.
export function includedPreselected(
  offer: IncludedOffer | undefined,
  ownLogin: boolean | undefined,
  held: { harness: string; model?: string } | undefined,
): boolean {
  return !!offer?.preselect && ownLogin === false && !held;
}

/// Whether `cloud.setup.state`'s answer says the person has a model login serving Cloud for any agent; undefined
/// when it does not say.
export function ownCloudLogin(answer: unknown): boolean | undefined {
  const families = record(record(answer)?.families);
  if (!families) return undefined;
  const values = Object.values(families).filter((value): value is boolean => typeof value === "boolean");
  return values.length === 0 ? undefined : values.some(Boolean);
}

/// The bridge, as the pane reaches it (App.tsx gives it; a test gives a fake). `ask` sets `cloud_inference` to
/// `value` on a session nobody sees and answers the bridge's whole reply; `pressed` is a ticket taken at a press.
export type InferenceBridge = {
  ask(value: string, pressed?: string): Promise<unknown>;
  ticket(value: string): Promise<string | undefined>;
};

export type ConsentAsk = {
  tiers: InferenceTiers;
  /// The agreement is recorded.
  onAgreed?(tiers: InferenceTiers | undefined): void;
  /// "Not now", Escape or a press outside.
  onClosed?(): void;
};

export class CloudInferenceStore {
  private tiers: InferenceTiers | undefined;
  private asked: ConsentAsk | undefined;
  private bridge: InferenceBridge | undefined;
  private reading: Promise<InferenceTiers | undefined> | undefined;
  private failures = 0;
  private readonly listeners = new Set<() => void>();

  readonly subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  };
  readonly get = () => this.tiers;
  readonly consent = () => this.asked;

  private changed() {
    for (const listener of [...this.listeners]) listener();
  }
  connect(bridge: InferenceBridge | undefined) {
    this.bridge = bridge;
  }
  /// Takes the status from a bridge answer or `_meta`; true when it carried one.
  hear(answer: unknown): boolean {
    const tiers = cloudInferenceOf(answer);
    if (!tiers) return false;
    this.tiers = tiers;
    this.changed();
    return true;
  }
  /// Asks the bridge for the status. The host lets the ask through on a press (Cloud picked, the picker opened, a
  /// card's button); with none it is refused and the store keeps what it had.
  /// An ask that failed twice running (a bridge that does not know the option) is not made again by itself:
  /// each ask is a session of the bridge's. `force`: the person asked (a button), so it is always made.
  refresh(force = false): Promise<InferenceTiers | undefined> {
    const bridge = this.bridge;
    if (!bridge || (!force && this.failures >= 2)) return Promise.resolve(this.tiers);
    this.reading ??= bridge
      .ask("status")
      .then(
        (answer) => {
          this.failures = this.hear(answer) ? 0 : this.failures + 1;
        },
        () => {
          this.failures += 1;
        },
      )
      .then(() => {
        this.reading = undefined;
        return this.tiers;
      });
    return this.reading;
  }
  /// The consent sheet's port: tickets at the press, the option set on a session nobody sees, the new status kept.
  port(): ConsentPort {
    return {
      ticket: (_configId, value) => this.bridge?.ticket(value) ?? Promise.resolve(undefined),
      set: async (_configId, value, to) => {
        // l10n-allow: never shown (the sheet says its own words).
        if (!this.bridge) throw new Error("no bridge");
        const answer = await this.bridge.ask(value, to.ticket);
        this.hear(answer);
        return { inference: cloudInferenceOf(answer) };
      },
    };
  }
  /// Opens the consent sheet for what the backend last said, reading it first when nothing is known. Answers
  /// "shown", "agreed" (nothing to ask: `onAgreed` ran) or "unavailable" (the mode is not offered: nothing shows).
  /// "unknown": the backend's answer could not be read (no press to ask with): nothing shows, and the caller keeps
  /// a button whose press asks again.
  async askConsent(ask: Omit<ConsentAsk, "tiers"> = {}): Promise<"shown" | "agreed" | "unavailable" | "unknown"> {
    // Always a fresh read: an agreement made elsewhere (Settings, another window) must not be asked again.
    const tiers = (await this.refresh(true)) ?? this.tiers;
    if (!tiers) return "unknown";
    const view = consentView(tiers);
    if (!view.show) {
      if (view.reason === "agreed") ask.onAgreed?.(tiers);
      return view.reason;
    }
    this.asked = { ...ask, tiers: tiers! };
    this.changed();
    return "shown";
  }
  /// What the start card's consent does with the answer (App.tsx gives it while the card shows): the card's own
  /// Review button and the app's first ask both go through `reviewForStart`.
  private startHandlers: (Omit<ConsentAsk, "tiers"> & { onUnavailable?(): void }) | undefined;
  setStartHandlers(handlers: (Omit<ConsentAsk, "tiers"> & { onUnavailable?(): void }) | undefined) {
    this.startHandlers = handlers;
  }
  async reviewForStart(): Promise<"shown" | "agreed" | "unavailable" | "unknown"> {
    const handlers = this.startHandlers;
    const outcome = await this.askConsent(handlers ?? {});
    if (outcome === "unavailable") handlers?.onUnavailable?.();
    return outcome;
  }
  /// The sheet closed: by its "Not now" (`agreed` undefined) or with the agreement recorded.
  closeConsent(agreed?: { tiers: InferenceTiers | undefined }) {
    const asked = this.asked;
    if (!asked) return;
    this.asked = undefined;
    this.changed();
    if (agreed) asked.onAgreed?.(agreed.tiers ?? this.tiers);
    else asked.onClosed?.();
  }
  /// Turns shared-data mode off at once, on the person's press (the ticket is taken before anything is awaited).
  async revoke(): Promise<InferenceTiers | undefined> {
    const bridge = this.bridge;
    // l10n-allow: never shown.
    if (!bridge) throw new Error("no bridge");
    const ticket = await bridge.ticket("revoke");
    this.hear(await bridge.ask("revoke", ticket));
    return this.tiers;
  }
  /// A team admin's switch: the mode on or off for the whole team.
  async team(on: boolean): Promise<InferenceTiers | undefined> {
    const bridge = this.bridge;
    // l10n-allow: never shown.
    if (!bridge) throw new Error("no bridge");
    const value = on ? "team:on" : "team:off";
    const ticket = await bridge.ticket(value);
    this.hear(await bridge.ask(value, ticket));
    return this.tiers;
  }
  /// A checkout page for credits, when the backend sells them here: the bridge answers
  /// `_meta["cmux.cloud"].checkout.url` to `cloud_inference checkout`. Rejects when it does not (today's
  /// bridge refuses the value: purchases are not available here).
  /// `kind`: only what an older backend still names; credits are one balance.
  async checkout(kind?: "inference" | "machine_minutes"): Promise<string> {
    const bridge = this.bridge;
    // l10n-allow: never shown (the card says its own words).
    if (!bridge) throw new Error("no bridge");
    const answer = record(await bridge.ask(kind ? `checkout:${kind}` : "checkout"));
    const cloud = record((record(answer?._meta) ?? answer)?.["cmux.cloud"]);
    const url = record(cloud?.checkout)?.url;
    // Only a web page over TLS is ever handed to the host to open.
    // l10n-allow: never shown.
    if (typeof url !== "string" || !/^https:\/\//i.test(url)) throw new Error("no checkout");
    return url;
  }
  resetForTests() {
    this.tiers = undefined;
    this.asked = undefined;
    this.bridge = undefined;
    this.reading = undefined;
    this.failures = 0;
    this.startHandlers = undefined;
    this.changed();
  }
}

/// The page's one store.
export const cloudInference = new CloudInferenceStore();
export { CLOUD_INFERENCE_OPTION };

export function useCloudInference(store: CloudInferenceStore = cloudInference): InferenceTiers | undefined {
  return useSyncExternalStore(store.subscribe, store.get, store.get);
}
export function useInferenceConsentAsk(store: CloudInferenceStore = cloudInference): ConsentAsk | undefined {
  return useSyncExternalStore(store.subscribe, store.consent, store.consent);
}
