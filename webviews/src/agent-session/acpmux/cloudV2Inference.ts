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

/// The included model a Cloud picker lists first: the offer's lowest rank that names its agent and model.
export type IncludedOffer = {
  id: string;
  agent: string;
  model: string;
  name: string;
  provider: string;
  tier: "zdr" | "retained";
  /// The default only for a person with no model login of their own.
  preselect: boolean;
};
export function includedOffer(tiers: InferenceTiers | undefined): IncludedOffer | undefined {
  if (!tiers || tiers.state === "unavailable") return undefined;
  const first = [...(tiers.offer ?? [])]
    .filter((entry) => entry.agent && entry.model && entry.name)
    .sort((left, right) => left.rank - right.rank)[0];
  if (!first) return undefined;
  return {
    id: first.id,
    agent: first.agent!,
    model: first.model!,
    name: first.name,
    provider: first.provider,
    tier: first.tier,
    preselect: first.preselect === "no_login",
  };
}

/// The row's second line: the plan covers it, and which data tier it runs in.
export const includedNoteKey = (tier: "zdr" | "retained"): StringKey =>
  tier === "retained" ? "cloudIncluded.noteShared" : "cloudIncluded.noteZdr";

/// Whether picking `offer` must ask first: a shared-data model the person has not agreed to (or whose team has it off).
export function includedNeedsConsent(tiers: InferenceTiers | undefined, offer: IncludedOffer | undefined): boolean {
  return offer?.tier === "retained" && consentView(tiers).show;
}

type PickerModel = { id: string; name?: string; shortName?: string; included?: string };
type PickerEntry<M> = { id: string; models: M[]; top?: readonly string[]; topModels?: readonly string[] };

/// The Cloud picker's entries with the included model listed first: its agent's entry leads, and its row leads that
/// entry's models, named as the backend names it with `note` beside it. An agent the picker does not list changes
/// nothing (the offer is the machine's agent's; no entry is made up for it).
export function withIncludedOffer<M extends PickerModel, E extends PickerEntry<M>>(
  entries: readonly E[],
  offer: IncludedOffer | undefined,
  note: string,
): E[] {
  if (!offer) return [...entries];
  const at = entries.findIndex((entry) => entry.id === offer.agent);
  if (at < 0) return [...entries];
  const entry = entries[at]!;
  const row = {
    ...entry.models.find((model) => model.id === offer.model),
    id: offer.model,
    name: offer.name,
    shortName: offer.name,
    included: note,
  } as M;
  const led: E = {
    ...entry,
    models: [row, ...entry.models.filter((model) => model.id !== offer.model)],
    ...(entry.top ? { top: [offer.model, ...entry.top.filter((id) => id !== offer.model)] } : {}),
    ...(entry.topModels ? { topModels: [offer.model, ...entry.topModels.filter((id) => id !== offer.model)] } : {}),
  };
  return [led, ...entries.filter((_, index) => index !== at)];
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
