// Shared Studio Cards pricing surface: three monochrome plan cards (Plus, Pro, Max) with direct
// per-card upgrade buttons, Pro lifted as the recommended tier, and a quiet centered footer.
// Used identically by the agent chat's no-plan dialog (CloudPricingView.tsx) and the Cmd+Shift+P
// "Upgrade to cmux Pro" sheet (webviews/src/pages/cloud-pricing/CloudPricingSheetPage.tsx).
import { useRef, useState, type KeyboardEvent, type ReactNode, type RefObject } from "react";
import { Button } from "../../ui/Button";
import { keyedIconProps } from "../../ui/DialogButton";
import { focusRoute } from "../../ui/focusRoute";
import { CLOUD_PLAN_IDS, CLOUD_PLANS, CLOUD_RECOMMENDED_PLAN, primaryCloudPlan, type CloudPlanId } from "./cloudPlans";
import type { StringKey, Translate } from "./i18n";
import { CLOUD_PRICING_ICONS } from "./cloudPricingIcons";
import { SubsetIcon } from "./icons/SubsetIcon";
import "./cloudPricing.css";

function planTaglineKey(plan: CloudPlanId): StringKey {
  if (plan === "next_plus") return "pricing.tagline.plus";
  if (plan === "next_max" || plan === "max") return "pricing.tagline.max";
  return "pricing.tagline.pro";
}

export interface CloudPricingCardsProps {
  t: Translate;
  plans?: readonly CloudPlanId[];
  title: ReactNode;
  description: ReactNode;
  pendingPlan?: CloudPlanId;
  error?: string;
  runHereLabel?: string;
  onRunHere?: () => void;
  onSubscribe: (plan: CloudPlanId) => void;
  onSeeAll: () => void;
  onClose: () => void;
  closeButtonRef?: RefObject<HTMLButtonElement | null>;
  primaryButtonRef?: RefObject<HTMLButtonElement | null>;
  cardRef?: RefObject<HTMLDivElement | null>;
}

export function CloudPricingCards({
  t,
  plans = CLOUD_PLAN_IDS,
  title,
  description,
  pendingPlan,
  error,
  runHereLabel,
  onRunHere,
  onSubscribe,
  onSeeAll,
  onClose,
  closeButtonRef,
  primaryButtonRef,
  cardRef,
}: CloudPricingCardsProps) {
  const initial = primaryCloudPlan(plans);
  const [featured, setFeatured] = useState<CloudPlanId | undefined>(initial);
  const active = featured && plans.includes(featured) ? featured : initial;
  const gridRef = useRef<HTMLDivElement>(null);
  const busy = pendingPlan !== undefined;

  const onGridKeyDown = (event: KeyboardEvent<HTMLElement>, index: number) => {
    if (
      event.defaultPrevented ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.altKey ||
      event.ctrlKey ||
      event.metaKey ||
      event.shiftKey
    )
      return;
    const horizontal = getComputedStyle(event.currentTarget).direction === "rtl" ? -1 : 1;
    const step = { ArrowLeft: -horizontal, ArrowUp: -1, ArrowRight: horizontal, ArrowDown: 1 }[event.key];
    if (!step) return;
    event.preventDefault();
    const next = (index + step + plans.length) % plans.length;
    setFeatured(plans[next]);
    const buttons = gridRef.current?.querySelectorAll<HTMLButtonElement>('[data-action="subscribe"]');
    focusRoute(buttons?.[next], "person", "pricing card arrow key");
  };

  return (
    <div className="acpmux-pricing-studio" ref={cardRef} data-plan-count={plans.length}>
      <header className="acpmux-pricing-studio__head">
        {title}
        {description}
        <Button
          ref={closeButtonRef}
          className="acpmux-pricing-studio__close"
          variant="ghost"
          icon
          data-action="close-pricing"
          {...keyedIconProps(t("image.close"), "escape")}
          onClick={onClose}
        >
          <SubsetIcon catalog={CLOUD_PRICING_ICONS} name="action.close" />
        </Button>
      </header>

      <div
        className="acpmux-pricing-studio__grid"
        ref={gridRef}
        role="group"
        aria-label={t("cloudStart.pricing.plans")}
      >
        {plans.map((plan, index) => {
          const offer = CLOUD_PLANS[plan];
          const isFeatured = plan === active;
          const isPopular = plan === CLOUD_RECOMMENDED_PLAN;
          const isPending = pendingPlan === plan;
          const machinesLine =
            offer.maxActive === 1
              ? t("pricing.spec.machines.one")
              : t("pricing.spec.machines.many", { count: String(offer.maxActive) });

          return (
            <article
              className="acpmux-pricing-card"
              key={plan}
              data-plan={plan}
              data-featured={isFeatured || undefined}
              onClick={() => {
                if (!busy) setFeatured(plan);
              }}
              onKeyDown={(event) => onGridKeyDown(event, index)}
            >
              <div className="acpmux-pricing-card__head">
                <span className="acpmux-pricing-card__name">{offer.shortName}</span>
                {isPopular && <span className="acpmux-pricing-card__pill">{t("pricing.popular")}</span>}
              </div>

              <div className="acpmux-pricing-card__price">
                <bdi>
                  <strong>{offer.price}</strong>
                  <span>{t("pricing.perMonth")}</span>
                </bdi>
              </div>

              <p className="acpmux-pricing-card__tagline">{t(planTaglineKey(plan))}</p>

              <ul className="acpmux-pricing-card__specs">
                <li>
                  <SubsetIcon catalog={CLOUD_PRICING_ICONS} name="status.check" size={12} />
                  <span>{t("pricing.spec.compute", { cpu: String(offer.cpu), memory: String(offer.memory) })}</span>
                </li>
                <li>
                  <SubsetIcon catalog={CLOUD_PRICING_ICONS} name="status.check" size={12} />
                  <span>{t("pricing.spec.disk", { disk: String(offer.disk) })}</span>
                </li>
                <li>
                  <SubsetIcon catalog={CLOUD_PRICING_ICONS} name="status.check" size={12} />
                  <span>{machinesLine}</span>
                </li>
              </ul>

              <div className="acpmux-pricing-card__cta">
                <Button
                  ref={plan === initial ? primaryButtonRef : undefined}
                  className="acpmux-pricing-card__btn"
                  variant={isFeatured ? "solid" : "subtle"}
                  size="lg"
                  data-action="subscribe"
                  data-plan={plan}
                  disabled={busy}
                  aria-busy={isPending || undefined}
                  onClick={(event) => {
                    event.stopPropagation();
                    setFeatured(plan);
                    if (!busy) onSubscribe(plan);
                  }}
                >
                  {isPending ? (
                    <>
                      <SubsetIcon catalog={CLOUD_PRICING_ICONS} name="time.waiting" size={14} />
                      <span>{t("pricing.opening")}</span>
                    </>
                  ) : (
                    t("pricing.getPlan", { plan: offer.shortName })
                  )}
                </Button>
              </div>
            </article>
          );
        })}
      </div>

      {error && (
        <output className="acpmux-pricing-studio__error" data-subscribe-error="true" role="alert">
          <SubsetIcon catalog={CLOUD_PRICING_ICONS} name="status.error" size={14} />
          <span>{error}</span>
        </output>
      )}

      <footer className="acpmux-pricing-studio__foot">
        {onRunHere && runHereLabel && (
          <>
            <Button
              className="acpmux-pricing-studio__link"
              variant="ghost"
              size="sm"
              data-action="run-here"
              onClick={onRunHere}
            >
              <span className="acpmux-pricing-studio__link-label">{runHereLabel}</span>
            </Button>
            <span className="acpmux-pricing-studio__dot" aria-hidden="true">
              ·
            </span>
          </>
        )}
        <Button
          className="acpmux-pricing-studio__link"
          variant="ghost"
          size="sm"
          data-action="see-all-plans"
          onClick={onSeeAll}
        >
          <span className="acpmux-pricing-studio__link-label">{t("cloudStart.pricing.seeAll")}</span>
        </Button>
      </footer>
    </div>
  );
}
