// The Reading Settings popover: opened by the toolbar's Aa button. Surfaces everyday controls
// (typeface specimen tiles, A-/A+ font size stepper, paper theme swatches, and column width) at
// rest while folding fine spacing and table wrapping behind one disclosure row. Every control maps
// to a `markdown.*` settings key (settings.ts MARKDOWN_READING) and updates live.
import { useEffect, useId, useRef, type CSSProperties, type PointerEvent, type ReactNode } from "react";
import { Button } from "../../ui/Button";
import { Disclosure } from "../../ui/Disclosure";
import { Popover, type UiAnchor } from "../../ui/Popover";
import { Tooltip } from "../../ui/Tooltip";
import { intl } from "../../ui/intl";
import { watchPress } from "../../ui/pressRelease";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { rangeDrag } from "../../ui/rangeRelease";
import type { Strings } from "../shared/i18n";
import {
  MARKDOWN_READING,
  markdownReadingValues,
  type MarkdownFontPreset,
  type MarkdownReadingOption,
  type MarkdownReadingValues,
  type MarkdownTables,
  type MarkdownTheme,
} from "./settings";
import { L } from "./strings";
import { WidthField } from "./WidthField";

/** What the popover changes: one option's value, or reset every option. */
export interface ReadingSettingsActions {
  set(option: MarkdownReadingOption, value: number | boolean | string): void;
  reset(): void;
}

export interface ReadingSettingsProps {
  open: boolean;
  onOpenChange(open: boolean): void;
  anchor: UiAnchor;
  settings: unknown;
  strings: Strings;
  actions: ReadingSettingsActions;
  onPrint?(): void;
}

/** A number shown with at most two decimals and no trailing zeros. */
const shown = (value: number) => String(Number(value.toFixed(2)));

/** Percentage position of a value within a slider range, for the fill track and default notch. */
const rangePercent = (value: number, range: { min: number; max: number }) =>
  `${(((value - range.min) / (range.max - range.min)) * 100).toFixed(2)}%`;

const isModified = (values: MarkdownReadingValues) => {
  const r = MARKDOWN_READING;
  return (
    values.width !== r.width.default ||
    values.fullWidth !== r.fullWidth.default ||
    values.fontSize !== r.fontSize.default ||
    values.fontPreset !== r.fontPreset.default ||
    values.lineHeight !== r.lineHeight.default ||
    values.paragraph !== r.paragraph.default ||
    values.codeScale !== r.codeScale.default ||
    values.tables !== r.tables.default ||
    values.theme !== r.theme.default
  );
};

/** Pixels of pointer travel per point while scrubbing the font size readout. */
const FONT_SIZE_SCRUB_PX = 6;

export function ReadingSettings({
  open,
  onOpenChange,
  anchor,
  settings,
  strings,
  actions,
  onPrint,
}: ReadingSettingsProps) {
  const { t, format } = strings;
  const percent = intl.NumberFormat(strings.language, { style: "percent", maximumFractionDigits: 0 });
  const values = markdownReadingValues(settings);
  const r = MARKDOWN_READING;
  const dirty = isModified(values);
  const sizeScrub = useRef<{ x: number; from: number; last: number; pointerId: number; target: HTMLElement } | null>(
    null,
  );
  const stopSizeScrub = useRef<() => void>(undefined);
  const printFrame = useRef<{ view: Window; id: number } | null>(null);
  const stopPrintVisibility = useRef<(() => void) | undefined>(undefined);

  const cancelPendingPrint = () => {
    if (printFrame.current) {
      printFrame.current.view.cancelAnimationFrame?.(printFrame.current.id);
      printFrame.current = null;
    }
    stopPrintVisibility.current?.();
    stopPrintVisibility.current = undefined;
  };

  const endSizeScrub = () => {
    stopSizeScrub.current?.();
    stopSizeScrub.current = undefined;
    const active = sizeScrub.current;
    if (!active) return;
    sizeScrub.current = null;
    if (active.target.hasPointerCapture?.(active.pointerId)) active.target.releasePointerCapture(active.pointerId);
  };

  useEffect(
    () => () => {
      endSizeScrub();
      cancelPendingPrint();
    },
    [],
  );

  const stepFontSize = (delta: number) => {
    const next = Math.min(r.fontSize.max, Math.max(r.fontSize.min, values.fontSize + delta));
    if (next !== values.fontSize) actions.set("fontSize", next);
  };

  const onSizeScrubStart = (event: PointerEvent<HTMLElement>) => {
    if (event.button !== 0 || isPageHidden(event.currentTarget.ownerDocument)) return;
    event.preventDefault();
    endSizeScrub();
    const target = event.currentTarget;
    const pointerId = event.pointerId;
    target.setPointerCapture?.(pointerId);
    sizeScrub.current = { x: event.clientX, from: values.fontSize, last: values.fontSize, pointerId, target };
    stopSizeScrub.current = watchPress(target.ownerDocument, {
      pointerId,
      end: endSizeScrub,
    });
  };

  const onSizeScrubMove = (event: PointerEvent<HTMLElement>) => {
    if (isPageHidden(event.currentTarget.ownerDocument)) return;
    const state = sizeScrub.current;
    if (!state || event.pointerId !== state.pointerId) return;
    const steps = Math.trunc((event.clientX - state.x) / FONT_SIZE_SCRUB_PX);
    const next = Math.min(r.fontSize.max, Math.max(r.fontSize.min, state.from + steps * r.fontSize.step));
    if (next === state.last) return;
    state.last = next;
    actions.set("fontSize", next);
  };

  const spacingSummary = `${shown(values.lineHeight)} · ${percent.format(values.paragraph)} · ${
    values.tables === "scroll" ? t(L.readingTablesScroll) : t(L.readingTablesWrap)
  }`;

  const fontOptions: Array<[MarkdownFontPreset, string]> = [
    ["system", t(L.readingFontSystem)],
    ["serif", t(L.readingFontSerif)],
    ["mono", t(L.readingFontMono)],
  ];

  const themeOptions: Array<[MarkdownTheme, string]> = [
    ["app", t(L.readingThemeApp)],
    ["light", t(L.readingThemeLight)],
    ["dark", t(L.readingThemeDark)],
  ];

  const tableOptions: Array<[MarkdownTables, string]> = [
    ["scroll", t(L.readingTablesScroll)],
    ["wrap", t(L.readingTablesWrap)],
  ];

  return (
    <Popover
      open={open}
      onOpenChange={(next) => onOpenChange(next)}
      anchor={anchor}
      label={t(L.readingTitle)}
      className="md-reading"
      side="bottom"
    >
      <div className="md-reading-body">
        <fieldset className="md-reading-fonts" aria-label={t(L.readingFont)}>
          {fontOptions.map(([option, text]) => (
            <Button
              key={option}
              bare
              className="md-reading-font-tile"
              aria-pressed={values.fontPreset === option}
              onClick={() => actions.set("fontPreset", option)}
            >
              <span className="md-reading-font-glyph" data-font={option} aria-hidden="true">
                Aa
              </span>
              <span className="md-reading-font-name">{text}</span>
            </Button>
          ))}
        </fieldset>

        <fieldset className="md-reading-size" aria-label={t(L.readingFontSize)}>
          <Button
            bare
            className="md-reading-size-btn md-reading-size-dec"
            aria-label={t(L.readingFontSizeDecrease)}
            disabled={values.fontSize <= r.fontSize.min}
            onClick={() => stepFontSize(-r.fontSize.step)}
          >
            <span aria-hidden="true">A−</span>
          </Button>
          <output
            className="md-reading-size-value md-width-scrub"
            onPointerDown={onSizeScrubStart}
            onPointerMove={onSizeScrubMove}
          >
            {format(L.readingPoints, shown(values.fontSize))}
          </output>
          <Button
            bare
            className="md-reading-size-btn md-reading-size-inc"
            aria-label={t(L.readingFontSizeIncrease)}
            disabled={values.fontSize >= r.fontSize.max}
            onClick={() => stepFontSize(r.fontSize.step)}
          >
            <span aria-hidden="true">A+</span>
          </Button>
        </fieldset>

        <div className="md-reading-section">
          <span className="md-reading-section-label">{t(L.readingTheme)}</span>
          <fieldset className="md-reading-themes" aria-label={t(L.readingTheme)}>
            {themeOptions.map(([option, text]) => (
              <Button
                key={option}
                bare
                className="md-reading-theme-btn"
                aria-pressed={values.theme === option}
                onClick={() => actions.set("theme", option)}
              >
                <span className="md-reading-swatch-glyph" data-swatch={option} aria-hidden="true" />
                <span className="md-reading-theme-label">{text}</span>
              </Button>
            ))}
          </fieldset>
        </div>

        <WidthField
          width={values.width}
          fullWidth={values.fullWidth}
          strings={strings}
          setWidth={(width) => {
            if (values.fullWidth) actions.set("fullWidth", false);
            actions.set("width", width);
          }}
          setFullWidth={(fullWidth) => actions.set("fullWidth", fullWidth)}
        />

        <hr className="md-reading-divider" />

        <Disclosure
          className="md-reading-disclosure"
          label={
            <>
              <span className="md-reading-disclosure-lead">
                <ChevronIcon />
                <span>{t(L.readingSpacing)}</span>
              </span>
              <span className="md-reading-disclosure-summary">{spacingSummary}</span>
            </>
          }
        >
          <div className="md-reading-advanced">
            <Slider
              label={t(L.readingLineHeight)}
              value={values.lineHeight}
              range={r.lineHeight}
              display={shown(values.lineHeight)}
              onChange={(value) => actions.set("lineHeight", value)}
            />
            <Slider
              label={t(L.readingParagraph)}
              value={values.paragraph}
              range={r.paragraph}
              display={percent.format(values.paragraph)}
              onChange={(value) => actions.set("paragraph", value)}
            />
            <Slider
              label={t(L.readingCodeSize)}
              value={values.codeScale}
              range={r.codeScale}
              display={percent.format(values.codeScale)}
              onChange={(value) => actions.set("codeScale", value)}
            />
            <div className="md-reading-inline-row">
              <span className="md-reading-section-label">{t(L.readingTables)}</span>
              <fieldset className="md-reading-mini-seg" aria-label={t(L.readingTables)}>
                {tableOptions.map(([option, text]) => (
                  <Button
                    key={option}
                    bare
                    className="md-reading-mini-btn"
                    aria-pressed={values.tables === option}
                    onClick={() => actions.set("tables", option)}
                  >
                    {text}
                  </Button>
                ))}
              </fieldset>
            </div>
          </div>
        </Disclosure>

        <div className="md-reading-footer">
          {onPrint ? (
            <Tooltip label={t(L.printTitle)}>
              <Button
                bare
                className="md-reading-foot-btn md-print-button"
                onClick={(event) => {
                  onOpenChange(false);
                  const doc = event.currentTarget.ownerDocument;
                  if (isPageHidden(doc)) return;
                  cancelPendingPrint();
                  const view = doc.defaultView ?? window;
                  stopPrintVisibility.current = onPageVisibilityChange((hidden) => {
                    if (hidden) cancelPendingPrint();
                  }, doc);
                  const id = view.requestAnimationFrame(() => {
                    printFrame.current = null;
                    stopPrintVisibility.current?.();
                    stopPrintVisibility.current = undefined;
                    if (!isPageHidden(doc)) onPrint();
                  });
                  printFrame.current = { view, id };
                }}
              >
                <PrintIcon />
                <span>{t(L.print)}</span>
              </Button>
            </Tooltip>
          ) : (
            <span />
          )}
          <Button
            bare
            className="md-reading-foot-btn"
            data-dirty={dirty || undefined}
            disabled={!dirty}
            onClick={() => actions.reset()}
          >
            <ResetIcon />
            <span>{t(L.readingReset)}</span>
          </Button>
        </div>
      </div>
    </Popover>
  );
}

function Row({ label, id, value, children }: { label: string; id: string; value?: string; children: ReactNode }) {
  return (
    <div className="md-reading-row">
      <label className="md-reading-label" htmlFor={id}>
        {label}
      </label>
      {value !== undefined ? (
        <output className="md-reading-value" htmlFor={id}>
          {value}
        </output>
      ) : null}
      {children}
    </div>
  );
}

function Slider({
  label,
  value,
  range,
  display,
  disabled,
  onChange,
}: {
  label: string;
  value: number;
  range: { default: number; min: number; max: number; step: number };
  display: string;
  disabled?: boolean;
  onChange(value: number): void;
}) {
  const id = useId();
  const sliderStyle = { "--md-slider-pct": rangePercent(value, range) } as CSSProperties;
  const tickStyle = { insetInlineStart: rangePercent(range.default, range) } as CSSProperties;
  return (
    <Row label={label} id={id} value={display}>
      <div className="md-reading-slider-wrap">
        <span className="md-reading-slider-tick" style={tickStyle} aria-hidden="true" />
        <input
          id={id}
          aria-label={label}
          className="md-reading-slider"
          style={sliderStyle}
          type="range"
          // Ends a drag whose release the page never hears (rangeRelease.ts).
          {...rangeDrag()}
          min={range.min}
          max={range.max}
          step={range.step}
          value={value}
          disabled={disabled}
          onChange={(event) => onChange(Number(event.currentTarget.value))}
        />
      </div>
    </Row>
  );
}

function ChevronIcon() {
  return (
    <svg
      className="md-reading-chevron"
      width="12"
      height="12"
      viewBox="0 0 12 12"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M4.5 3L7.5 6L4.5 9" />
    </svg>
  );
}

function PrintIcon() {
  return (
    <svg
      width="14"
      height="14"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.4"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M4 6V2.5h8V6" />
      <rect x="2.5" y="6" width="11" height="5.5" rx="1.5" />
      <path d="M4.5 10h7v3.5h-7z" />
    </svg>
  );
}

function ResetIcon() {
  return (
    <svg
      width="14"
      height="14"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.45"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M3.5 8a4.5 4.5 0 1 0 1.2-3.1L3 6.5" />
      <path d="M3 3v3.5h3.5" />
    </svg>
  );
}
