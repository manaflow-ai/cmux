// AutoCloud's share of this Mac (autocloud.localShare, 1-99%): one render-only slider that
// Settings > Cloud and the chat's session info both draw (Leo, 2026-11-29: "a cohesively styled,
// maybe globally accessible slider of sorts saying how much of your existing computer you want
// autocloud to be allowed to use? say like minimum 1%, maximum 99%?"). Never in the sidebar ("dont
// put slider on teh sidebar"). It holds only the thumb while a drag is under way; the caller writes
// the value on release (`onCommit`, once per drag or key press) and gates it (`disabled` while
// AutoCloud is off or there is no plan; the call site's useCloudGate names why).
//
// Looks: unset, Settings' own range beside its percent; `minimal` (chosen for session info), the
// reasoning slider's track in its quiet style (composerControls.css `.acpmux-effort-*`, the 16 px
// thin-ringed thumb); `reasoning`, that slider exactly; `split`, the track in two parts, this Mac's
// and Cloud's, each with its number. LocalShareRow seats a look in session info's Environment list,
// where Remote Control's row was.
import { useEffect, useRef, useState, type CSSProperties, type ReactNode } from "react";
import { rangeFill } from "../../../pages/settings/format";
import { rangeDrag } from "../../../ui/rangeRelease";
import { WithFacts } from "../chips/FactsHoverCard";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
// The reasoning slider's sheet; Settings loads this control without the composer.
import "../composerControls.css";
import "./localShareSlider.css";
import { clampShare, LOCAL_SHARE_DEFAULT, LOCAL_SHARE_MAX, LOCAL_SHARE_MIN } from "./localShare";

export type LocalShareLook = "minimal" | "reasoning" | "split";

export type LocalShareSliderProps = {
  /** The stored whole percent, or null when unset (the thumb sits on the default). */
  value: number | null;
  onCommit: (percent: number) => void;
  disabled?: boolean;
  /** Unset: Settings' range and percent. Else the reasoning slider's track (see the file's head). */
  look?: LocalShareLook;
  /** The id of the label that names the slider (a settings row's title). */
  labelId?: string;
  /** The label when no `labelId` names it. */
  label?: string;
};

export function LocalShareSlider({ value, onCommit, disabled = false, look, labelId, label }: LocalShareSliderProps) {
  const t = useT();
  const [drag, setDrag] = useState<number | null>(null);
  const slider = useRef<HTMLInputElement | null>(null);
  const stored = value === null ? null : clampShare(value);
  const current = drag ?? stored ?? LOCAL_SHARE_DEFAULT;
  const release = () => {
    const next = drag;
    if (next === null) return;
    setDrag(null);
    if (next !== stored) onCommit(next);
  };
  const releaseRef = useRef(release);
  useEffect(() => {
    releaseRef.current = release;
  });
  // The native `change` fires once when a drag or a track click ends; React's onChange is `input`.
  useEffect(() => {
    const element = slider.current;
    if (!element) return;
    const onRelease = () => releaseRef.current();
    element.addEventListener("change", onRelease);
    return () => element.removeEventListener("change", onRelease);
  }, []);
  const range = (
    <input
      ref={slider}
      type="range"
      className={look ? "acpmux-effort-range" : "slider"}
      min={LOCAL_SHARE_MIN}
      max={LOCAL_SHARE_MAX}
      step={1}
      value={current}
      style={look ? undefined : rangeFill(current, LOCAL_SHARE_MIN, LOCAL_SHARE_MAX)}
      disabled={disabled}
      aria-labelledby={labelId}
      aria-label={labelId ? undefined : label}
      aria-valuetext={look ? t("hybrid.localShare.valueText", { percent: current }) : `${current}%`}
      onChange={(event) => setDrag(clampShare(Number(event.currentTarget.value)))}
      // Ends a drag whose release the page never hears (rangeRelease.ts).
      {...rangeDrag({ end: release })}
      onKeyUp={release}
    />
  );
  if (!look) {
    return (
      <span className="local-share-slider" data-disabled={disabled ? "" : undefined}>
        {range}
        <output className="local-share-value" aria-hidden="true">
          {current}%
        </output>
      </span>
    );
  }
  const split = look === "split";
  const percent = (n: number) => t("hybrid.localShare.percent", { percent: n });
  const fill = {
    "--acpmux-effort": (current - LOCAL_SHARE_MIN) / (LOCAL_SHARE_MAX - LOCAL_SHARE_MIN),
  } as CSSProperties;
  return (
    <span className="acpmux-local-share-track" data-look={look} data-disabled={disabled ? "" : undefined}>
      <span
        className="acpmux-effort-track acpmux-local-share__track"
        data-slider-style={look === "reasoning" ? undefined : "minimal"}
        data-look={look}
        style={fill}
      >
        <span className="acpmux-effort-fill" />
        {split ? <span className="acpmux-local-share__rest" /> : <span className="acpmux-effort-thumb" />}
        {range}
      </span>
      <span className="acpmux-effort-ends" aria-hidden="true">
        <span>{split ? `${t("hybrid.localShare.mac")} ${percent(current)}` : t("hybrid.localShare.mac")}</span>
        <span>
          {split ? `${t("hybrid.localShare.cloud")} ${percent(100 - current)}` : t("hybrid.localShare.cloud")}
        </span>
      </span>
    </span>
  );
}

const ROW_ICON = rowIconSize(12);

/// Session info's row for the share, in Remote Control's place (EnvironmentSection's
/// `inRemoteControl`): the name and percent over the track. `end` replaces the percent, e.g. the
/// call site's useCloudGate setup button while `disabled`.
export function LocalShareRow({
  value,
  onCommit,
  disabled = false,
  look = "minimal",
  end,
}: Omit<LocalShareSliderProps, "look" | "labelId" | "label"> & { look?: LocalShareLook; end?: ReactNode }) {
  const t = useT();
  const name = t("hybrid.localShare");
  const shown = value === null ? LOCAL_SHARE_DEFAULT : clampShare(value);
  return (
    <li
      className="acpmux-local-share"
      data-look={look}
      data-disabled={disabled ? "" : undefined}
      data-testid="session-info-local-share"
    >
      <WithFacts facts={[{ value: t("hybrid.localShare.help") }]}>
        {(facts) => (
          <div {...facts} className="acpmux-session-info-row acpmux-local-share__head">
            <Icon name="machine.mac" size={ROW_ICON} row fit />
            <span className="acpmux-session-info-row__name">{name}</span>
            {end ??
              (look !== "split" && (
                <span className="acpmux-session-info-row__end acpmux-local-share__value">
                  {t("hybrid.localShare.percent", { percent: shown })}
                </span>
              ))}
          </div>
        )}
      </WithFacts>
      <div className="acpmux-local-share__body">
        <LocalShareSlider value={value} onCommit={onCommit} disabled={disabled} look={look} label={name} />
      </div>
    </li>
  );
}
