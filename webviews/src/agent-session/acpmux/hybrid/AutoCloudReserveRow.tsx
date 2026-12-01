import { useEffect, useState } from "react";
import { intl } from "../../../ui/intl";
import { rangeDrag } from "../../../ui/rangeRelease";
import { WithFacts } from "../chips/FactsHoverCard";
import { currentLanguage, useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import type { PlaceMode, PlaceReserve } from "../place/placeModel";
import "./autoCloudReserve.css";

const ROW_ICON = rowIconSize(12);
const percent = (value: number) =>
  intl.NumberFormat(currentLanguage(), { style: "percent", maximumFractionDigits: 0 }).format(value / 100);

/// Session Info's AutoCloud row, in Remote Control's old slot (Leo, 2026-12-01: "the remote control row i was thinking
/// about it being the autocloud slider for how many resources it'd be until auto moving to cloud and back and
/// whatnot"): the share of this computer AutoCloud keeps free (`cloud.autoReservePercent`, RFD 0072's stops), and the
/// agents' live use against what that leaves. The numbers are Rust's (`reserve_row::row`); the slider only picks a
/// stop and the app writes the setting (`cloudReserve.set`). Off AutoCloud the slider stays readable but set aside,
/// with the one line that turns it on from the machine row.
export function AutoCloudReserveRow({
  reserve,
  pin,
  setReserve,
}: {
  reserve: PlaceReserve;
  /// The chat's place: the slider acts on AutoCloud only.
  pin: PlaceMode;
  setReserve?(percent: number): void;
}) {
  const t = useT();
  const on = pin === "auto";
  // The stop under the thumb while the app writes it: the next `place.reserve` replaces it.
  const [picked, setPicked] = useState<number>();
  useEffect(() => setPicked(undefined), [reserve.keep]);
  const index = picked ?? reserve.index;
  const keep = reserve.stops[index] ?? reserve.keep;
  const limit = 100 - keep;
  const name = t("sessionInfo.autoCloud.name");
  const line = !on
    ? t("sessionInfo.autoCloud.off")
    : reserve.out
      ? t("sessionInfo.autoCloud.out")
      : reserve.used === undefined
        ? t("sessionInfo.autoCloud.unmeasured")
        : t("sessionInfo.autoCloud.use", { used: percent(reserve.used), limit: percent(limit) });
  const over = on && reserve.used !== undefined && reserve.used > limit;
  return (
    <li
      className="acpmux-session-info-row acpmux-autocloud-row"
      data-on={on ? "true" : undefined}
      data-over={over ? "true" : undefined}
      data-testid="session-info-autocloud"
    >
      <Icon name="cloud" size={ROW_ICON} row fit />
      <div className="acpmux-autocloud-body">
        <WithFacts facts={[{ value: t("sessionInfo.autoCloud.help") }]}>
          {(facts) => (
            <div {...facts} className="acpmux-autocloud-head">
              <span className="acpmux-session-info-row__name">{name}</span>
              <span className="acpmux-session-info-row__detail acpmux-session-info-row__end">
                {t("sessionInfo.autoCloud.keep", { percent: percent(keep) })}
              </span>
            </div>
          )}
        </WithFacts>
        <div className="acpmux-autocloud-track">
          <input
            type="range"
            // Ends a drag whose release the page never hears (rangeRelease.ts).
            {...rangeDrag()}
            min={0}
            max={reserve.stops.length - 1}
            step={1}
            value={index}
            disabled={!on || !setReserve}
            aria-label={name}
            aria-valuetext={t("sessionInfo.autoCloud.keep", { percent: percent(keep) })}
            data-testid="session-info-autocloud-slider"
            onChange={(event) => {
              const next = Number(event.target.value);
              const stop = reserve.stops[next];
              if (stop === undefined || next === index) return;
              setPicked(next);
              setReserve?.(stop);
            }}
          />
        </div>
        <span className="acpmux-autocloud-line" data-testid="session-info-autocloud-line">
          {line}
          {over && !reserve.out ? ` · ${t("sessionInfo.autoCloud.over")}` : ""}
        </span>
      </div>
    </li>
  );
}
