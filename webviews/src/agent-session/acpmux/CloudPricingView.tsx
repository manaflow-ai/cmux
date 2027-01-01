// A Cloud send the account has no plan for (the platform's `cloud_plan_required`, or the page's own hold when
// `cloudMachine.list` says `plan.state` `none`): the Studio Cards pricing dialog over the chat.
// Clicking Get <plan> opens that plan's checkout (`cloud.plan.subscribe`) and the held send goes by itself once
// the plan is active (cloudPlanSubscribe.ts). Close or Escape ends the hold; the draft stays in the composer.
// A press outside does not close it so returning from checkout does not drop the held send.
// Cmd+Shift+P "Upgrade to cmux Pro" renders the same CloudPricingCards in a React webview sheet.
import { useRef, useState } from "react";
import { Dialog, DialogDescription, DialogTitle } from "../../ui/Dialog";
import { focusRoute } from "../../ui/focusRoute";
import { callChipHost } from "./chips/host";
import { CloudPricingCards } from "./CloudPricingCards";
import { CLOUD_PLAN_IDS, type CloudPlanId, type CloudPlanView } from "./cloudPlans";
import { useCloudPlanSubscribe, type CloudPlanSubscribeStore } from "./cloudPlanSubscribe";
import { useT } from "./i18n";

/// The public plans page See all plans opens (pages/cloud/ops.ts PLANS_URL).
export const CLOUD_PLANS_URL = "https://cmux.com/next/pricing";

function defaultOpenURL(url: string) {
  void callChipHost("browser.openIn", { url, browserId: "cmux" });
}

export function CloudPricingView({
  plans = CLOUD_PLAN_IDS,
  ownPlan = false,
  planStore,
  runHereLabel,
  onRunHere,
  onDismiss,
  openURL = defaultOpenURL,
}: {
  plans?: readonly CloudPlanId[];
  /// The refusal is about the person's own plan: say so, for someone whose team has one.
  ownPlan?: boolean;
  planStore?: CloudPlanSubscribeStore;
  runHereLabel?: string;
  onRunHere?: () => void;
  onDismiss: () => void;
  openURL?: (url: string) => void;
}) {
  const t = useT();
  const [open, setOpen] = useState(true);
  const closeButton = useRef<HTMLButtonElement>(null);
  const primaryButton = useRef<HTMLButtonElement>(null);
  const subscriber = useCloudPlanSubscribe(planStore);

  const close = () => {
    setOpen(false);
    onDismiss();
  };

  return (
    <Dialog
      open={open}
      onOpenChange={(next) => {
        if (!next) close();
      }}
      disablePointerDismissal
      className="ui-glass ui-glass-floats acpmux-cloud-pricing"
      initialFocus={() => {
        const target = primaryButton.current ?? closeButton.current;
        if (target?.isConnected) focusRoute(target, "person", "opened Cloud pricing");
        return false;
      }}
    >
      <CloudPricingCards
        t={t}
        plans={plans}
        title={<DialogTitle className="acpmux-pricing-studio__title">{t("cloudStart.plans.title")}</DialogTitle>}
        description={
          <DialogDescription className="acpmux-pricing-studio__sub">
            {ownPlan ? `${t("cloudStart.plans.own")} ${t("pricing.chat.body")}` : t("pricing.chat.body")}
          </DialogDescription>
        }
        pendingPlan={subscriber.state.pending}
        error={subscriber.state.error}
        runHereLabel={runHereLabel}
        onRunHere={onRunHere}
        onSubscribe={(plan) => {
          subscriber.start(plan, (view: CloudPlanView) => view.state === "active");
        }}
        onSeeAll={() => openURL(CLOUD_PLANS_URL)}
        onClose={close}
        closeButtonRef={closeButton}
        primaryButtonRef={primaryButton}
      />
    </Dialog>
  );
}
