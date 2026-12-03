import { isWebPlusPlanEnabled } from "../../services/billing/goPlanFlag";
import { AppPricingContent, type AppPlanSnapshot } from "./pricing-content";

export const unknownPlan: AppPlanSnapshot = {
  authenticated: false,
  developmentPro: false,
  planId: "free",
  isPro: false,
  billingManagement: "none",
  email: null,
};

/**
 * Prices are immediately available. External purchase actions wait for request
 * context. The cards match the personalized page (Plus included) so the grid
 * does not reflow when it streams in.
 */
export async function AppPricingFallback() {
  return (
    <AppPricingContent
      params={{ cmux_app: "1", cmux_distribution: "appstore" }}
      headersList={new Headers()}
      snapshot={unknownPlan}
      goPlanEnabled={await isWebPlusPlanEnabled()}
      pending
    />
  );
}
