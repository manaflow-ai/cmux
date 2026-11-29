// How much of this Mac AutoCloud may use (Leo, 2026-11-29: "a cohesively styled, maybe globally
// accessible slider of sorts saying how much of your existing computer you want autocloud to be
// allowed to use? say like minimum 1%, maximum 99%"). One control for Session Info (in Remote
// Control's place), Settings and nothing else ("dont put slider on teh sidebar"). It only draws and
// reports: the number lives in Rust (`cmux config get autocloud.localShare`), which clamps it and
// decides what runs where; the page shows what it is told and hands a release back.
import { useEffect, useRef, useState, type CSSProperties } from "react";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import { rangeDrag } from "../../../ui/rangeRelease";
import { WithFacts } from "../chips/FactsHoverCard";
import "./localShareSlider.css";

const ROW_ICON = rowIconSize(12);

/// `track`: the reasoning slider's track (the popover's own slider) under the row's name, with the
/// two ends named. `thin`: one line, a hairline track between the name and the value. `split`: a bar
/// in two parts, this Mac's and Cloud's, each with its own number.
export type LocalShareLook = "track" | "thin" | "split";

export const LOCAL_SHARE_MIN = 1;
export const LOCAL_SHARE_MAX = 99;

export type LocalShareControl = {
  /// The share Rust holds, 1 to 99.
  value: number;
  /// A release: the value the person let go at. Rust writes and clamps it, and sends it back.
  onCommit(value: number): void;
  /// Without a plan the slider is drawn dull and still; a click goes here (the plan's setup).
  locked?: { onClick(): void };
};

/// A whole number inside the slider's ends: what the page draws while Rust's answer is in flight.
export function localShareShown(value: number): number {
  if (!Number.isFinite(value)) return LOCAL_SHARE_MIN;
  return Math.min(LOCAL_SHARE_MAX, Math.max(LOCAL_SHARE_MIN, Math.round(value)));
}

export function LocalShareSlider({
  control,
  look = "track",
  /// Settings draws the slider without the list's icon column.
  bare = false,
}: {
  control: LocalShareControl;
  look?: LocalShareLook;
  bare?: boolean;
}) {
  const t = useT();
  const { value, onCommit, locked } = control;
  // The thumb follows the hand while it drags, and rests on Rust's value otherwise.
  const [draft, setDraft] = useState<number>();
  const dragging = useRef(false);
  useEffect(() => {
    if (!dragging.current) setDraft(undefined);
  }, [value]);
  const shown = localShareShown(draft ?? value);
  const commit = () => {
    dragging.current = false;
    if (draft === undefined) return;
    if (draft !== localShareShown(value)) onCommit(draft);
    else setDraft(undefined);
  };
  const name = t("hybrid.localShare");
  const percent = t("hybrid.localShare.percent", { percent: shown });
  const cloudPercent = t("hybrid.localShare.percent", { percent: 100 - shown });
  const style = { "--acpmux-local-share": shown / 100 } as CSSProperties;
  const input = (
    <input
      className="acpmux-local-share__range"
      type="range"
      // Ends a drag whose release the page never hears (rangeRelease.ts).
      {...rangeDrag({ start: () => (dragging.current = true), end: commit })}
      min={LOCAL_SHARE_MIN}
      max={LOCAL_SHARE_MAX}
      step={1}
      value={shown}
      disabled={locked !== undefined}
      aria-label={name}
      aria-valuetext={t("hybrid.localShare.valueText", { percent: shown })}
      onChange={(event) => setDraft(localShareShown(Number(event.target.value)))}
      onKeyUp={commit}
    />
  );
  const track = (
    <span className="acpmux-local-share__track" data-look={look} style={style}>
      <span className="acpmux-local-share__fill" />
      {look === "split" && <span className="acpmux-local-share__rest" />}
      {look !== "split" && <span className="acpmux-local-share__thumb" />}
      {input}
    </span>
  );
  return (
    <li
      className="acpmux-local-share"
      data-look={look}
      data-bare={bare ? "" : undefined}
      data-locked={locked ? "" : undefined}
      data-testid="session-info-local-share"
    >
      <WithFacts facts={[{ value: t("hybrid.localShare.help") }]}>
        {(facts) => (
          <div {...facts} className="acpmux-session-info-row acpmux-local-share__head">
            {!bare && <Icon name="machine.mac" size={ROW_ICON} row fit />}
            <span className="acpmux-session-info-row__name">{name}</span>
            {look === "thin" && !locked && track}
            {locked ? (
              <button
                type="button"
                className="acpmux-session-info-link acpmux-session-info-row__end"
                onClick={locked.onClick}
              >
                {t("hybrid.blocked.no-plan")}
              </button>
            ) : (
              look !== "split" && (
                <span className="acpmux-session-info-row__end acpmux-local-share__value">{percent}</span>
              )
            )}
          </div>
        )}
      </WithFacts>
      {(look !== "thin" || locked) && (
        <div className="acpmux-local-share__body">
          {track}
          <div className="acpmux-local-share__ends" aria-hidden="true">
            <span>{look === "split" ? `${t("hybrid.localShare.mac")} ${percent}` : t("hybrid.localShare.mac")}</span>
            <span>
              {look === "split" ? `${t("hybrid.localShare.cloud")} ${cloudPercent}` : t("hybrid.localShare.cloud")}
            </span>
          </div>
        </div>
      )}
    </li>
  );
}
