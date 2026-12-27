// Status is a read-only account operation. In particular, a local picker does not need to create a Cloud
// session, reserve a click, or have the Cloud machine feature enabled. Older hosts still use the bridge.
import { releaseFlagOn } from "../../experiments/releaseFlags";
import {
  cloudInference,
  cloudInferenceOf,
  type ConsentAsk,
  type IncludedOffer,
  type InferenceBridge,
} from "./cloudV2Inference";
import { consentView, type InferenceTiers, zdrTrialOf } from "./inferenceConsent";
import { openModelSettings } from "./links";
import { postNative } from "./native";

type Native = <T>(method: string, params: Record<string, unknown>) => Promise<T>;

// Read on the click. Even the current model may need a new agreement after revocation.
export function awaitsModelConsent(model: Pick<IncludedOffer, "inferenceMode">): boolean {
  return model.inferenceMode === "free" && cloudInference.get()?.retention?.active !== true;
}

// The pane redeems consent tickets on cloud-v2. On a Mac without that harness,
// Settings can record the person's choice directly. Don't carry a pick or send
// across that page change. Members who need an admin still get the explainer.
export function requestModelConsent({
  localWithoutBridge,
  ...ask
}: Omit<ConsentAsk, "tiers"> & { localWithoutBridge: boolean }) {
  if (localWithoutBridge) {
    const view = consentView(cloudInference.get());
    if (!view.show) return;
    if (view.canAgree) {
      if (cloudInference.beginSettingsConsent()) openModelSettings();
      return;
    }
  }
  void cloudInference.askConsent(ask);
}

function needsVerification(tiers: InferenceTiers): boolean {
  const { included, retention } = tiers;
  return (
    (included?.hardware_attestation_required === true || retention?.hardware_attestation_required === true) &&
    (retention?.active === true || (zdrTrialOf(tiers)?.remaining ?? 0) > 0)
  );
}

export function inferenceBridge(legacy: InferenceBridge, native: Native = postNative): InferenceBridge {
  const read = async () => {
    const inference = await native<InferenceTiers>("cloud.inference.status", {});
    const answer = { "cmux.cloud": { inference } };
    if (!cloudInferenceOf(answer)) throw new Error(""); // l10n-allow: use the legacy status bridge.
    return answer;
  };
  let verifying: Promise<boolean> | undefined;
  return {
    ticket: legacy.ticket,
    async ask(value, pressed) {
      if (!releaseFlagOn("particleInferenceRelease")) return;
      const answer =
        value === "status" ? await read().catch(() => legacy.ask(value, pressed)) : await legacy.ask(value, pressed);
      if (value !== "status" && value !== "agree" && value !== "agree:team") return answer;
      const tiers = cloudInferenceOf(answer);
      if (!tiers || !needsVerification(tiers)) return answer;
      // A failed attestation never promotes a row to ZDR or switches the account to sharing. The server
      // decides eligibility again on the next read. Other agents and paid ZDR never wait for this operation.
      verifying ??= native<{ verified: boolean }>("cloud.inference.verify", {})
        .then(
          (result) => result?.verified === true,
          () => false,
        )
        .finally(() => {
          verifying = undefined;
        });
      if (!(await verifying)) return answer;
      return read().catch(() => answer);
    },
  };
}
