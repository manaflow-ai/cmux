// The Cmd+Shift+P "Upgrade to cmux Pro" React sheet page: renders the shared Studio Cards
// component (CloudPricingCards.tsx) inside the native sheet panel (CloudPricingSheet.swift).
// Reports its rendered height via `cmux.cloudPricing.ready` so the native panel fits tightly.
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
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

function callSubscribe(client: PageClient, plan: CloudPlanId): Promise<boolean> {
  try {
    return Promise.resolve(client.call(CloudPricingOps.subscribe, { plan })).then(
      () => true,
      () => false,
    );
  } catch {
    return Promise.resolve(false);
  }
}

export function CloudPricingSheetPage({ client, strings }: { client: PageClient | null; strings?: Strings }) {
  const t = useMemo(() => createPricingTranslate(strings), [strings]);
  const [pendingPlan, setPendingPlan] = useState<CloudPlanId | undefined>(undefined);
  const [error, setError] = useState<string | undefined>(undefined);
  const cardRef = useRef<HTMLDivElement>(null);
  const primaryButtonRef = useRef<HTMLButtonElement>(null);
  const mounted = useRef(true);
  const subscribing = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      subscribing.current = false;
    };
  }, []);
  // Pricing off by release flag: the sheet draws nothing and asks the host to close it.
  const pricingOn = useReleaseFlag("pricingRelease");
  useEffect(() => {
    if (!pricingOn) void client?.call(CloudPricingOps.close, {}).catch(() => undefined);
  }, [pricingOn, client]);

  const lastReportedRef = useRef<{ client: PageClient; height: number } | null>(null);
  useLayoutEffect(() => {
    const doc = cardRef.current?.ownerDocument;
    let pending = false;
    const readHeight = (): number | undefined => {
      if (isPageHidden(doc)) {
        pending = true;
        return undefined;
      }
      pending = false;
      const el = cardRef.current;
      if (!el || !client) return undefined;
      const height = Math.ceil(el.getBoundingClientRect().height);
      if (height <= 0) return undefined;
      if (lastReportedRef.current?.client === client && lastReportedRef.current.height === height) {
        return undefined;
      }
      return height;
    };
    const sendHeight = (height: number | undefined) => {
      if (height === undefined || !client) return;
      if (lastReportedRef.current?.client === client && lastReportedRef.current.height === height) {
        return;
      }
      const report = { client, height };
      lastReportedRef.current = report;
      void client.call(CloudPricingOps.ready, { height }).catch(() => {
        if (lastReportedRef.current === report) lastReportedRef.current = null;
      });
    };
    sendHeight(readHeight());
    const stopResize = cardRef.current
      ? observeElementResize(cardRef.current, () => {
          const height = readHeight();
          if (height === undefined) return;
          return () => sendHeight(height);
        })
      : undefined;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        sendHeight(readHeight());
      }
    }, doc);
    return () => {
      stopResize?.();
      stopVisibility();
    };
  }, [client]);

  useLayoutEffect(() => {
    const button = primaryButtonRef.current;
    if (!button) return;
    const doc = button.ownerDocument;
    const focusPrimary = () => {
      if (isPageHidden(doc)) return false;
      focusRoute(button, "person", "opened Cloud pricing sheet");
      return true;
    };
    if (focusPrimary()) return;
    let active = true;
    let stop = () => {};
    stop = onPageVisibilityChange((hidden) => {
      if (!active || hidden) return;
      stop();
      stop = () => {};
      focusPrimary();
    }, doc);
    return () => {
      active = false;
      stop();
    };
  }, [client]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (
        event.key !== "Escape" ||
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey
      )
        return;
      event.preventDefault();
      void client?.call(CloudPricingOps.close, {}).catch(() => undefined);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [client]);

  const subscribe = (plan: CloudPlanId) => {
    if (subscribing.current || pendingPlan !== undefined || !client) return;
    subscribing.current = true;
    setError(undefined);
    setPendingPlan(plan);
    void callSubscribe(client, plan).then((ok) => {
      subscribing.current = false;
      if (!mounted.current) return;
      if (!ok) setError(t("cloudStart.plans.subscribeFailed"));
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
