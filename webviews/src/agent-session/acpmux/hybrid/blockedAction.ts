import { callNative } from "../callNative";
import { CLOUD_PLAN_IDS } from "../cloudPlans";
import { translate } from "../i18n";
import { errorMessage } from "../transportErrors";
import type { PlaceKeep } from "../place/placeModel";
import type { HybridBlockedWhy } from "./hybridModel";

/// A blocked control's click: Signed Out opens Sign In (the pane's `palette.auth.signIn`, a connect action). The other
/// reasons have no action wired yet, so their click does nothing.
export function blockedAction(why: HybridBlockedWhy): void {
  if (why === "signed-out") void callNative("action.run", { id: "palette.auth.signIn" }).catch(() => undefined);
}

/// The way into Cloud from a closed gate (Session Info's machine row): Signed Out signs in; No Plan opens the smallest
/// plan's checkout in the browser (`cloud.plan.subscribe`, the pricing card's Subscribe). A refusal is said in `say`.
export function gateAction(why: "signed-out" | "no-plan", say?: (text: string) => void): void {
  if (why === "signed-out") {
    blockedAction(why);
    return;
  }
  void callNative("cloud.plan.subscribe", { plan: CLOUD_PLAN_IDS[0] }).catch((error: unknown) =>
    say?.(errorMessage(error).trim() || translate("cloudStart.plans.subscribeFailed")),
  );
}

/// What choosing Hybrid again asks for: Keep Running off when it is on (lit or waiting), else on. A slept chat's click
/// always turns it on (its tooltip says so).
export function nextPriority(keep: PlaceKeep, why?: HybridBlockedWhy): "high" | "normal" {
  return why === "slept" || keep.priority !== "high" ? "high" : "normal";
}
