// The Cloud start's plan-cap buttons, from the pane catalog (cloudPlan.upgrade / cloudPlan.runHere,
// the same titles as CmuxNextCloudUI's cloud.atCap.upgrade / cloud.atCap.runHere).
import { translateKey, type PaneLanguage } from "./i18n";

export type CloudPlanRecoveryLabels = { upgrade: string; runHere: string };

export function cloudPlanRecoveryLabels(language: PaneLanguage): CloudPlanRecoveryLabels {
  return {
    upgrade: translateKey("cloudPlan.upgrade", {}, language),
    runHere: translateKey("cloudPlan.runHere", {}, language),
  };
}
