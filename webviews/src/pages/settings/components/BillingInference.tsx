// Settings > Accounts > Billing > Inference & credits: the model usage a plan includes on each data tier, the
// bought credits, and the ways to get more. Everything drawn is the account's own answer (`GET /v1/account/usage`
// of the Cloud control plane, cloud-ts/packages/protocol/src/ext/pricing.ts `AccountUsage`, carried on the billing
// summary as `account_usage`): this file has no plan's number, multiple, price or pack of its own.
//
// A model quota reads as a share used with its reset time and "about N agent prompts a month", never as dollars.
// Shared-data mode is headlined by the server's multiple ("5x more included usage, free"). Credits are one wallet
// per kind, shared by whoever pays (the person, or the team): the balance, the packs for sale, and auto top-up.
import { Button } from "../../../ui/Button";
import { intl } from "../../../ui/intl";
import type { AccountCreditKind, AccountUsage, AccountUsageBar } from "../ops";
import { locale, t } from "../strings";

export type BillingInferenceProps = {
  usage: AccountUsage;
  busy?: boolean;
  /** Opens the checkout for one pack of one kind of credits. Absent: no Buy buttons. */
  onBuyCredits?(kind: AccountCreditKind, pack: string): void;
  /** Opens the shared-data mode agreement. Absent: the row only says the state. */
  onSharedData?(): void;
};

const whole = (value: number) => intl.NumberFormat(locale(), { maximumFractionDigits: 0 }).format(value);
const dollars = (value: number) =>
  intl
    .NumberFormat(locale(), { style: "currency", currency: "USD", maximumFractionDigits: value % 1 ? 2 : 0 })
    .format(value);

/** The model bars only: machine meters are the card's own rows above. */
const isModelBar = (bar: AccountUsageBar) => bar.kind === "inference_zdr" || bar.kind === "inference_retained";

function windowWords(bar: AccountUsageBar): string {
  if (bar.window_hours === undefined) return t("settingsPage.billing.inference.month");
  if (bar.window_hours === 168) return t("settingsPage.billing.inference.week");
  return t("settingsPage.billing.inference.hours", whole(bar.window_hours));
}

function ModelBar({ bar, prompts }: { bar: AccountUsageBar; prompts: number | null }) {
  // A quota of nothing is full, not empty: nothing is ever drawn as unlimited.
  const fraction = bar.limit > 0 ? Math.max(0, Math.min(1, bar.used / bar.limit)) : 1;
  const percent = intl.NumberFormat(locale(), { style: "percent", maximumFractionDigits: 0 }).format(fraction);
  const title = `${t(bar.kind === "inference_zdr" ? "settingsPage.billing.inference.zdr" : "settingsPage.billing.inference.shared")} · ${windowWords(bar)}`;
  const figure = t("settingsPage.billing.inference.percentUsed", percent);
  const resets =
    bar.resets_at === null
      ? t("settingsPage.billing.inference.rolling")
      : t(
          "settingsPage.billing.inference.resets",
          intl.DateTimeFormat(locale(), { dateStyle: "medium", timeStyle: "short" }).format(new Date(bar.resets_at)),
        );
  // The estimate is a month's: it goes with the month's bar only.
  const about =
    bar.window_hours === undefined && prompts !== null && prompts > 0
      ? ` · ${t("settingsPage.billing.inference.prompts", whole(prompts))}`
      : "";
  const over = fraction >= 1;
  return (
    <div
      className="row flex flex-col gap-1.5"
      data-inference-bar={bar.kind}
      data-inference-window={bar.window_hours ?? "month"}
      data-inference-scope={bar.scope}
    >
      <div className="flex items-baseline justify-between gap-4">
        <span>{title}</span>
        <span className="tabular-nums" data-inference-figure="">
          {figure}
        </span>
      </div>
      <div
        className="h-1.5 overflow-hidden rounded-sm bg-input"
        role="meter"
        aria-label={title}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={Math.round(fraction * 100)}
        aria-valuetext={figure}
      >
        <div
          className={
            over
              ? "h-full rounded-sm bg-[var(--danger)]"
              : fraction >= 0.8
                ? "h-full rounded-sm bg-[var(--warning)]"
                : "h-full rounded-sm bg-[var(--accent)]"
          }
          style={{ width: `${fraction * 100}%` }}
        />
      </div>
      <p className={over ? "row-error m-0" : "row-help m-0"} data-inference-note="">
        {resets}
        {about}
      </p>
    </div>
  );
}

export function BillingInference({ usage, busy = false, onBuyCredits, onSharedData }: BillingInferenceProps) {
  const bars = usage.bars.filter(isModelBar);
  const multiple =
    usage.retained.available && usage.retained_multiplier !== null && usage.retained_multiplier > 1
      ? intl.NumberFormat(locale(), { maximumFractionDigits: 1 }).format(usage.retained_multiplier)
      : undefined;
  const top = usage.auto_top_up;
  return (
    <>
      <div className="row" data-billing-inference="">
        <span className="font-semibold">{t("settingsPage.billing.inference.title")}</span>
      </div>
      {bars.map((bar) => (
        <ModelBar
          key={`${bar.kind}:${bar.window_hours ?? "month"}`}
          bar={bar}
          prompts={bar.kind === "inference_zdr" ? usage.estimated_prompts.zdr : usage.estimated_prompts.retained}
        />
      ))}
      {usage.retained.available && (
        <div className="row" data-inference-shared={usage.retained.active ? "on" : "off"}>
          <div className="flex items-center justify-between gap-4">
            <div className="flex min-w-0 flex-col gap-0.5">
              <span>
                {multiple
                  ? t("settingsPage.billing.inference.sharedMore", multiple)
                  : t("settingsPage.billing.inference.sharedPlain")}
              </span>
              <p className="row-help m-0">
                {usage.retained.active
                  ? t("settingsPage.billing.inference.sharedOn")
                  : usage.retained.team_required && !usage.retained.team_enabled
                    ? t("settingsPage.billing.inference.sharedTeamOff")
                    : t("settingsPage.billing.inference.sharedOff")}
              </p>
            </div>
            {!usage.retained.active &&
              onSharedData &&
              (!usage.retained.team_required || usage.retained.team_enabled) && (
                <Button size="sm" disabled={busy} data-billing-action="shared-data" onClick={onSharedData}>
                  {t("settingsPage.billing.inference.sharedTurnOn")}
                </Button>
              )}
          </div>
        </div>
      )}
      {usage.credits.map((wallet) => (
        <div className="row flex flex-col gap-1.5" key={wallet.kind} data-credits={wallet.kind}>
          <div className="flex items-baseline justify-between gap-4">
            <span>
              {t(
                wallet.kind === "inference"
                  ? "settingsPage.billing.inference.creditsModels"
                  : "settingsPage.billing.inference.creditsMachines",
              )}
            </span>
            <span className="tabular-nums" data-credits-balance="">
              {t("settingsPage.billing.inference.balance", whole(wallet.balance))}
            </span>
          </div>
          {usage.packs.length > 0 && onBuyCredits ? (
            <div className="flex flex-wrap items-center gap-2">
              {usage.packs.map((pack) => (
                <Button
                  key={pack.id}
                  size="sm"
                  disabled={busy}
                  data-billing-action="buy-credits"
                  data-credits-pack={pack.id}
                  onClick={() => onBuyCredits(wallet.kind, pack.id)}
                >
                  {t("settingsPage.billing.inference.pack", dollars(pack.price_usd), whole(pack.credits))}
                </Button>
              ))}
            </div>
          ) : (
            <p className="row-help m-0" data-credits-unavailable="">
              {t("settingsPage.billing.inference.buyUnavailable")}
            </p>
          )}
          {wallet.expires_at !== null && wallet.balance > 0 && (
            <p className="row-help m-0" data-credits-expiry="">
              {t(
                "settingsPage.billing.inference.expires",
                intl.DateTimeFormat(locale(), { dateStyle: "medium" }).format(new Date(wallet.expires_at)),
              )}
            </p>
          )}
        </div>
      ))}
      {top.available && (
        <div className="row" data-auto-top-up={top.enabled ? "on" : "off"}>
          <p className="row-help m-0">
            {top.enabled
              ? t("settingsPage.billing.inference.autoOn", dollars(top.used_usd), dollars(top.cap_usd))
              : t("settingsPage.billing.inference.autoOff")}
          </p>
        </div>
      )}
    </>
  );
}
