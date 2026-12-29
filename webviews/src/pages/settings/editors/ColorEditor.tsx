import { getMediaQuery } from "../../../ui/mediaQuery";
import { observeRootAttributes } from "../../../ui/rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useEffect, useState } from "react";
import { Input } from "../../../ui/Input";
import { useSettingsSelector, useStore } from "../context";
import { inheritsWindowColor } from "../inheritance";
import { valueOf } from "../store";
import { t, text } from "../strings";
import { isHexColor } from "../validate";
import type { EditorProps } from "./types";

/** The window's own color, which an unset surface color shows in its swatch. */
const WINDOW_COLOR = "var(--cmux-window-background, var(--cmux-surface-background, Canvas))";
const DARK_MEDIA_QUERY = "(prefers-color-scheme: dark)";
const THEME_ATTRS = ["style", "class", "data-theme"] as const;
const HEX_RE = /^#([0-9a-f]{6})(?:[0-9a-f]{2})?$/i;
const RGB_RE = /^rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)/i;

type RGB = [number, number, number];

function parseRgb(raw: string): RGB | null {
  const value = raw.trim();
  if (!value) return null;
  const hex = value.match(HEX_RE);
  if (hex) {
    const n = Number.parseInt(hex[1]!, 16);
    return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
  }
  const rgb = value.match(RGB_RE);
  if (rgb) {
    return [
      Math.max(0, Math.min(255, Math.round(Number(rgb[1])))),
      Math.max(0, Math.min(255, Math.round(Number(rgb[2])))),
      Math.max(0, Math.min(255, Math.round(Number(rgb[3])))),
    ];
  }
  return null;
}

function toHex([r, g, b]: RGB): string {
  const byte = (n: number) =>
    Math.max(0, Math.min(255, Math.round(n)))
      .toString(16)
      .padStart(2, "0");
  return `#${byte(r)}${byte(g)}${byte(b)}`.toUpperCase();
}

function mixRgb(a: RGB, b: RGB, t: number): RGB {
  return [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t];
}

function luminance([r, g, b]: RGB): number {
  return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
}

function readThemeVar(name: string): RGB | null {
  if (typeof document === "undefined" || typeof getComputedStyle !== "function") return null;
  try {
    return parseRgb(getComputedStyle(document.documentElement).getPropertyValue(name));
  } catch {
    return null;
  }
}

function isDarkAppearance(): boolean {
  const bg = readThemeVar("--cmux-window-background") ?? readThemeVar("--cmux-surface-background");
  if (bg) return luminance(bg) <= 0.5;
  return getMediaQuery(DARK_MEDIA_QUERY)?.matches ?? false;
}

/** Resolved #RRGGBB default for a Chief bubble color (matches HomeThemePalette + HomePalette). */
function defaultBubbleHex(key: string, bubbleStyle: unknown): string | null {
  if (!key.startsWith("home.bubbleColors.")) return null;
  const dark = isDarkAppearance();
  if (bubbleStyle !== "theme") {
    switch (key) {
      case "home.bubbleColors.sent":
        return "#0284FE"; // colour-allow: iMessage sent bubble default hex
      case "home.bubbleColors.sentText":
        return "#FFFFFF"; // colour-allow: iMessage sent bubble text default hex
      case "home.bubbleColors.received":
        return dark ? "#3B3B3D" : "#E9E9EB"; // colour-allow: iMessage received bubble default hex
      case "home.bubbleColors.receivedText":
        return dark ? "#E1E1E1" : "#242424"; // colour-allow: iMessage received bubble text default hex
      default:
        return null;
    }
  }
  const bg =
    readThemeVar("--cmux-window-background") ??
    readThemeVar("--cmux-surface-background") ??
    (dark ? ([28, 28, 30] as RGB) : ([255, 255, 255] as RGB));
  const fg = readThemeVar("--cmux-text") ?? (dark ? ([245, 245, 247] as RGB) : ([29, 29, 31] as RGB));
  const accent = readThemeVar("--cmux-accent");
  const onAccent = readThemeVar("--cmux-on-accent");
  switch (key) {
    case "home.bubbleColors.sent":
      return toHex(accent ?? mixRgb(bg, fg, 0.22));
    case "home.bubbleColors.sentText":
      return toHex(accent ? (onAccent ?? (luminance(accent) > 0.5 ? [0, 0, 0] : [255, 255, 255])) : fg);
    case "home.bubbleColors.received":
      return toHex(mixRgb(bg, fg, 0.104));
    case "home.bubbleColors.receivedText":
      return toHex(mixRgb(bg, fg, 0.848));
    default:
      return null;
  }
}

function normalized(input: string): string {
  const trimmed = input.trim();
  return trimmed.startsWith("#") ? trimmed.toUpperCase() : `#${trimmed.toUpperCase()}`;
}

/**
 * Swatch (the native color well) + hex field + "Use Theme Color", which resets the key.
 * The well previews while its panel moves and commits on the native `change` event.
 */
export function ColorEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const [draft, setDraft] = useState<string | null>(null);
  const [invalid, setInvalid] = useState(false);
  const stored = typeof value === "string" ? normalized(value) : "";
  const alpha = stored.length === 9 ? stored.slice(7) : "";
  /** Writes `input`; resolves once the write settles (at once when there is nothing to write). */
  const commit = async (input: string) => {
    setDraft(null);
    if (input.trim() === "" || normalized(input) === stored) return setInvalid(false);
    if (!isHexColor(input.trim())) return setInvalid(true);
    setInvalid(false);
    await store.set(row.key, normalized(input));
  };
  const wellRef = (well: HTMLInputElement | null) => {
    if (!well) return;
    // Write first, then end the preview, so the app never flashes the old color (as NumberEditor).
    const onChange = () => void commit(well.value + alpha).finally(() => store.previewEnd(row.key));
    well.addEventListener("change", onChange);
    return () => well.removeEventListener("change", onChange);
  };
  const isBubbleColor = row.key.startsWith("home.bubbleColors.");
  const bubbleStyle = useSettingsSelector((state) => (isBubbleColor ? valueOf(state, "home.chiefBubbleStyle") : null));
  const [, setThemeTick] = useState(0);
  useEffect(() => {
    if (!isBubbleColor || typeof window === "undefined") return;
    const doc = typeof document !== "undefined" ? document : undefined;
    const bump = () => setThemeTick((n) => n + 1);
    const media = getMediaQuery(DARK_MEDIA_QUERY);
    let stopRoot: (() => void) | undefined;
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      media?.addEventListener?.("change", bump);
      stopRoot = observeRootAttributes(doc, THEME_ATTRS, bump);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      media?.removeEventListener?.("change", bump);
      stopRoot?.();
      stopRoot = undefined;
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        detach();
      } else {
        attach();
        bump();
      }
    }, doc);
    if (!isPageHidden(doc)) attach();
    return () => {
      stopVisibility();
      detach();
    };
  }, [isBubbleColor]);
  // A surface color while unset shows the window's color, dimmed, with a badge (never the
  // default label squeezed into the hex field). Bubble colors show the active Bubble Style's
  // resolved #RRGGBB hex value and swatch instead of "Bubble Style" or flat grey.
  const inherited = stored === "" && draft === null && inheritsWindowColor(row.key);
  const bubbleDefault = isBubbleColor ? defaultBubbleHex(row.key, bubbleStyle) : null;
  const swatchValue = stored ? stored.slice(0, 7).toLowerCase() : (bubbleDefault?.toLowerCase() ?? "#808080");
  const placeholder = inherited ? "" : (bubbleDefault ?? text(row.default_label));
  return (
    <span className="color-editor" data-inherited={inherited ? "" : undefined}>
      {inherited && <span className="inherit-badge">{t("settingsPage.inheritsWindow")}</span>}
      {inherited && (
        <svg className="swatch-inherited" aria-hidden="true" viewBox="0 0 26 22">
          <rect width="26" height="22" rx="5" fill={WINDOW_COLOR} />
        </svg>
      )}
      <input
        ref={wellRef}
        type="color"
        className="swatch"
        data-swatch=""
        value={swatchValue}
        disabled={disabled}
        aria-labelledby={labelId}
        onChange={(event) => store.preview(row.key, normalized(event.currentTarget.value) + alpha)}
      />
      <Input
        className="field hex"
        type="text"
        spellCheck={false}
        value={draft ?? stored}
        placeholder={placeholder}
        disabled={disabled}
        aria-labelledby={labelId}
        aria-invalid={invalid}
        onChange={(event) => setDraft(event.currentTarget.value)}
        onBlur={(event) => void commit(event.currentTarget.value)}
        onKeyDown={(event) => {
          if (event.key === "Enter") void commit(event.currentTarget.value);
        }}
      />
      {invalid && (
        <span className="field-error" role="alert">
          {t("settingsPage.invalidColor")}
        </span>
      )}
    </span>
  );
}
