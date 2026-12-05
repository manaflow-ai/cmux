// A Cloud plan limit's card body (cloudLimit.ts): how much is used and when it resets, then the ways past it.
// Upgrade goes through the pricing card's own path (`cloud.plan.subscribe`, cloudPlanSubscribe.ts): back from the
// checkout with the plan on, the held start goes again by itself. Buy credits and Manage billing open the account's
// billing page, and Use my own login opens Settings > Cloud; each is the app's action, run on the person's click
// (the host refuses one page script made). After those, Retry sends the same start again.
import { useState } from "react";
import { useCloudPlan } from "./cloudMachines";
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
import { postNative } from "./native";
import { errorMessage } from "./transportErrors";

/// The app actions behind the card's buttons (AgentPaneModel+Actions.swift): the billing page for credits and for
/// the cap, Settings > Cloud for the person's own model login.
export const CLOUD_LIMIT_APP_ACTIONS = {
  // The data-sharing switch lives in Settings > Cloud; the person turns it off there and sends again.
  "switch-zdr": "openSettings",
  // Shared-data mode is agreed to on its own popup; until a chat can raise it, the switch is in Settings > Cloud.
  "switch-retained": "openSettings",
  "buy-credits": "billing.addCredits",
  "manage-billing": "billing.openPortal",
  "own-login": "openSettings",
} as const;
type AppAction = keyof typeof CLOUD_LIMIT_APP_ACTIONS;

/// Runs one of the card's app actions; rejects with the host's words when it ran nothing.
export type CloudLimitHandlers = { run(action: AppAction, limit: CloudLimit): Promise<unknown> };

const appHandlers: CloudLimitHandlers = {
  run: (action, limit) =>
    postNative("action.run", {
      id: CLOUD_LIMIT_APP_ACTIONS[action],
      // Which credits the person came for; the app opens the same page either way.
      ...(action === "buy-credits" && limit.credits ? { kind: limit.credits.kind } : {}),
    }),
};

const LABEL: Record<
  Exclude<CloudLimitAction, "upgrade" | "run-here" | "retry">,
  | "cloudLimit.switchZdr"
  | "cloudLimit.switchRetained"
  | "cloudLimit.switchRetainedTimes"
  | "cloudLimit.buyCredits"
  | "cloudLimit.manageBilling"
  | "cloudLimit.ownLogin"
> = {
  "switch-zdr": "cloudLimit.switchZdr",
  "switch-retained": "cloudLimit.switchRetained",
  "buy-credits": "cloudLimit.buyCredits",
  "manage-billing": "cloudLimit.manageBilling",
  "own-login": "cloudLimit.ownLogin",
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
  // A refusal that names no plan takes the account's own: the upgrade is the next plan above it. A spend cap is
  // the team's setting, which no plan lifts.
  const own = isCloudPlanId(plan.id) ? plan.id : undefined;
  const upgradeTo = said.upgradeTo ?? (said.kind === "spend_cap" || said.plan ? undefined : cloudPlanAbove(own));
  const limit: CloudLimit = upgradeTo ? { ...said, upgradeTo } : said;
  const actions = cloudLimitActions(limit, { runHere: onRunHere !== undefined, retry: onRetry !== undefined });
  const words = cloudLimitWords(limit, t, language);
  const fraction = cloudLimitFraction(limit);
  const lead = actions[0];
  const times = cloudLimitMultiple(limit, language);
  const run = (action: AppAction) => {
    if (busy) return;
    setBusy(action);
    setFailed(undefined);
    handlers.run(action, limit).then(
      () => setBusy(undefined),
      (error: unknown) => {
        setBusy(undefined);
        setFailed(errorMessage(error).trim() || t("composer.offloadNotRun", { action: t(LABEL[action]) }));
      },
    );
  };
  return (
    <>
      {(words.used || words.resets) && (
        <p className="acpmux-cloud-start__failure-next" data-cloud-limit={limit.kind}>
          {fraction !== undefined && (
            <meter className="acpmux-cloud-limit__meter" min={0} max={1} value={fraction} aria-label={words.used} />
          )}{" "}
          {[words.used, words.resets].filter(Boolean).join(" ")}
        </p>
      )}
      <span className="acpmux-cloud-ask__actions" data-cloud-limit-actions={limit.kind}>
        {actions.map((action) => {
          const role = action === lead ? { "data-role": "default" } : {};
          if (action === "upgrade" && limit.upgradeTo) {
            const target = limit.upgradeTo;
            return (
              <button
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
              </button>
            );
          }
          if (action === "run-here")
            return (
              <button
                key={action}
                type="button"
                className="acpmux-cloud-ask__button"
                data-action="run-here"
                {...role}
                onClick={() => onRunHere?.()}
              >
                {runHereLabel}
              </button>
            );
          if (action === "retry")
            return (
              <button
                key={action}
                type="button"
                className="acpmux-cloud-ask__button acpmux-cloud-start__retry"
                data-action="retry"
                {...role}
                onClick={() => onRetry?.()}
              >
                {/* retry-prompt-ok: Retry sends the start prompt again and starts a billed Cloud machine. */}
                {t("retry.action")}
              </button>
            );
          if (action === "upgrade") return null;
          return (
            <button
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
                : t(LABEL[action])}
            </button>
          );
        })}
        {onDismiss && (
          <button type="button" className="acpmux-cloud-ask__button" data-action="dismiss" onClick={() => onDismiss()}>
            {t("harness.notNow")}
          </button>
        )}
      </span>
      {(subscriber.state.error || failed) && (
        <output className="acpmux-cloud-start__status" data-limit-error="true">
          {subscriber.state.error ?? failed}
        </output>
      )}
    </>
  );
}
