// A Cloud plan limit (cloudLimit.ts), as one line in the chat and a sheet over it: what was hit, how much is used
// and when it resets, then the ways past it. The sheet is the shared-data ask's own (InferenceConsentDialog.tsx:
// title, muted text, the choices), so the two read as one family (Austin, 2026-12-06: "standardize it with the other
// modal with the zdr stuff"). Upgrade goes through the pricing card's own path (`cloud.plan.subscribe`,
// cloudPlanSubscribe.ts): back from the checkout with the plan on, the held start goes again by itself. The
// data-tier switches act here: shared-data mode opens its consent sheet, zero data retention turns shared-data off
// at once. Buy credits opens the checkout page the backend names and is offered only where credits are sold. Manage
// billing opens Settings > Accounts > Billing; the own-account button opens Settings > Cloud. After one of them
// changed something, Retry leads and sends the same start again.
import { useState } from "react";
import { Dialog, DialogDescription, DialogTitle } from "../../ui/Dialog";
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
import "./inferenceConsent.css";

const appHandlers = cloudLimitAppHandlers();

/// The limits whose sheet the person closed, for this page's life.
const seen = new Set<string>();
/** Tests only: every limit opens its sheet again. */
export const resetCloudLimitSheetsForTest = () => seen.clear();

const LABEL: Record<
  Exclude<CloudLimitAction, "upgrade" | "run-here" | "retry">,
  | "cloudLimit.switchZdr"
  | "cloudLimit.switchRetained"
  | "cloudLimit.switchRetainedTimes"
  | "cloudLimit.buyCredits"
  | "cloudLimit.manageBilling"
  | "cloudLimit.ownAccount"
  | "cloudLimit.moveToTeam"
> = {
  "switch-zdr": "cloudLimit.switchZdr",
  "switch-retained": "cloudLimit.switchRetained",
  "buy-credits": "cloudLimit.buyCredits",
  "manage-billing": "cloudLimit.manageBilling",
  "own-login": "cloudLimit.ownAccount",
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
  // The sheet opens by itself once for a limit; after it was closed, the chat's line reopens it (and a remount,
  // on coming back to the chat, does not put it in front again).
  const seenKey = `${said.kind}:${said.windowHours ?? ""}:${said.resetsAt ?? ""}`;
  const [open, setOpen] = useState(() => !seen.has(seenKey));
  const run = (action: AppAction) => {
    if (busy) return;
    setBusy(action);
    setFailed(undefined);
    handlers.run(action, limit).then(
      (result) => {
        setBusy(undefined);
        // Back from the shared-data ask, agreed or not: the sheet is in front again, with Retry leading if agreed.
        if (action === "switch-retained") setOpen(true);
        if ((result as { changed?: boolean } | undefined)?.changed) setChanged(true);
      },
      (error: unknown) => {
        setBusy(undefined);
        if (action === "switch-retained") setOpen(true);
        setFailed(errorMessage(error).trim() || t("composer.offloadNotRun", { action: t(LABEL[action]) }));
      },
    );
  };
  const close = () => {
    seen.add(seenKey);
    setOpen(false);
  };
  // These hand over to another surface (the consent sheet, Settings, this Mac, the start again): the sheet steps
  // aside for it. Upgrade, credits and the zero-data-retention switch answer in the sheet itself.
  const leaves = (action: CloudLimitAction) =>
    action === "switch-retained" ||
    action === "own-login" ||
    action === "manage-billing" ||
    action === "team-plan" ||
    action === "retry" ||
    action === "run-here";
  const variant = (action: CloudLimitAction) => (action === lead ? "solid" : "subtle");
  const status = (
    <>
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
  return (
    <>
      {/* In the chat: what was hit in one line, and the way back to the sheet. The sheet opens by itself the first
          time a limit is shown; closing it leaves this line, so the ways on are never lost. */}
      <strong className="acpmux-cloud-limit__title" data-cloud-limit-title={limit.kind}>
        {words.headline}
      </strong>
      <span className="acpmux-cloud-ask__actions" data-cloud-limit-line={limit.kind}>
        <button
          type="button"
          className="acpmux-cloud-ask__button"
          data-action="options"
          data-role="default"
          onClick={() => setOpen(true)}
        >
          {t("cloudLimit.options")}
        </button>
        {onDismiss && (
          <button type="button" className="acpmux-cloud-ask__button" data-action="dismiss" onClick={() => onDismiss()}>
            {t("message.dismiss")}
          </button>
        )}
      </span>
      {!open && status}
      {/* The same sheet as the shared-data ask (InferenceConsentDialog.tsx): a title, muted text, then the choices. */}
      <Dialog
        open={open}
        onOpenChange={(next) => {
          if (!next) close();
        }}
        className="ui-glass ui-glass-floats acpmux-inference-consent acpmux-cloud-limit-sheet"
      >
        <DialogTitle>{words.headline}</DialogTitle>
        {words.hint && (
          <DialogDescription>
            <span data-cloud-limit-hint={limit.kind}>{words.hint}</span>
          </DialogDescription>
        )}
        {(words.used || words.resets || words.window || words.scope || words.credits) && (
          <div className="acpmux-cloud-limit-sheet__usage" data-cloud-limit={limit.kind}>
            {fraction !== undefined && (
              <meter className="acpmux-cloud-limit__meter" min={0} max={1} value={fraction} aria-label={words.used} />
            )}
            <p className="acpmux-cloud-limit-sheet__numbers">
              <span>{[words.window, words.used].filter(Boolean).join(" ")}</span>
              {words.resets && <span>{words.resets}</span>}
            </p>
            {(words.scope || words.credits) && <p>{[words.scope, words.credits].filter(Boolean).join(" ")}</p>}
          </div>
        )}
        <div className="acpmux-cloud-limit-sheet__options" data-cloud-limit-actions={limit.kind}>
          {actions.map((action) => {
            const look = { className: "ui-button ui-btn", "data-variant": variant(action), "data-size": "md" };
            const role = action === lead ? { "data-role": "default" } : {};
            if (action === "upgrade" && limit.upgradeTo) {
              const target = limit.upgradeTo;
              return (
                <button
                  key={action}
                  type="button"
                  {...look}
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
            if (action === "upgrade") return null;
            if (action === "run-here" || action === "retry")
              return (
                <button
                  key={action}
                  type="button"
                  {...look}
                  className={action === "retry" ? `${look.className} acpmux-cloud-start__retry` : look.className}
                  data-action={action}
                  {...role}
                  onClick={() => {
                    close();
                    if (action === "retry") onRetry?.();
                    else onRunHere?.();
                  }}
                >
                  {/* retry-prompt-ok: Retry sends the start prompt again and starts a billed Cloud machine. */}
                  {action === "retry" ? t("retry.action") : runHereLabel}
                </button>
              );
            return (
              <button
                key={action}
                type="button"
                {...look}
                data-action={action}
                {...role}
                disabled={busy !== undefined}
                aria-busy={busy === action}
                onClick={() => {
                  if (leaves(action)) close();
                  run(action);
                }}
              >
                {action === "switch-retained" && times
                  ? t("cloudLimit.switchRetainedTimes", { times })
                  : action === "team-plan" && limit.teamPlan === "seat"
                    ? t("cloudLimit.addSeat")
                    : t(LABEL[action])}
              </button>
            );
          })}
        </div>
        {status}
        <div className="acpmux-inference-consent-actions">
          <button
            type="button"
            className="ui-button ui-btn"
            data-variant="subtle"
            data-size="md"
            data-action="close"
            onClick={close}
          >
            {t("message.dismiss")}
          </button>
        </div>
      </Dialog>
    </>
  );
}
