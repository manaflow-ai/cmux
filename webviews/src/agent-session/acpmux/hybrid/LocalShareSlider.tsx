// AutoCloud's share of this Mac (autocloud.localShare, 1-99%): one render-only slider that
// Settings > Cloud and the chat's session info both draw (Leo, 2026-11-29: "a cohesively styled,
// maybe globally accessible slider of sorts saying how much of your existing computer you want
// autocloud to be allowed to use? say like minimum 1%, maximum 99%?"). It holds only the thumb
// while a drag is under way; the caller writes the value on release (`onCommit`, once per drag or
// key press) and gates it (`disabled` while AutoCloud is off). Placeholder shape the lane agreed
// on (value, onCommit, disabled); the session info pane's styling lands on this file.
import { useEffect, useRef, useState } from "react";
import { rangeFill } from "../../../pages/settings/format";
import { rangeDrag } from "../../../ui/rangeRelease";
import "./localShareSlider.css";

export const LOCAL_SHARE_MIN = 1;
export const LOCAL_SHARE_MAX = 99;
export const LOCAL_SHARE_DEFAULT = 50;

export type LocalShareSliderProps = {
  /** The stored whole percent, or null when unset (the thumb sits on the default). */
  value: number | null;
  onCommit: (percent: number) => void;
  disabled?: boolean;
  /** The id of the label that names the slider (a settings row's title). */
  labelId?: string;
  /** The label when no `labelId` names it. */
  label?: string;
};

export const clampShare = (percent: number) =>
  Math.min(Math.max(Math.round(percent), LOCAL_SHARE_MIN), LOCAL_SHARE_MAX);

export function LocalShareSlider({ value, onCommit, disabled = false, labelId, label }: LocalShareSliderProps) {
  const [drag, setDrag] = useState<number | null>(null);
  const pending = useRef<number | null>(null);
  const slider = useRef<HTMLInputElement | null>(null);
  const stored = value === null ? null : clampShare(value);
  const current = drag ?? stored ?? LOCAL_SHARE_DEFAULT;
  const release = () => {
    const next = pending.current;
    if (next === null) return;
    pending.current = null;
    setDrag(null);
    if (next !== stored) onCommit(next);
  };
  const releaseRef = useRef(release);
  releaseRef.current = release;
  // The native `change` fires once when a drag or a track click ends; React's onChange is `input`.
  useEffect(() => {
    const element = slider.current;
    if (!element) return;
    const onRelease = () => releaseRef.current();
    element.addEventListener("change", onRelease);
    return () => element.removeEventListener("change", onRelease);
  }, []);
  return (
    <span className="local-share-slider" data-disabled={disabled ? "" : undefined}>
      <input
        ref={slider}
        type="range"
        className="slider"
        min={LOCAL_SHARE_MIN}
        max={LOCAL_SHARE_MAX}
        step={1}
        value={current}
        style={rangeFill(current, LOCAL_SHARE_MIN, LOCAL_SHARE_MAX)}
        disabled={disabled}
        aria-labelledby={labelId}
        aria-label={labelId ? undefined : label}
        aria-valuetext={`${current}%`}
        onChange={(event) => {
          const next = clampShare(Number(event.currentTarget.value));
          pending.current = next;
          setDrag(next);
        }}
        {...rangeDrag({ end: release })}
        onKeyUp={release}
      />
      <output className="local-share-value" aria-hidden="true">
        {current}%
      </output>
    </span>
  );
}
