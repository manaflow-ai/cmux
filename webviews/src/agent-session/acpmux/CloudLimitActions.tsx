// A Cloud plan limit (cloudLimit.ts): one line in the chat, and a dialog over it whose purpose is the two ways to
// pay past the limit (Austin, 2026-12-06: "too many suggestions ... the options are upgrade to cmux next pro, buy
// usage credits, dismiss for later ... the goal is to get them to pay").
//
// In the app it is the app's own dialog (`cloud.limit.ask`: the same card as the shared-data consent and every
// other agent-pane confirmation). The page gives the words; the app answers which button the person clicked, with
// that click recorded as the pane's gesture, and the page then does the one thing the button is for. Outside the
// app, or on an app that does not know the request, the page draws the same card itself: what was hit, how much is
// used and when it resets, the paying buttons, and a close button at its top corner.
//
// Upgrade goes through the pricing card's own path (`cloud.plan.subscribe`, cloudPlanSubscribe.ts): the plan's
// checkout on cmux.com, and back from it with the plan on, the held start goes again by itself. Buy usage credits
// opens the checkout page the backend names; on a backend that sells none here it opens Settings > Accounts >
// Billing, where the packs and the plan are. A spend cap (Manage billing) and the per-seat plan keep their one
// button. No other way on is offered here: the data-tier switch, the person's own account and This Mac are in the
// model picker and Settings.
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { Button } from "../../ui/Button";
import { Dialog, DialogDescription, DialogTitle } from "../../ui/Dialog";
import { callNative } from "./callNative";
import { useCloudPlan } from "./cloudMachines";
import {
  cloudLimitAppHandlers,
  type CloudLimitAppAction as AppAction,
  type CloudLimitHandlers,
} from "./cloudLimitHandlers";
import {
  cloudLimitFraction,
  cloudLimitPayActions,
  cloudLimitWords,
  cloudPlanAbove,
  type CloudLimit,
  type CloudLimitAction,
} from "./cloudLimit";
import { CLOUD_PLANS, isCloudPlanId } from "./cloudPlans";
import { useCloudPlanSubscribe, type CloudPlanSubscribeStore } from "./cloudPlanSubscribe";
import { usePaneLanguage, useT } from "./i18n";
import { hasNativeHost } from "./native";
import { errorMessage } from "./transportErrors";
import "./inferenceConsent.css";

const appHandlers = cloudLimitAppHandlers();

/// The limits whose dialog the person closed or answered, for this page's life.
const seen = new Set<string>();
type SheetClaim = { kind: "native" | "page"; key: string };
let activeSheet: SheetClaim | undefined;

function claimSheet(kind: SheetClaim["kind"], key: string): SheetClaim | undefined {
  if (activeSheet) return undefined;
  const claim = { kind, key } satisfies SheetClaim;
  activeSheet = claim;
  return claim;
}

function releaseSheet(claim: SheetClaim): void {
  if (activeSheet === claim) activeSheet = undefined;
}

/** Tests only: every limit opens its dialog again. */
export const resetCloudLimitSheetsForTest = () => {
  seen.clear();
  activeSheet = undefined;
};

/** What the app's dialog shows, in the person's language: the two paying buttons it may offer, and Later. */
export type NativeLimitAsk = { title: string; lines: string[]; upgrade?: string; credits?: string; later: string };
export type NativeLimitAnswer = { answer: "upgrade" | "credits" | "later" };
/** Asks in the app's dialog. Rejects when the app cannot (an older app, a pane not on screen). */
export type NativeLimit = (ask: NativeLimitAsk) => Promise<NativeLimitAnswer>;
export const askAppLimit: NativeLimit = (ask) => callNative<NativeLimitAnswer>("cloud.limit.ask", { ...ask });

const LABEL = {
  "buy-credits": "cloudLimit.buyUsageCredits",
  "manage-billing": "cloudLimit.manageBilling",
  "team-plan": "cloudLimit.moveToTeam",
} as const;
type OwnAction = keyof typeof LABEL;

export function CloudLimitActions({
  limit: said,
  planStore,
  handlers = appHandlers,
  native,
  onDismiss,
}: {
  limit: CloudLimit;
  planStore?: CloudPlanSubscribeStore;
  handlers?: CloudLimitHandlers;
  /** The app's dialog; by default the app's when the page runs in it. `null`: always the page's own card. */
  native?: NativeLimit | null;
  onDismiss?: () => void;
}) {
  const t = useT();
  const language = usePaneLanguage();
  const plan = useCloudPlan();
  const subscriber = useCloudPlanSubscribe(planStore);
  const [busy, setBusy] = useState<AppAction>();
  const [failed, setFailed] = useState<string>();
  /// One of the buttons opened a checkout: the chat's line says to send again once it is paid.
  const [changed, setChanged] = useState(false);
  // A refusal that names no plan takes the account's own: the upgrade is the next plan above it. A spend cap is
  // the team's setting, which no plan lifts.
  const own = isCloudPlanId(plan.id) ? plan.id : undefined;
  const upgradeTo = said.upgradeTo ?? (said.kind === "spend_cap" || said.plan ? undefined : cloudPlanAbove(own));
  const limit: CloudLimit = upgradeTo ? { ...said, upgradeTo } : said;
  const actions = cloudLimitPayActions(limit);
  const words = cloudLimitWords(limit, t, language);
  const fraction = cloudLimitFraction(limit);
  const lead = actions[0];
  const app = native === undefined ? (hasNativeHost() ? askAppLimit : null) : native;
  // The app's dialog has the two paying buttons only: a cap's or a team plan's one button is the page's own card.
  const appAsks = app !== null && actions.length > 0 && actions.every((a) => a === "upgrade" || a === "buy-credits");
  const seenKey = `${said.kind}:${said.windowHours ?? ""}:${said.resetsAt ?? ""}`;
  // The page's own card. It opens by itself once for a limit when the app has no dialog for it; after it was
  // closed, the chat's line reopens it (and a remount, on coming back to the chat, does not put it in front again).
  const [open, setOpen] = useState(false);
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
        setFailed(errorMessage(error).trim() || t("composer.offloadNotRun", { action: t(LABEL[action as OwnAction]) }));
      },
    );
  };
  const upgrade = () => {
    const target = limit.upgradeTo;
    // Back from the checkout with that plan on, the held start goes again by itself (the store's onReady).
    if (target) subscriber.start(target, (view) => view.state === "active" && view.id === target);
  };
  const upgradeLabel = limit.upgradeTo
    ? t("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[limit.upgradeTo].name })
    : undefined;
  const usage = [words.window, words.used, words.resets].filter(Boolean).join(" ");
  const asking = useRef(false);
  const pageClaim = useRef<SheetClaim | undefined>(undefined);
  const openPage = () => {
    const claim = claimSheet("page", seenKey);
    if (!claim) return;
    pageClaim.current = claim;
    setOpen(true);
  };
  const askApp = () => {
    if (!app || asking.current) return;
    const claim = claimSheet("native", seenKey);
    if (!claim) return;
    asking.current = true;
    seen.add(seenKey);
    void app({
      title: words.headline,
      lines: [words.hint, usage, [words.scope, words.credits].filter(Boolean).join(" ")].filter(
        (line): line is string => !!line,
      ),
      ...(upgradeLabel && actions.includes("upgrade") ? { upgrade: upgradeLabel } : {}),
      ...(actions.includes("buy-credits") ? { credits: t("cloudLimit.buyUsageCredits") } : {}),
      later: t("cloudLimit.later"),
    }).then(
      (reply) => {
        asking.current = false;
        releaseSheet(claim);
        if (reply?.answer === "upgrade") upgrade();
        else if (reply?.answer === "credits") run("buy-credits");
      },
      // The app could not ask (an older app, a pane not on screen): the page's own card.
      () => {
        asking.current = false;
        releaseSheet(claim);
        openPage();
      },
    );
  };
  // The app's dialog opens by itself once for a limit, as the page's card does.
  const first = useRef(actions.length > 0 && !seen.has(seenKey));
  useLayoutEffect(() => {
    if (!first.current) return;
    first.current = false;
    if (appAsks) askApp();
    else openPage();
    // Once, for the limit this card was drawn with.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  useEffect(
    () => () => {
      const claim = pageClaim.current;
      if (!claim) return;
      pageClaim.current = undefined;
      releaseSheet(claim);
    },
  );
  const close = () => {
    seen.add(seenKey);
    setOpen(false);
    const claim = pageClaim.current;
    if (claim) {
      pageClaim.current = undefined;
      releaseSheet(claim);
    }
  };
  const status = (
    <>
      {changed && !failed && (
        <output className="acpmux-cloud-start__status" data-limit-changed="true">
          {t("cloudLimit.changedSend")}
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
      {/* In the chat: what was hit in one line, and the way back to the dialog, so the ways to pay are never lost. */}
      <strong className="acpmux-cloud-limit__title" data-cloud-limit-title={limit.kind}>
        {words.headline}
      </strong>
      <span className="acpmux-cloud-ask__actions" data-cloud-limit-line={limit.kind}>
        {actions.length > 0 && (
          <Button
            bare
            className="acpmux-cloud-ask__button"
            data-action="options"
            data-role="default"
            onClick={() => (appAsks ? askApp() : openPage())}
          >
            {t("cloudLimit.options")}
          </Button>
        )}
        {onDismiss && (
          <Button bare className="acpmux-cloud-ask__button" data-action="dismiss" onClick={() => onDismiss()}>
            {t("message.dismiss")}
          </Button>
        )}
      </span>
      {!open && status}
      {/* The page's own card, where the app has none: the shared-data ask's sheet (InferenceConsentDialog.tsx). */}
      <Dialog
        open={open}
        onOpenChange={(next) => {
          if (!next) close();
        }}
        className="ui-glass ui-glass-floats acpmux-inference-consent acpmux-cloud-limit-sheet"
      >
        <Button
          bare
          className="acpmux-cloud-limit-sheet__close"
          data-action="close"
          aria-label={t("cloudLimit.later")}
          data-tooltip={t("cloudLimit.later")}
          onClick={close}
        >
          <svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">
            <path d="M4 4l8 8M12 4l-8 8" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
          </svg>
        </Button>
        <DialogTitle>{words.headline}</DialogTitle>
        {words.hint && (
          <DialogDescription>
            <span data-cloud-limit-hint={limit.kind}>{words.hint}</span>
          </DialogDescription>
        )}
        {(usage || words.scope || words.credits) && (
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
        {status}
        <div className="acpmux-inference-consent-actions" data-cloud-limit-actions={limit.kind}>
          {/* The filled button is the trailing one, as on the shared-data ask. */}
          {[...actions].reverse().map((action: CloudLimitAction) => {
            const look = {
              variant: (action === lead ? "solid" : "subtle") as "solid" | "subtle",
              size: "md" as const,
              ...(action === lead ? { "data-role": "default" } : {}),
            };
            if (action === "upgrade")
              return (
                <Button
                  key={action}
                  {...look}
                  data-action="upgrade"
                  data-plan={limit.upgradeTo}
                  disabled={subscriber.state.pending !== undefined}
                  aria-busy={subscriber.state.pending === limit.upgradeTo}
                  onClick={upgrade}
                >
                  {upgradeLabel}
                </Button>
              );
            const own = action as OwnAction;
            return (
              <Button
                key={action}
                {...look}
                data-action={action}
                disabled={busy !== undefined}
                aria-busy={busy === action}
                onClick={() => run(own)}
              >
                {action === "team-plan" && limit.teamPlan === "seat" ? t("cloudLimit.addSeat") : t(LABEL[own])}
              </Button>
            );
          })}
        </div>
      </Dialog>
    </>
  );
}
