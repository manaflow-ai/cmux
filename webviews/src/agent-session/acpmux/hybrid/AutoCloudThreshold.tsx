// AutoCloud's threshold in Session Info, where Remote Control's row is (Leo, 2026-11-29: "the remote control row
// (which doesn't really do anything) can be replaed by a good-looking slider for the % of your computer you want
// autocloud to take off"; 2026-12-01: "the remote control row i was thinking about it being the autocloud slider for
// how many resources it'd be until auto moving to cloud and back and whatnot").
//
// The threshold is how much of this computer agents may use before an AutoCloud chat moves to Cloud; below it again,
// the chat comes back. It is the scheduler's own setting, `cloud.autoReservePercent` (cmux-host-budget reserve.rs,
// RFD 0072: the share kept for the person, in four stops), seen from the other side (autoCloudThresholdModel.ts).
// The reading beside it is the agents' use now against the same budget, so the person sees why a chat moved.
// Drawing only: the value and the reading come in, a pick goes out (`onChange`).
import { Button } from "../../../ui/Button";
import { intl } from "../../../ui/intl";
import { rangeDrag } from "../../../ui/rangeRelease";
import { WithFacts } from "../chips/FactsHoverCard";
import { currentLanguage, useT } from "../i18n";
import {
  THRESHOLD_STOPS,
  keepOfThreshold,
  thresholdOfKeep,
  type AutoCloudThresholdLook,
} from "./autoCloudThresholdModel";
import "../planUsageCard.css";
import "./autoCloudThreshold.css";

const percent = (share: number) =>
  intl.NumberFormat(currentLanguage(), { style: "percent", maximumFractionDigits: 0 }).format(share);

export function AutoCloudThreshold({
  keep,
  reading,
  look = "track",
  disabled,
  onChange,
}: {
  /// The share kept for the person (`cloud.autoReservePercent` / 100).
  keep: number;
  /// Agents' use now as a share of this computer, 0 to 1; absent while unread (nothing is drawn for it).
  reading?: number;
  look?: AutoCloudThresholdLook;
  /// The plan's gate is closed: the control shows, greyed.
  disabled?: boolean;
  onChange(keep: number): void;
}) {
  const t = useT();
  const threshold = thresholdOfKeep(keep);
  const stops = [...THRESHOLD_STOPS].reverse();
  const index = Math.max(
    0,
    stops.findIndex((stop) => Math.abs(stop - threshold) < 1e-9),
  );
  const label = t("autoCloudThreshold.label");
  const read = reading !== undefined && Number.isFinite(reading) ? Math.min(1, Math.max(0, reading)) : undefined;
  const over = read !== undefined && read > threshold;
  const now = read !== undefined ? t("autoCloudThreshold.now", { percent: percent(read) }) : undefined;
  const pick = (next: number) => onChange(keepOfThreshold(stops[next] ?? threshold));
  const range = (
    <input
      type="range"
      // Ends a drag whose release the page never hears (rangeRelease.ts).
      {...rangeDrag()}
      className="acpmux-threshold-range"
      min={0}
      max={stops.length - 1}
      step={1}
      value={index}
      disabled={disabled}
      aria-label={label}
      aria-valuetext={percent(threshold)}
      data-testid="autocloud-threshold"
      onChange={(event) => pick(Number(event.target.value))}
    />
  );
  const bar =
    read !== undefined ? (
      <progress
        className="acpmux-plan-usage-bar acpmux-threshold-reading"
        aria-label={now}
        value={Math.round(read * 100)}
        max={100}
      />
    ) : null;
  return (
    <WithFacts facts={[{ value: t("autoCloudThreshold.help") }]}>
      {(facts) => (
        <div
          {...facts}
          className="acpmux-threshold acpmux-plan-usage-meter"
          data-look={look}
          data-over={over ? "true" : undefined}
          data-ahead={over ? "" : undefined}
          data-disabled={disabled ? "true" : undefined}
        >
          <div className="acpmux-threshold-head">
            <span className="acpmux-session-info-row__name">{label}</span>
            <span className="acpmux-threshold-value">{percent(threshold)}</span>
          </div>
          {look === "track" && (
            <>
              {range}
              {bar}
            </>
          )}
          {look === "meter" && (
            <div className="acpmux-threshold-meter">
              {bar}
              <span
                className="acpmux-threshold-mark"
                aria-hidden="true"
                style={{ insetInlineStart: `${Math.round(threshold * 100)}%` }}
              />
              {range}
            </div>
          )}
          {look === "stops" && (
            <div className="acpmux-machine-place-seg" data-look="stacked" role="radiogroup" aria-label={label}>
              {stops.map((stop, at) => (
                <Button
                  key={stop}
                  bare
                  // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a segmented control's button radios, as PlaceControl's
                  role="radio"
                  aria-checked={at === index}
                  data-on={at === index ? "true" : undefined}
                  disabled={disabled}
                  className="acpmux-machine-place-segbtn"
                  onClick={() => at !== index && pick(at)}
                >
                  {percent(stop)}
                </Button>
              ))}
            </div>
          )}
          {now && (
            <span className="acpmux-threshold-now" data-over={over ? "true" : undefined}>
              {now}
            </span>
          )}
        </div>
      )}
    </WithFacts>
  );
}
