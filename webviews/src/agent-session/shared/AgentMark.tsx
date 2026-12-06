import React, { useEffect, useId, useSyncExternalStore } from "react";
import { agentBrand, AGENT_BRANDS, type AgentBrandSpec, type BrandTone } from "./agentBrand";
import { AGENT_BRAND_SMALL_POINT_SIZE } from "./agentBrands.generated";
import {
  harnessIcon,
  harnessIconImageURL,
  harnessIconsSnapshot,
  harnessSymbolHostSnapshot,
  harnessSymbolsSnapshot,
  loadHarnessSymbol,
  monogramColors,
  subscribeHarnessIcons,
  type HarnessIconSpec,
} from "./harnessIcons";

export { agentBrand };

/// Whether `agent` draws a mark: a known agent, or a harness whose icon acpmux sent.
export function hasAgentMark(agent: string | undefined): boolean {
  return !!agentBrand(agent) || !!harnessIcon(agent);
}

/// The first of `candidates` that names a known mark or a harness acpmux sent an icon for (a
/// profile's icon, then its family, then its id), else the last one given: an unknown icon falls
/// back to its family's mark, and a custom harness keeps its own icon over its family's mark.
export function knownMark(...candidates: (string | undefined)[]): string | undefined {
  return candidates.find((candidate) => hasAgentMark(candidate)) ?? candidates.filter(Boolean).at(-1);
}

// The root attributes marks follow: data-theme, which applyAgentTheme sets from the
// background-against-text luminance, and data-agent-marks. One observer for every mark.
const listeners = new Set<() => void>();
let observer: MutationObserver | undefined;
function subscribe(listener: () => void) {
  listeners.add(listener);
  if (!observer && typeof MutationObserver !== "undefined" && typeof document !== "undefined") {
    observer = new MutationObserver(() => listeners.forEach((notify) => notify()));
    observer.observe(document.documentElement, {
      attributes: true,
      // `style`: pages without data-theme (Settings) take the theme's lightness from the
      // root's color-scheme, which window.cmuxTheme.apply sets (WebTheme.swift).
      attributeFilter: ["data-theme", "data-agent-marks", "style"],
    });
  }
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) {
      observer?.disconnect();
      observer = undefined;
    }
  };
}
// The pane is dark, in brand color, until told otherwise.
const appearance = () => {
  if (typeof document === "undefined") return "dark brand";
  const root = document.documentElement;
  const { agentMarks } = root.dataset;
  const theme = root.dataset.theme ?? root.style.colorScheme;
  return `${theme === "light" ? "light" : "dark"} ${agentMarks === "mono" ? "mono" : "brand"}`;
};

const tone = (value: BrandTone, dark: boolean) => (typeof value === "string" ? value : dark ? value[0] : value[1]);
const box = (v: readonly number[]) => v.join(" ");

/// An agent's mark, at `size` px, for the model menu, the pane header, session rows
/// and new-tab cards. With `label` it is an image named for the agent; without, it
/// is decoration beside text that already names it. Marks pick their colors for the
/// page's theme; on a surface of the other lightness (a selected row on the accent),
/// `onDark` says which side the surface is on. An agent without a mark draws nothing. The marks and their sources live in
/// design/agent-icons (manifest.json); agentBrands.generated.ts is generated from it.
type MarkProps = {
  agent?: string;
  size?: number;
  label?: string;
  onDark?: boolean;
  /** In a list: an unknown mark keeps its `size` slot (an empty box), so the names line up. */
  reserve?: boolean;
  /** Drawn instead when the agent has no mark and no harness icon (a generic agent glyph). */
  fallback?: React.ReactNode;
  /** Themed: the mark in the surrounding text colour (`currentColor`), with no brand colour or tile,
      so a row of marks takes the theme's colours and its selected one can be lit. */
  tint?: boolean;
};

/// A sender's monogram (an agent that named an app no mark knows: "Muse", "Dot"; u20190): the
/// first letters of its first two words on a tile whose hue is stable for `seed`.
export function MonogramMark({
  name,
  seed,
  size = 16,
  label,
}: {
  name: string;
  seed?: string;
  size?: number;
  label?: string;
}) {
  return (
    <HarnessIcon
      spec={{ kind: "monogram", text: monogramOf(name), hue: hueFor(seed ?? name), source: "default" }}
      size={size}
      label={label}
    />
  );
}

/// The first letters of `name`'s first two words, upper case ("Grok bot" → "GB"); "?" for none.
export function monogramOf(name: string): string {
  const letters = name
    .split(/[\s_-]+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((word) => Array.from(word)[0]!.toUpperCase())
    .join("");
  return letters || "?";
}

function hueFor(seed: string): number {
  let hash = 0;
  for (const char of seed.toLowerCase()) hash = (hash * 31 + char.codePointAt(0)!) >>> 0;
  return hash % 360;
}

/// A harness's own icon wins over the mark its id suggests when its profile sets one ("claude-sr2"
/// with `icon = "🦊"`); a harness no mark knows draws the icon acpmux picked for it (the mark of the
/// agent its command runs, else a monogram), so a custom harness is never a blank square.
export function AgentMark(props: MarkProps) {
  const icons = useSyncExternalStore(subscribeHarnessIcons, harnessIconsSnapshot, harnessIconsSnapshot);
  const own = props.agent ? icons.get(props.agent) : undefined;
  if (own && (own.source === "profile" || !agentBrand(props.agent))) {
    if (own.kind === "brand") return <BrandMark {...props} agent={own.brand} />;
    if (own.kind !== "glyph") return <HarnessIcon {...props} spec={own} />;
  }
  return <BrandMark {...props} />;
}

/// A chat's own icon (acpmux `SessionSummary.icon`, shared/harnessIcons.ts `parseSessionIcon`) when
/// it set one, else its harness's mark: the one renderer harness icons use, so a session's emoji,
/// SF Symbol, agent mark or image draws exactly as a profile's would (Leo, 2026-11-22: "SET CUSTOM
/// ICONS FOR YOURSELVES IN THE TABS").
export function SessionMark({ icon, ...props }: MarkProps & { icon?: HarnessIconSpec }) {
  // A Cloud v2 chat's row carries the bridge profile's monogram ("CV"): never drawn (harnessIcons.ts
  // `rememberHarnessIcons`). Its mark is the fallback's until the row names its agent.
  if (props.agent === "cloud-v2" && icon?.kind === "monogram") return <AgentMark {...props} />;
  if (icon?.kind === "brand") return <BrandMark {...props} agent={icon.brand} />;
  if (icon && icon.kind !== "glyph") return <HarnessIcon {...props} spec={icon} />;
  return <AgentMark {...props} />;
}

/// An emoji, an image, an SF Symbol or a monogram at `size` px. A symbol is the host's template
/// image as a mask in the text color (shared/harnessIcons.ts); its monogram shows until the image
/// arrives, and for good when the host draws none.
function HarnessIcon({
  spec,
  size = 16,
  label,
  onDark,
  tint,
}: MarkProps & { spec: Exclude<HarnessIconSpec, { kind: "brand" | "glyph" }> }) {
  const [scheme] = useSyncExternalStore(subscribe, appearance, () => "dark brand").split(" ");
  const symbols = useSyncExternalStore(subscribeHarnessIcons, harnessSymbolsSnapshot, harnessSymbolsSnapshot);
  const symbolHostRevision = useSyncExternalStore(
    subscribeHarnessIcons,
    harnessSymbolHostSnapshot,
    harnessSymbolHostSnapshot,
  );
  const symbolName = spec.kind === "symbol" ? spec.name : undefined;
  useEffect(() => {
    if (symbolName) loadHarnessSymbol(symbolName);
  }, [symbolName, symbolHostRevision]);
  const dark = onDark ?? scheme === "dark";
  const a11y = label ? { role: "img", "aria-label": label } : { "aria-hidden": true as const };
  const symbolSrc = symbolName ? symbols.get(symbolName) : undefined;
  if (symbolSrc) {
    const mask = `url("${symbolSrc}") center / contain no-repeat`;
    return (
      <span
        className="agent-mark agent-mark-symbol"
        data-symbol={symbolName}
        style={{
          display: "inline-flex",
          flex: "none",
          width: size,
          height: size,
          backgroundColor: "currentColor",
          mask,
          WebkitMask: mask,
        }}
        {...a11y}
      />
    );
  }
  const box: React.CSSProperties = { display: "inline-flex", flex: "none", width: size, height: size };
  // Themed, a custom image is its shape in the text colour, as a symbol is.
  if (spec.kind === "image" && tint) {
    const mask = `url("${harnessIconImageURL(spec)}") center / contain no-repeat`;
    return (
      <span
        className="agent-mark agent-mark-image"
        style={{ ...box, backgroundColor: "currentColor", mask, WebkitMask: mask }}
        {...a11y}
      />
    );
  }
  if (spec.kind === "image") {
    return (
      <img
        className="agent-mark agent-mark-image"
        src={harnessIconImageURL(spec)}
        width={size}
        height={size}
        alt={label ?? ""}
        draggable={false}
        style={{ ...box, objectFit: "contain" }}
        {...(label ? {} : { "aria-hidden": true })}
      />
    );
  }
  if (spec.kind === "emoji") {
    return (
      <span
        className="agent-mark agent-mark-emoji"
        style={{
          ...box,
          alignItems: "center",
          justifyContent: "center",
          fontSize: size * 0.9,
          lineHeight: 1,
          // Themed, an emoji (which has no single colour to take) drops its colours.
          ...(tint ? { filter: "grayscale(1)" } : {}),
        }}
        {...a11y}
      >
        {spec.text}
      </span>
    );
  }
  const { background, color } = monogramColors(spec.hue, dark);
  return (
    <span
      className="agent-mark agent-mark-monogram"
      style={{
        ...box,
        alignItems: "center",
        justifyContent: "center",
        borderRadius: size * 0.28,
        background,
        color,
        fontSize: size * (spec.text.length > 1 ? 0.46 : 0.58),
        fontWeight: 600,
        letterSpacing: spec.text.length > 1 ? "-0.02em" : undefined,
        lineHeight: 1,
      }}
      {...a11y}
    >
      {spec.text}
    </span>
  );
}

function BrandMark({ agent, size = 16, label, onDark, reserve, fallback, tint }: MarkProps) {
  const key = agentBrand(agent);
  const [scheme, style] = useSyncExternalStore(subscribe, appearance, () => "dark brand").split(" ");
  const dark = onDark ?? scheme === "dark";
  const brand = style === "brand" && !tint;
  // useId's punctuation would need escaping inside url(#…).
  const gradientId = `agent-mark${useId().replace(/[^\w-]/g, "")}`;
  const full: AgentBrandSpec | undefined = key ? AGENT_BRANDS[key] : undefined;
  // At small sizes a traced mark draws its owner's simpler art (Hermes Agent's wing).
  const spec: AgentBrandSpec | undefined =
    full?.small && size <= AGENT_BRAND_SMALL_POINT_SIZE
      ? {
          ...full,
          viewBox: full.small.viewBox,
          paths: full.small.paths,
          overlays: undefined,
          glows: undefined,
          small: undefined,
          crop: undefined,
        }
      : full;
  const a11y = label ? { role: "img", "aria-label": label } : { "aria-hidden": true as const };
  // A mark nobody knows (a profile's own id, a file icon) draws nothing: a placeholder square read
  // as a broken image (Leo, 2026-10-12, the "Vercel AI Gateway" chip). The name beside it says who.
  if (!spec && fallback !== undefined) return <>{fallback}</>;
  if (!spec)
    return reserve ? (
      <span
        className="agent-mark agent-mark-empty"
        style={{ display: "inline-block", flex: "none", width: size, height: size }}
        aria-hidden="true"
      />
    ) : null;
  const tile = brand ? spec.tile : undefined;
  const fill = tint ? "currentColor" : brand ? tone(spec.tone, dark) : dark ? "#fff" : "#000";
  const drawPath = (path: AgentBrandSpec["paths"][number], index: number, paint?: string) => {
    const own = brand && path.tone ? tone(path.tone, dark) : undefined;
    const opacity = brand ? undefined : path.monoOpacity;
    if (opacity === 0) return null;
    const color = paint ?? own;
    return path.strokeWidth ? (
      <path
        key={index}
        d={path.d}
        fill="none"
        stroke={color ?? fill}
        strokeWidth={path.strokeWidth}
        opacity={opacity}
      />
    ) : (
      <path key={index} d={path.d} fill={color} fillRule={path.evenOdd ? "evenodd" : undefined} opacity={opacity} />
    );
  };
  return (
    <svg
      className="agent-mark"
      data-agent={key}
      width={size}
      height={size}
      viewBox={box(tile?.viewBox ?? spec.viewBox)}
      fill={fill}
      focusable="false"
      {...a11y}
    >
      {tile && (
        <rect
          x={tile.rect[0]}
          y={tile.rect[1]}
          width={tile.rect[2]}
          height={tile.rect[3]}
          rx={tile.radius}
          fill={tone(tile.tone, dark)}
        />
      )}
      {spec.crop ? (
        // Art past the owner's crop (Hermes Agent's portrait) stays hidden in the padded slot.
        <>
          <defs>
            <clipPath id={`${gradientId}-crop`}>
              <rect x={spec.crop[0]} y={spec.crop[1]} width={spec.crop[2]} height={spec.crop[3]} />
            </clipPath>
          </defs>
          <g clipPath={`url(#${gradientId}-crop)`}>{spec.paths.map((path, index) => drawPath(path, index))}</g>
        </>
      ) : (
        spec.paths.map((path, index) => drawPath(path, index))
      )}
      {brand && spec.glows && (
        // The owner's blurred color shapes (Antigravity's full-color arch), clipped to the mark as the
        // owner's file masks them.
        <>
          <defs>
            <clipPath id={`${gradientId}-clip`}>
              {spec.paths.map((path, index) =>
                path.strokeWidth ? null : (
                  <path key={index} d={path.d} clipRule={path.evenOdd ? "evenodd" : undefined} />
                ),
              )}
            </clipPath>
            {spec.glows.map((glow, index) => (
              <filter
                key={index}
                id={`${gradientId}-glow${index}`}
                x={glow.region[0]}
                y={glow.region[1]}
                width={glow.region[2]}
                height={glow.region[3]}
                filterUnits="userSpaceOnUse"
                colorInterpolationFilters="sRGB"
              >
                <feGaussianBlur stdDeviation={glow.blur} />
              </filter>
            ))}
          </defs>
          <g clipPath={`url(#${gradientId}-clip)`}>
            {spec.glows.map((glow, index) => (
              <path key={index} d={glow.d} fill={glow.color} filter={`url(#${gradientId}-glow${index})`} />
            ))}
          </g>
        </>
      )}
      {brand &&
        spec.overlays?.map((gradient, index) => (
          <React.Fragment key={`overlay${index}`}>
            <defs>
              <linearGradient
                id={`${gradientId}-${index}`}
                gradientUnits="userSpaceOnUse"
                x1={gradient.x1}
                y1={gradient.y1}
                x2={gradient.x2}
                y2={gradient.y2}
              >
                {gradient.stops.map(([offset, color, opacity], stop) => (
                  <stop key={stop} offset={offset} stopColor={color} stopOpacity={opacity} />
                ))}
              </linearGradient>
            </defs>
            {/* Paths with their own tone (OpenClaw's eyes) keep it: the gradient is the body color. */}
            {spec.paths.map((path, pathIndex) =>
              path.strokeWidth || path.tone ? null : drawPath(path, pathIndex, `url(#${gradientId}-${index})`),
            )}
          </React.Fragment>
        ))}
    </svg>
  );
}
