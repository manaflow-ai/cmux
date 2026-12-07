// The Reading Settings text width control: a scrubbable label, a compact inline typed field
// (accepting `120`, `120ch`, `1600pt`, or `72*2`, plus Up/Down and Shift+Up/Down stepping),
// and a 4-stop quick preset bar (Narrow, Comfortable, Wide, Full Width).
import { useEffect, useId, useRef, useState, type KeyboardEvent, type PointerEvent } from "react";
import { Button } from "../../ui/Button";
import { watchPress } from "../../ui/pressRelease";
import type { Strings } from "../shared/i18n";
import {
  MARKDOWN_READING,
  MARKDOWN_WIDTH_PRESETS,
  clampWidth,
  markdownWidthPreset,
  measureCharacterWidth,
  parseWidthInput,
  type MarkdownWidthPreset,
} from "./settings";
import { L } from "./strings";

export interface WidthFieldProps {
  width: number;
  fullWidth: boolean;
  strings: Strings;
  /** A new width in characters; also leaves full width. */
  setWidth(width: number): void;
  setFullWidth(fullWidth: boolean): void;
  /** One character of the reading font in CSS pixels (for `pt` input); measured on the page by default. */
  characterWidth?: () => number;
}

const QUICK_PRESETS: ReadonlyArray<{
  id: Exclude<MarkdownWidthPreset, "extraWide" | "ultraWide" | "custom">;
  label: string;
}> = [
  { id: "narrow", label: L.readingWidthNarrow },
  { id: "comfortable", label: L.readingWidthComfortable },
  { id: "wide", label: L.readingWidthWide },
  { id: "fullWidth", label: L.readingFullWidth },
];

/** Pixels of pointer travel per character while scrubbing the label. */
const SCRUB_PIXELS_PER_STEP = 2;

export function WidthField({ width, fullWidth, strings, setWidth, setFullWidth, characterWidth }: WidthFieldProps) {
  const { t } = strings;
  const id = useId();
  const input = useRef<HTMLInputElement>(null);
  const [draft, setDraft] = useState<string | null>(null);
  const [invalid, setInvalid] = useState(false);
  const [prevWidth, setPrevWidth] = useState(width);
  const [prevFullWidth, setPrevFullWidth] = useState(fullWidth);
  if (width !== prevWidth || fullWidth !== prevFullWidth) {
    setPrevWidth(width);
    setPrevFullWidth(fullWidth);
    if (invalid) setInvalid(false);
  }
  const scrub = useRef<{ x: number; from: number; last: number; pointerId: number; label: HTMLElement } | null>(null);
  const stopScrub = useRef<() => void>(undefined);

  const endScrub = () => {
    stopScrub.current?.();
    stopScrub.current = undefined;
    const active = scrub.current;
    if (!active) return;
    scrub.current = null;
    if (active.label.hasPointerCapture?.(active.pointerId)) active.label.releasePointerCapture(active.pointerId);
  };

  useEffect(() => endScrub, []);
  const range = MARKDOWN_READING.width;
  const chPixels = () => (characterWidth ?? (() => measureCharacterWidth()))();
  const preset = markdownWidthPreset({ width, fullWidth });

  const apply = (next: number) => {
    const clamped = clampWidth(next);
    if (clamped !== width || fullWidth) setWidth(clamped);
    return clamped;
  };

  const commit = () => {
    if (draft === null) return;
    const parsed = parseWidthInput(draft, chPixels());
    setDraft(null);
    if (parsed === null) {
      setInvalid(true);
      return;
    }
    setInvalid(false);
    apply(parsed);
  };

  const onKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Enter") {
      event.preventDefault();
      commit();
      input.current?.select();
    } else if (event.key === "Escape" && draft !== null) {
      // Revert only; a second Escape closes the popover.
      event.preventDefault();
      event.stopPropagation();
      setDraft(null);
      setInvalid(false);
    } else if (event.key === "ArrowUp" || event.key === "ArrowDown") {
      event.preventDefault();
      const base = draft !== null ? (parseWidthInput(draft, chPixels()) ?? width) : width;
      const step = (event.shiftKey ? range.bigStep : range.step) * (event.key === "ArrowUp" ? 1 : -1);
      setDraft(null);
      setInvalid(false);
      apply(base + step);
    }
  };

  const onScrubStart = (event: PointerEvent<HTMLElement>) => {
    if (event.button !== 0) return;
    event.preventDefault();
    endScrub();
    const label = event.currentTarget;
    const pointerId = event.pointerId;
    label.setPointerCapture?.(pointerId);
    scrub.current = { x: event.clientX, from: width, last: width, pointerId, label };
    // The scrub ends where its press does, also where the page never hears the pointerup (released
    // over another window, or after the window lost focus mid-scrub): pressRelease.ts.
    stopScrub.current = watchPress(label.ownerDocument, {
      pointerId,
      end: endScrub,
    });
  };
  const onScrubMove = (event: PointerEvent<HTMLElement>) => {
    const state = scrub.current;
    if (!state || event.pointerId !== state.pointerId) return;
    const steps = Math.trunc((event.clientX - state.x) / SCRUB_PIXELS_PER_STEP);
    const next = clampWidth(state.from + steps * (event.shiftKey ? range.bigStep : range.step));
    if (next === state.last && !fullWidth) return;
    state.last = next;
    setDraft(null);
    setInvalid(false);
    setWidth(next);
  };

  const choosePreset = (value: string) => {
    setDraft(null);
    setInvalid(false);
    if (value === "fullWidth") {
      setFullWidth(true);
      return;
    }
    const chosen = MARKDOWN_WIDTH_PRESETS.find((option) => option.id === value);
    if (chosen && "width" in chosen) setWidth(chosen.width);
  };

  return (
    <div className="md-reading-section md-width">
      <div className="md-width-head">
        <label
          className="md-reading-section-label md-width-scrub"
          htmlFor={id}
          onPointerDown={onScrubStart}
          onPointerMove={onScrubMove}
        >
          {t(L.readingWidth)}
        </label>
        <div className="md-width-field" data-invalid={invalid || undefined} data-dimmed={fullWidth || undefined}>
          <input
            ref={input}
            id={id}
            className="md-width-input"
            type="text"
            inputMode="decimal"
            spellCheck={false}
            autoComplete="off"
            aria-label={t(L.readingWidth)}
            aria-invalid={invalid || undefined}
            title={t(L.readingWidthHint)}
            value={draft ?? String(width)}
            onFocus={(event) => event.currentTarget.select()}
            onChange={(event) => setDraft(event.currentTarget.value)}
            onBlur={commit}
            // ui-allow: the width field's own editing keys (Return applies, Esc puts the value back, Up and Down step), as a design tool's dimension field.
            onKeyDown={onKeyDown}
          />
          <span className="md-width-unit" aria-hidden="true">
            {t(L.readingWidthUnit)}
          </span>
        </div>
      </div>
      <fieldset className="md-width-presets" aria-label={t(L.readingWidthPresets)}>
        {QUICK_PRESETS.map((option) => (
          <Button
            key={option.id}
            bare
            className="md-width-preset"
            aria-pressed={preset === option.id}
            onClick={() => choosePreset(option.id)}
          >
            {t(option.label)}
          </Button>
        ))}
      </fieldset>
    </div>
  );
}
