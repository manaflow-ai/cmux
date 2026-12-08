// A Cloud plan limit's card body (cloudLimit.ts): how much is used and when it resets, then the ways past it.
// Upgrade goes through the pricing card's own path (`cloud.plan.subscribe`, cloudPlanSubscribe.ts): back from the
// checkout with the plan on, the held start goes again by itself. The data-tier switches act here: shared-data mode
// opens its consent sheet (InferenceConsentDialog.tsx), zero data retention turns shared-data off at once. Buy
// credits opens the checkout page the backend names, or says purchases are not available here. Manage billing opens
// Settings > Accounts > Billing; Use my own login opens Settings > Cloud. After one of them changed something, Retry
// leads the row and sends the same start again.
import { useState } from "react";
import { Button } from "../../ui/Button";
import { useCloudPlan } from "./cloudMachines";
import {
  cloudLimitAppHandlers,
  type CloudLimitAppAction as AppAction,
  type CloudLimitHandlers,
} from "./cloudLimitHandlers";
import {
  cloudLimitActions,
  cloudLimitFraction,
  cloudLimitMultiple,
  cloudLimitWords,
  cloudPlanAbove,
  type CloudLimit,
  type CloudLimitAction,
} from "./cloudLimit";
import { CLOUD_PLANS, isCloudPlanId } from "./cloudPlans";
import { useCloudPlanSubscribe, type CloudPlanSubscribeStore } from "./cloudPlanSubscribe";
import { usePaneLanguage, useT } from "./i18n";
import { errorMessage } from "./transportErrors";

const appHandlers = cloudLimitAppHandlers();

const LABEL: Record<
  Exclude<CloudLimitAction, "upgrade" | "run-here" | "retry">,
  | "cloudLimit.switchZdr"
  | "cloudLimit.switchRetained"
  | "cloudLimit.switchRetainedTimes"
  | "cloudLimit.buyCredits"
  | "cloudLimit.manageBilling"
  | "cloudLimit.ownLogin"
  | "cloudLimit.moveToTeam"
> = {
  "switch-zdr": "cloudLimit.switchZdr",
  "switch-retained": "cloudLimit.switchRetained",
  "buy-credits": "cloudLimit.buyCredits",
  "manage-billing": "cloudLimit.manageBilling",
  "own-login": "cloudLimit.ownLogin",
  "team-plan": "cloudLimit.moveToTeam",
};

export function CloudLimitActions({
  limit: said,
  planStore,
  handlers = appHandlers,
  onRunHere,
  onRetry,
  onDismiss,
  runHereLabel,
}: {
  limit: CloudLimit;
  planStore?: CloudPlanSubscribeStore;
  handlers?: CloudLimitHandlers;
  onRunHere?: () => void;
  onRetry?: () => void;
  onDismiss?: () => void;
  runHereLabel: string;
}) {
  const t = useT();
  const language = usePaneLanguage();
  const plan = useCloudPlan();
  const subscriber = useCloudPlanSubscribe(planStore);
  const [busy, setBusy] = useState<AppAction>();
  const [failed, setFailed] = useState<string>();
  /// One of the buttons changed what refused the start: Retry leads.
  const [changed, setChanged] = useState(false);
  // A refusal that names no plan takes the account's own: the upgrade is the next plan above it. A spend cap is
  // the team's setting, which no plan lifts.
  const own = isCloudPlanId(plan.id) ? plan.id : undefined;
  const upgradeTo = said.upgradeTo ?? (said.kind === "spend_cap" || said.plan ? undefined : cloudPlanAbove(own));
  const limit: CloudLimit = upgradeTo ? { ...said, upgradeTo } : said;
  const offered = cloudLimitActions(limit, { runHere: onRunHere !== undefined, retry: onRetry !== undefined });
  const actions =
    changed && offered.includes("retry") ? ["retry" as const, ...offered.filter((a) => a !== "retry")] : offered;
  const words = cloudLimitWords(limit, t, language);
  const fraction = cloudLimitFraction(limit);
  const lead = actions[0];
  const times = cloudLimitMultiple(limit, language);
  const run = (action: AppAction) => {
    if (busy) return;
    setBusy(action);
    setFailed(undefined);
    handlers.run(action, limit).then(
      (result) => {
        setBusy(undefined);
        if ((result as { changed?: boolean } | undefined)?.changed) setChanged(true);
      },
      (error: unknown) => {
        setBusy(undefined);
        setFailed(errorMessage(error).trim() || t("composer.offloadNotRun", { action: t(LABEL[action]) }));
      },
    );
  };
  return (
    <>
      {(words.used || words.resets || words.window || words.scope || words.credits) && (
        <p className="acpmux-cloud-start__failure-next" data-cloud-limit={limit.kind}>
          {fraction !== undefined && (
            <meter className="acpmux-cloud-limit__meter" min={0} max={1} value={fraction} aria-label={words.used} />
          )}{" "}
          {[words.window, words.used, words.resets, words.scope, words.credits].filter(Boolean).join(" ")}
        </p>
      )}
      <span className="acpmux-cloud-ask__actions" data-cloud-limit-actions={limit.kind}>
        {actions.map((action) => {
          const role = action === lead ? { "data-role": "default" } : {};
          if (action === "upgrade" && limit.upgradeTo) {
            const target = limit.upgradeTo;
            return (
              <Button
                bare
                key={action}
                type="button"
                className="acpmux-cloud-ask__button"
                data-action="upgrade"
                data-plan={target}
                {...role}
                disabled={subscriber.state.pending !== undefined}
                aria-busy={subscriber.state.pending === target}
                // Back from the checkout with that plan on, the held start goes again by itself (the store's onReady).
                onClick={() => subscriber.start(target, (view) => view.state === "active" && view.id === target)}
              >
                {t("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[target].name })}
              </Button>
            );
          }
          if (action === "run-here")
            return (
              <Button
                bare
                key={action}
                type="button"
                className="acpmux-cloud-ask__button"
                data-action="run-here"
                {...role}
                onClick={() => onRunHere?.()}
              >
                {runHereLabel}
              </Button>
            );
          if (action === "retry")
            return (
              <Button
                bare
                key={action}
                type="button"
                className="acpmux-cloud-ask__button acpmux-cloud-start__retry"
                data-action="retry"
                {...role}
                onClick={() => onRetry?.()}
              >
                {/* retry-prompt-ok: Retry sends the start prompt again and starts a billed Cloud machine. */}
                {t("retry.action")}
              </Button>
            );
          if (action === "upgrade") return null;
          return (
            <Button
              bare
              key={action}
              type="button"
              className="acpmux-cloud-ask__button"
              data-action={action}
              {...role}
              disabled={busy !== undefined}
              aria-busy={busy === action}
              onClick={() => run(action)}
            >
              {action === "switch-retained" && times
                ? t("cloudLimit.switchRetainedTimes", { times })
                : action === "team-plan" && limit.teamPlan === "seat"
                  ? t("cloudLimit.addSeat")
                  : t(LABEL[action])}
            </Button>
          );
        })}
        {onDismiss && (
          <Button
            bare
            type="button"
            className="acpmux-cloud-ask__button"
            data-action="dismiss"
            onClick={() => onDismiss()}
          >
            {t("harness.notNow")}
          </Button>
        )}
      </span>
      {/* Credits would lift this limit, and this backend sells none: said, never a button that does nothing. */}
      {limit.credits && !limit.credits.canBuy && !failed && (
        <output className="acpmux-cloud-start__status" data-limit-no-purchase="true">
          {t("cloudLimit.purchasesUnavailable")}
        </output>
      )}
      {changed && !failed && (
        <output className="acpmux-cloud-start__status" data-limit-changed="true">
          {t(onRetry ? "cloudLimit.changedRetry" : "cloudLimit.changedSend")}
        </output>
      )}
      {(subscriber.state.error || failed) && (
        <output className="acpmux-cloud-start__status" data-limit-error="true">
          {subscriber.state.error ?? failed}
        </output>
      )}
    </>
  );
}
