import { focusRoute } from "./focusRoute";
import { useId, useMemo, useRef, useState, type PointerEvent } from "react";
import { Button } from "./Button";
import { Tooltip } from "./Tooltip";
import { TEXT_SIZE_RANGE, textSizeChoices, type TextSizeStep } from "./textSize";
import "./textSizeRail.css";

interface TextSizeRailProps {
  label: string;
  steps?: Record<TextSizeStep, string>;
  body: number;
  value: number | null;
  onSize: (points: number | null) => void;
  disabled?: boolean;
  showLabel?: boolean;
}

// Density supplies a default, but the same number of points always lands
// at the same place. Each mark is two points, with a step in between.
const explicitSizes = Array.from(
  { length: TEXT_SIZE_RANGE.max - TEXT_SIZE_RANGE.min + 1 },
  (_, i) => TEXT_SIZE_RANGE.min + i,
);

export function TextSizeRail({ label, steps, body, value, onSize, disabled, showLabel }: TextSizeRailProps) {
  const name = useId();
  const [drag, setDrag] = useState<number | null>(null);
  const lastStop = useRef<number | null>(null);
  const trackRect = useRef<DOMRect | null>(null);
  // The control steps in whole points. Default still clears the override so
  // the app can use its exact density scale (e.g. 12.6 pt for Compact).
  const base = Math.round(body);
  const { sizes, presetStepByPoints } = useMemo(() => {
    const nextSizes =
      base < TEXT_SIZE_RANGE.min
        ? [base, ...explicitSizes]
        : base > TEXT_SIZE_RANGE.max
          ? [...explicitSizes, base]
          : explicitSizes;
    const choices = textSizeChoices(body);
    const map = new Map<number, TextSizeStep>();
    for (let i = 0; i < choices.length; i += 1) {
      const choice = choices[i]!;
      const stopPoints = choice.points ?? base;
      if (!map.has(stopPoints)) map.set(stopPoints, choice.step);
    }
    return { sizes: nextSizes, presetStepByPoints: map };
  }, [body, base]);
  const points = value ?? base;
  const shown = drag ?? points;
  let smaller: number | undefined;
  for (let i = sizes.length - 1; i >= 0; i -= 1) {
    const candidate = sizes[i]!;
    if (candidate < points) {
      smaller = candidate;
      break;
    }
  }
  let larger: number | undefined;
  for (let i = 0; i < sizes.length; i += 1) {
    const candidate = sizes[i]!;
    if (candidate > points) {
      larger = candidate;
      break;
    }
  }
  const choose = (size: number) => onSize(size === base ? null : size);

  function slide(event: PointerEvent<HTMLDivElement>, refreshRect = false) {
    const track = event.currentTarget;
    const rect = refreshRect || !trackRect.current ? track.getBoundingClientRect() : trackRect.current;
    if (refreshRect) trackRect.current = rect;
    const index = Math.floor(((event.clientX - rect.left) / rect.width) * sizes.length);
    const size = sizes[Math.max(0, Math.min(sizes.length - 1, index))]!;
    if (lastStop.current === size) return;
    // Send changes as we cross stops so the workspace updates during the
    // drag. Holding still or releasing over the same stop adds no write.
    const previous = lastStop.current ?? points;
    lastStop.current = size;
    setDrag(size);
    if (previous !== size || (size === base && value !== null)) choose(size);
  }

  return (
    <div className="ui-size-rail" data-stacked={showLabel || undefined}>
      {showLabel && <span className="ui-size-rail-label">{label}</span>}
      <div className="ui-size-rail-controls" dir="ltr">
        <Button
          bare
          className="ui-size-rail-end"
          aria-label={steps?.smaller ?? "Smaller text size"}
          disabled={disabled || smaller === undefined}
          onClick={() => smaller !== undefined && choose(smaller)}
        >
          A
        </Button>
        <div
          className="ui-size-rail-track"
          role="radiogroup"
          aria-label={label}
          aria-disabled={disabled}
          onPointerDown={(event) => {
            if (disabled || !event.isPrimary || event.button !== 0) return;
            event.currentTarget.setPointerCapture(event.pointerId);
            slide(event, true);
          }}
          onPointerMove={(event) => {
            if (!disabled && event.isPrimary && event.currentTarget.hasPointerCapture(event.pointerId)) slide(event);
          }}
          onLostPointerCapture={() => {
            trackRect.current = null;
            lastStop.current = null;
            setDrag(null);
          }}
          onPointerUp={(event) => {
            if (disabled || !event.isPrimary || !event.currentTarget.hasPointerCapture(event.pointerId)) return;
            slide(event);
            trackRect.current = null;
            focusRoute(
              event.currentTarget.querySelector<HTMLInputElement>(`input[value="${lastStop.current}"]`),
              "person",
              "finish text size drag",
              { preventScroll: true },
            );
          }}
        >
          {sizes.map((pointsAtStop) => {
            const step = presetStepByPoints.get(pointsAtStop);
            const size = `${pointsAtStop} pt`;
            const title = steps && pointsAtStop === base ? `${steps.default} (${size})` : size;
            return (
              <Tooltip
                key={pointsAtStop}
                label={title}
                disabled={disabled || drag !== null || shown === pointsAtStop}
                /* tooltip-allow: preview a different size before selecting it */
              >
                <label className="ui-size-rail-stop">
                  <input
                    type="radio"
                    name={name}
                    value={pointsAtStop}
                    data-text-size={step ?? pointsAtStop}
                    aria-label={title}
                    checked={points === pointsAtStop}
                    disabled={disabled}
                    onClick={(event) => {
                      focusRoute(event.currentTarget, "person", "select text size", { preventScroll: true });
                      // An explicit size can become the new density's default.
                      // Re-selecting a checked radio does not fire onChange.
                      if (value === base && pointsAtStop === base) choose(base);
                    }}
                    onChange={() => choose(pointsAtStop)}
                  />
                  <span aria-hidden="true" />
                </label>
              </Tooltip>
            );
          })}
          <span
            className="ui-size-rail-thumb"
            aria-hidden="true"
            style={{ left: `${((Math.max(0, sizes.indexOf(Math.round(shown))) + 0.5) / sizes.length) * 100}%` }}
          />
        </div>
        <Button
          bare
          className="ui-size-rail-end"
          aria-label={steps?.larger ?? "Larger text size"}
          disabled={disabled || larger === undefined}
          onClick={() => larger !== undefined && choose(larger)}
        >
          A
        </Button>
      </div>
      <output className="ui-size-rail-value" dir="ltr" aria-live="polite">
        {shown} pt
      </output>
    </div>
  );
}
