// The Cmd+Shift+P "Upgrade to cmux Pro" React sheet page: renders the shared Studio Cards
// component (CloudPricingCards.tsx) inside the native sheet panel (CloudPricingSheet.swift).
// Reports its rendered height via `cmux.cloudPricing.ready` so the native panel fits tightly.
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { CloudPricingCards } from "../../agent-session/acpmux/CloudPricingCards";
import type { CloudPlanId } from "../../agent-session/acpmux/cloudPlans";
import { focusRoute } from "../../ui/focusRoute";
import type { PageClient } from "../shared/pageClient";
import type { Strings } from "../shared/i18n";
import { createPricingTranslate } from "./strings";
import { useReleaseFlag } from "../../experiments/releaseFlags";

const CloudPricingOps = {
  ready: "cmux.cloudPricing.ready",
  subscribe: "cmux.cloudPricing.subscribe",
  seeAll: "cmux.cloudPricing.seeAll",
  close: "cmux.cloudPricing.close",
} as const;

export function CloudPricingSheetPage({ client, strings }: { client: PageClient | null; strings?: Strings }) {
  const t = useMemo(() => createPricingTranslate(strings), [strings]);
  const [pendingPlan, setPendingPlan] = useState<CloudPlanId | undefined>(undefined);
  const [error, setError] = useState<string | undefined>(undefined);
  const cardRef = useRef<HTMLDivElement>(null);
  const primaryButtonRef = useRef<HTMLButtonElement>(null);
  // Pricing off by release flag: the sheet draws nothing and asks the host to close it.
  const pricingOn = useReleaseFlag("pricingRelease");
  useEffect(() => {
    if (!pricingOn) void client?.call(CloudPricingOps.close, {}).catch(() => undefined);
  }, [pricingOn, client]);

  useLayoutEffect(() => {
    const reportSize = () => {
      const el = cardRef.current;
      if (!el || !client) return;
      const height = Math.ceil(el.getBoundingClientRect().height);
      if (height > 0) void client.call(CloudPricingOps.ready, { height }).catch(() => undefined);
    };
    const frame = requestAnimationFrame(reportSize);
    const stopResize = cardRef.current ? observeElementResize(cardRef.current, reportSize) : undefined;
    return () => {
      cancelAnimationFrame(frame);
      stopResize?.();
    };
  }, [client]);

  useEffect(() => {
    focusRoute(primaryButtonRef.current, "person", "opened Cloud pricing sheet");
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !event.defaultPrevented) {
        event.preventDefault();
        void client?.call(CloudPricingOps.close, {}).catch(() => undefined);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [client]);

  const subscribe = (plan: CloudPlanId) => {
    if (pendingPlan !== undefined) return;
    setError(undefined);
    setPendingPlan(plan);
    if (!client) {
      setPendingPlan(undefined);
      return;
    }
    void client
      .call(CloudPricingOps.subscribe, { plan })
      .catch(() => {
        setError(t("cloudStart.plans.subscribeFailed"));
      })
      .finally(() => {
        setPendingPlan(undefined);
      });
  };

  if (!pricingOn) return null;
  return (
    <CloudPricingCards
      t={t}
      title={<h1 className="acpmux-pricing-studio__title">{t("pricing.upgrade.title")}</h1>}
      description={<p className="acpmux-pricing-studio__sub">{t("pricing.upgrade.body")}</p>}
      pendingPlan={pendingPlan}
      error={error}
      onSubscribe={subscribe}
      onSeeAll={() => {
        void client?.call(CloudPricingOps.seeAll, {}).catch(() => undefined);
      }}
      onClose={() => {
        void client?.call(CloudPricingOps.close, {}).catch(() => undefined);
      }}
      primaryButtonRef={primaryButtonRef}
      cardRef={cardRef}
    />
  );
}
