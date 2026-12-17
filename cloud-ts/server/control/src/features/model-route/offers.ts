import type { IncludedModels, InferenceRetention, InferenceStatus } from "@cloud-ts/protocol/ext/model-route";

type Included = Exclude<IncludedModels, { state: "unavailable" }>;
type Offer = Exclude<InferenceStatus, { state: "unavailable" }>["offer"][number];

/** Who people read a catalog model as coming from: its vendor part, named (`particle-ai/particle-1` is Particle). */
const PROVIDER_NAMES: Readonly<Record<string, string>> = { "particle-ai": "Particle", anthropic: "Anthropic", deepseek: "DeepSeek", moonshotai: "Moonshot AI", openai: "OpenAI" };
const providerOf = (model: string) => {
  const vendor = model.split("/")[0] ?? "";
  return Object.hasOwn(PROVIDER_NAMES, vendor) ? PROVIDER_NAMES[vendor]! : vendor;
};

/** A deployment with only a shared-data credential has no ZDR default. Keep its offered model for agent aliases too. */
export function routerDefault(included: Included): string | undefined {
  if (included.state !== "included") return undefined;
  if (included.default_model && included.models.some((m) => m.id === included.default_model)) return included.default_model;
  if (included.plan === "free") return included.models[0]?.id;
  if (included.models.some((m) => m.id === "deepseek/deepseek-v4-pro")) return undefined;
  return included.models.find((m) => m.via === "Particle")?.id;
}

/**
 * The platform decides which models can run in each tier. Its free flag describes shared-data pricing, even for
 * a paid account. Only a free plan without a trial needs consent to start a dual-route model without spending.
 */
export function includedOffers(included: Included, retention: InferenceRetention | null, preferred: string): Offer[] {
  if (included.state !== "included") return [];
  const shared = new Set(retention?.available ? retention.models.map((m) => m.id) : []);
  const freePlan = included.plan === "free";
  const trial = included.zdr_trial ?? retention?.zdr_trial;
  const trialRemaining = (trial?.remaining ?? 0) > 0;
  const trialOn = freePlan && trialRemaining && !included.hardware_attestation_required && !retention?.hardware_attestation_required;
  const rows: Offer[] = [];
  for (const m of included.models) {
    // A legacy router names no provider. Its default is the only model the picker can identify.
    if (m.id !== preferred && !m.via) continue;
    const sharedHere = shared.has(m.id);
    // A current router explicitly says false where its default has a ZDR key but this person has no ZDR balance.
    const legacyZdr = m.id === included.default_model || (m.id === preferred && !sharedHere);
    // On Free, the router sets zdr for either a live trial or a credit balance. A trial still
    // waiting for device verification is not evidence that this account has prepaid credits.
    const prepaid = freePlan && !trialRemaining && m.zdr === true;
    const zdr = freePlan ? prepaid || (trialOn && (m.zdr ?? legacyZdr)) : (m.zdr ?? legacyZdr);
    const retained = sharedHere && (retention?.active || !zdr || (freePlan && !trialOn));
    if (!zdr && !retained) continue;
    const credits = prepaid && !retained;
    const provider = m.via ?? providerOf(m.id);
    let inferenceMode: Offer["inference_mode"];
    if (provider === "Particle") {
      if (retained && (freePlan || retention?.free)) inferenceMode = "free";
      if (!retained) inferenceMode = trialOn ? "free_zdr" : "zdr";
    }
    rows.push({
      id: `included:${m.id}`,
      agent: "claude",
      model: m.id,
      name: m.name,
      provider,
      tier: retained ? "retained" : "zdr",
      rank: 0,
      ...(credits ? { credits_required: true } : {}),
      ...(prepaid && retained && provider === "Particle" ? { prepaid_zdr: true } : {}),
      ...(inferenceMode ? { inference_mode: inferenceMode } : {}),
      ...(m.efforts?.length ? { efforts: [...m.efforts], default_effort: m.default_effort ?? m.efforts[0]! } : {}),
    });
  }
  // A prepaid-only model is always an explicit choice. Prefer a usable free model even if the configured
  // default is unavailable or needs a purchase. Other models keep their catalog order.
  const first = rows.find((m) => m.model === preferred && !m.credits_required) ?? rows.find((m) => !m.credits_required);
  if (first) {
    first.preselect = "no_login";
    rows.splice(rows.indexOf(first), 1);
    rows.unshift(first);
  }
  rows.forEach((row, rank) => { row.rank = rank; });
  return rows;
}
