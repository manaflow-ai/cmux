// What of the account's usage Settings > Billing shows (BillingInference.tsx draws it), in a plain module so the
// component file exports only components and keeps Fast Refresh.
import type { AccountUsage, AccountUsageBar } from "../ops";

/** The model bars only: machine meters are the card's own rows. */
export const isModelBar = (bar: AccountUsageBar) => bar.kind === "inference_zdr" || bar.kind === "inference_retained";

/** The reader's own model bars of the data tier their calls count against now. */
export function ownBars(usage: AccountUsage): AccountUsageBar[] {
  const own = usage.bars.filter((bar) => isModelBar(bar) && !bar.member);
  const kind = usage.retained.active ? "inference_retained" : "inference_zdr";
  const mine = own.filter((bar) => bar.kind === kind);
  return mine.length > 0 ? mine : own;
}

/** Whether Details has anything of the account's usage to show. */
export function hasUsageDetails(usage: AccountUsage): boolean {
  return (
    ownBars(usage).length > 1 ||
    (usage.plan.per_seat && !!usage.seats) ||
    usage.bars.some((bar) => isModelBar(bar) && bar.member)
  );
}
