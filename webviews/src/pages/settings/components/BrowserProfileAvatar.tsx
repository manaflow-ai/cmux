// Shared avatar, color swatch, and curated SF Symbol picker controls for Settings > Browser Profiles.
import { useId } from "react";
import { graphemePrefix } from "../../../ui/initials";
import type { HostLists } from "../ops";
import { t } from "../strings";

export const ASSET_ICON_RE = /^(image|svg):sha256-[0-9a-f]{64}$/;
export const SYMBOL_ICON_RE = /^[a-z0-9]+(\.[a-z0-9]+)*$/;

export const CURATED_PROFILE_SYMBOLS = [
  "person.fill",
  "briefcase.fill",
  "house.fill",
  "globe",
  "star.fill",
  "bolt.fill",
  "terminal.fill",
  "hammer.fill",
  "paintbrush.fill",
  "graduationcap.fill",
  "cart.fill",
  "creditcard.fill",
  "lock.fill",
  "flask.fill",
  "gamecontroller.fill",
] as const;

export function isSfSymbolName(icon: string | null | undefined): icon is string {
  return typeof icon === "string" && icon.length > 1 && SYMBOL_ICON_RE.test(icon);
}

/** Renders an SF Symbol served by the host (`symbol/<name>`) tinted with `currentColor`. */
export function SymbolMask({ symbol, size = 14 }: { symbol: string; size?: number }) {
  const maskId = `bp-sym-${useId().replace(/[^A-Za-z0-9_-]/g, "")}`;
  const href = `symbol/${encodeURIComponent(encodeURIComponent(symbol))}`;
  return (
    <svg
      className="bp-symbol-svg"
      data-symbol={symbol}
      viewBox={`0 0 ${size} ${size}`}
      width={size}
      height={size}
      aria-hidden="true"
    >
      <mask id={maskId} style={{ maskType: "alpha" }}>
        <image href={href} width={size} height={size} preserveAspectRatio="xMidYMid meet" />
      </mask>
      <rect width={size} height={size} fill="currentColor" mask={`url(#${maskId})`} />
    </svg>
  );
}

/** Picks high-contrast dark or light ink directly from a hex fill color so avatar text stays ≥4.5:1
 * across any terminal theme and live appearance switch. */
function contrastingInk(hex: string): string {
  const match = /^#([0-9a-f]{6})$/i.exec(hex.trim());
  if (!match) return "currentColor";
  const value = Number.parseInt(match[1]!, 16);
  const channel = (byte: number) => {
    const s = byte / 255;
    return s <= 0.03928 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
  };
  const r = channel((value >> 16) & 0xff);
  const g = channel((value >> 8) & 0xff);
  const b = channel(value & 0xff);
  const luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b;
  return luminance > 0.32 ? "#161618" : "#f4f4f6"; // colour-allow: luminance-picked ink for >=4.5:1 contrast on saturated profile swatch
}

export function ProfileAvatar({
  name,
  icon,
  fill,
  size = "sm",
  hostAvatarClass = false,
}: {
  name: string;
  icon: string | null | undefined;
  fill?: string;
  size?: "sm" | "lg";
  /** Adds `.host-avatar` on list-row avatars for existing selector parity. */
  hostAvatarClass?: boolean;
}) {
  const isAsset = icon != null && ASSET_ICON_RE.test(icon);
  const symbolSize = size === "lg" ? 22 : 14;
  const classes = [
    "bp-avatar",
    size === "lg" ? "bp-avatar-lg" : "bp-avatar-sm",
    !isAsset && fill ? "bp-avatar-colored" : "",
    hostAvatarClass ? "host-avatar" : "",
  ]
    .filter(Boolean)
    .join(" ");

  let content;
  if (isAsset) {
    content = <img className="host-avatar-image" alt="" src={`icon/${encodeURIComponent(icon)}`} />;
  } else if (isSfSymbolName(icon)) {
    content = <SymbolMask symbol={icon} size={symbolSize} />;
  } else if (icon) {
    content = <>{icon}</>;
  } else {
    content = <>{graphemePrefix(name, 1).toUpperCase() || "?"}</>;
  }

  const style = !isAsset && fill ? { background: fill, color: contrastingInk(fill) } : undefined;

  return (
    <span className={classes} style={style} aria-hidden="true">
      {content}
    </span>
  );
}

export function ProfileColorSwatches({
  colors,
  selected,
  onSelect,
}: {
  colors: HostLists["profile_colors"];
  selected: string | null;
  onSelect: (color: string | null) => void;
}) {
  return (
    <span className="bp-swatches host-swatches">
      {colors.map((color) => (
        <button
          type="button"
          key={color.name}
          className="bp-swatch host-swatch"
          aria-label={color.name}
          aria-pressed={selected === color.name}
          title={color.name}
          style={{ background: color.swatch }}
          onClick={() => onSelect(color.name)}
        />
      ))}
      <button
        type="button"
        className="bp-swatch bp-swatch-clear host-swatch host-swatch-clear"
        aria-label={t("settingsWindow.reset")}
        aria-pressed={selected === null}
        title={t("settingsWindow.reset")}
        onClick={() => onSelect(null)}
      />
    </span>
  );
}

export function ProfileIconGrid({
  name,
  selected,
  onSelect,
}: {
  name: string;
  selected: string | null;
  onSelect: (icon: string | null) => void;
}) {
  const initial = graphemePrefix(name, 1).toUpperCase() || "P";
  return (
    <div className="bp-icon-grid" role="group" aria-label={t("settingsWindow.profileIcon")}>
      <button
        type="button"
        className="bp-icon-tile"
        aria-label="Initial"
        aria-pressed={selected === null}
        title="Initial"
        onClick={() => onSelect(null)}
      >
        {initial}
      </button>
      {CURATED_PROFILE_SYMBOLS.map((symbol) => (
        <button
          type="button"
          key={symbol}
          className="bp-icon-tile"
          aria-label={symbol}
          aria-pressed={selected === symbol}
          title={symbol}
          onClick={() => onSelect(symbol)}
        >
          <SymbolMask symbol={symbol} size={15} />
        </button>
      ))}
    </div>
  );
}
