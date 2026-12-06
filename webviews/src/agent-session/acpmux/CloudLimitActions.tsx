// A Cloud plan limit's card body (cloudLimit.ts): how much is used and when it resets, then the ways past it.
// Upgrade goes through the pricing card's own path (`cloud.plan.subscribe`, cloudPlanSubscribe.ts): back from the
// checkout with the plan on, the held start goes again by itself. The data-tier switches act here: shared-data mode
// opens its consent sheet (InferenceConsentDialog.tsx), zero data retention turns shared-data off at once. Buy
// credits opens the checkout page the backend names, or says purchases are not available here. Manage billing opens
// Settings > Accounts > Billing; Use my own login opens Settings > Cloud. After one of them changed something, Retry
// leads the row and sends the same start again.
import { useState } from "react";
import { callChipHost } from "./chips/host";
import { useCloudPlan } from "./cloudMachines";
import { cloudInference, type CloudInferenceStore } from "./cloudV2Inference";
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
import { translate, usePaneLanguage, useT } from "./i18n";
import { settingsLink } from "./links";
import { errorMessage } from "./transportErrors";

/// Where each of the card's own buttons goes: a page of Settings, opened by the app from the person's click on a
/// link in this build's scheme (links.ts), as Set up Cloud does. Credits and the cap are on Settings > Accounts >
/// Billing (the packs for sale, the wallets, Manage Billing); the person's own model login and the data-tier switch
/// are on Settings > Cloud. No money moves from the chat: the checkout opens from the billing card.
export const CLOUD_LIMIT_SETTINGS = {
  "switch-zdr": "cloud",
  "switch-retained": "cloud",
  "buy-credits": "accounts",
  "manage-billing": "accounts",
  "own-login": "cloud",
} as const;
type AppAction = keyof typeof CLOUD_LIMIT_SETTINGS;

/// Runs one of the card's own buttons; rejects with words when nothing opened. `changed`: the button changed what
/// refused the start (the mode switched, a checkout opened), so the card leads with Retry.
export type CloudLimitHandlers = {
  run(action: AppAction, limit: CloudLimit): Promise<{ changed?: boolean } | unknown>;
};

const openSettings = (action: AppAction) => {
  const link = document.createElement("a");
  link.href = settingsLink(CLOUD_LIMIT_SETTINGS[action]);
  link.click();
};

/// The app's own buttons. `store`: included inference as the page knows it (cloudV2Inference.ts); `openURL`: the
/// host's way to open a web page (the sign-in pages' own).
export function cloudLimitAppHandlers(
  store: CloudInferenceStore = cloudInference,
  openURL: (url: string) => void = (url) => void callChipHost("browser.openIn", { url, browserId: "cmux" }),
  settings: (action: AppAction) => void = openSettings,
): CloudLimitHandlers {
  return {
    run: async (action, limit) => {
      if (action === "switch-retained") {
        // The sheet asks first; the mode is on only once the person agreed in it.
        const outcome = await new Promise<string>((resolve) => {
          void store
            .askConsent({ onAgreed: () => resolve("agreed"), onClosed: () => resolve("closed") })
            .then((said) => said !== "shown" && said !== "agreed" && resolve(said));
        });
        if (outcome === "agreed") return { changed: true };
        // Nothing the page could read to ask with: Settings > Cloud has the same switch.
        if (outcome !== "closed") settings(action);
        return {};
      }
      if (action === "switch-zdr") {
        await store.revoke();
        return { changed: true };
      }
      if (action === "buy-credits") {
        const url = await store.checkout(limit.credits?.kind ?? "inference").catch(() => {
          throw new Error(translate("cloudLimit.purchasesUnavailable"));
        });
        openURL(url);
        return { changed: true };
      }
      settings(action);
      return {};
    },
  };
}
const appHandlers = cloudLimitAppHandlers();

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
