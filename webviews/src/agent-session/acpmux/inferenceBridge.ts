// Status is a read-only account operation. In particular, a local picker does not need to create a Cloud
// session, reserve a click, or have the Cloud machine feature enabled. Older hosts still use the bridge.
import { releaseFlagOn } from "../../experiments/releaseFlags";
import { cloudInferenceOf, type InferenceBridge } from "./cloudV2Inference";
import { type InferenceTiers, zdrTrialOf } from "./inferenceConsent";
import { postNative } from "./native";

type Native = <T>(method: string, params: Record<string, unknown>) => Promise<T>;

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
