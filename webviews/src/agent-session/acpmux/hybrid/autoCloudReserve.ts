// The AutoCloud row's words, for the web row (AutoCloudReserveRow.tsx) and the native one
// (session-info/native/environment.ts) alike. The numbers are Rust's (`reserve_row::row`).
import { intl } from "../../../ui/intl";
import { currentLanguage, type Translate } from "../i18n";
import type { PlaceMode, PlaceReserve } from "../place/placeModel";

export const reservePercent = (value: number) =>
  intl.NumberFormat(currentLanguage(), { style: "percent", maximumFractionDigits: 0 }).format(value / 100);

/// The row at stop `index` (the reading's own, or the one under the thumb while the app writes it).
export function reserveText(reserve: PlaceReserve, pin: PlaceMode, t: Translate, index = reserve.index) {
  const on = pin === "auto";
  const keep = reserve.stops[index] ?? reserve.keep;
  const limit = 100 - keep;
  // Rust's own `over` for its stop; a picked stop compares the same reading against its own limit.
  const over =
    on && !reserve.out && (index === reserve.index ? reserve.over : reserve.used !== undefined && reserve.used > limit);
  const base = !on
    ? t("sessionInfo.autoCloud.off")
    : reserve.out
      ? t("sessionInfo.autoCloud.out")
      : reserve.used === undefined
        ? t("sessionInfo.autoCloud.unmeasured")
        : t("sessionInfo.autoCloud.use", { used: reservePercent(reserve.used), limit: reservePercent(limit) });
  return {
    on,
    keep,
    over,
    name: t("sessionInfo.autoCloud.name"),
    keepLabel: t("sessionInfo.autoCloud.keep", { percent: reservePercent(keep) }),
    line: over ? `${base} · ${t("sessionInfo.autoCloud.over")}` : base,
    help: t("sessionInfo.autoCloud.help"),
  };
}
