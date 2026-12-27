// One chat history block of the sidebar (model.ts): a quiet header (Pinned, or Earlier, which folds
// with its chevron), one compact row per chat (its harness mark, title and a faint age on the right)
// and, for Earlier, a Show More or Loading row. Every size and column comes from the host's metrics,
// so the rows sit on the sidebar's grid as the workspace rows beside them do. Snapshots arrive as
// props; the component holds no state of its own (hover is the CSS's). Each row is memoized on its own
// primitive fields, so a new block (a new revision, or the host's age tick) draws again only the rows
// whose title, mark or age changed: the host dates each row's age itself (`meta`, "12m"), so no clock
// reaches a row whose label stayed the same. Row clicks and context menus share two stable handlers reading `currentTarget.dataset.chat`, and
// repeated brand/account marks paint from cached SVG data-URI images on `.sc-mark` so rows carry zero
// inline `<svg>` PaintLayers, zero per-row external store subscriptions, and zero MutationObserver churn.
// Once the host sends the slice of the page the sidebar shows, only the rows near it mount, between two
// spacers that keep every other row's place, so the block's height (and `ready`'s) stays the same.
import { memo, useCallback, useSyncExternalStore, type CSSProperties, type MouseEvent, type ReactElement } from "react";
import { AgentMark } from "../../agent-session/shared/AgentMark";
import { agentBrand, AGENT_BRANDS, type AgentBrandSpec, type BrandTone } from "../../agent-session/shared/agentBrand";
import { AGENT_BRAND_SMALL_POINT_SIZE } from "../../agent-session/shared/agentBrands.generated";
import { harnessIconsSnapshot, subscribeHarnessIcons } from "../../agent-session/shared/harnessIcons";
import { Icon } from "../../agent-session/acpmux/icons/Icon";
import { MISSING_ICON, resolveIcon } from "../../agent-session/acpmux/icons/iconPack";
import { ICON_FLOOR, ICON_STROKE, ROW_VIEWBOX } from "../../agent-session/acpmux/icons/iconSize";
import { useIcons } from "../../agent-session/acpmux/icons/iconsContextModel";
import type { IconAccent, IconLayer, IconPack } from "../../agent-session/acpmux/icons/types";
import { observeRootAttributes } from "../../ui/rootAttributeObserver";
import {
  blockHeight,
  isFoldable,
  rowLabel,
  sliceRange,
  type SidebarChatsBlock,
  type SidebarChatsSlice,
  type SidebarChatsStrings,
} from "./model";

export interface SidebarChatsProps {
  block: SidebarChatsBlock;
  /** The part of the page the sidebar shows; null before the host's first: every row mounts. */
  slice?: SidebarChatsSlice | null;
  strings: SidebarChatsStrings;
  onOpen(chat: string): void;
  onFold(): void;
  onMore(): void;
  onMenu(chat: string, point: { x: number; y: number }): void;
}

const ROW_VIEWBOX_SPAN = Number(ROW_VIEWBOX.split(" ")[2]);
const ROW_STROKE_WIDTH = (ICON_STROKE * ROW_VIEWBOX_SPAN) / 16;

const metricVarsCache = new WeakMap<SidebarChatsBlock, CSSProperties>();

/** The metrics as the stylesheet's custom properties, cached per immutable block snapshot. */
function metricVars(block: SidebarChatsBlock): CSSProperties {
  const cached = metricVarsCache.get(block);
  if (cached) return cached;
  const m = block.metrics;
  const px = (value: number) => `${value}px`;
  const vars = {
    "--sc-header": px(m.header),
    "--sc-row": px(m.row),
    "--sc-spacing": px(m.spacing),
    "--sc-radius": px(m.radius),
    "--sc-icon-x": px(m.iconX),
    "--sc-icon-box": px(m.iconBox),
    "--sc-glyph": px(m.glyph),
    "--sc-account-glyph": px(Math.max(ICON_FLOOR, m.glyph)),
    "--sc-text-x": px(m.textX),
    "--sc-plain-text-x": px(m.plainTextX),
    "--sc-header-x": px(m.headerX),
    "--sc-edge": px(m.edge),
    "--sc-header-end": px(m.headerEnd),
    "--sc-chevron-end": px(m.chevronEnd),
    "--sc-chevron": px(m.chevron),
    "--sc-title-size": px(m.titleSize),
    "--sc-meta-size": px(m.metaSize),
    "--sc-header-size": px(m.headerSize),
    height: px(blockHeight(block)),
  } as CSSProperties;
  metricVarsCache.set(block, vars);
  return vars;
}

let themeEpoch = 0;

function subscribeAppearance(listener: () => void) {
  resolvedColorCache.clear();
  const stopRoot = observeRootAttributes(
    typeof document !== "undefined" ? document : undefined,
    ["data-theme", "data-agent-marks", "style"],
    () => {
      themeEpoch += 1;
      resolvedColorCache.clear();
      listener();
    },
  );
  const view = typeof document !== "undefined" ? document.defaultView : null;
  if (!view) return stopRoot;
  const onTheme = () => {
    themeEpoch += 1;
    resolvedColorCache.clear();
    listener();
  };
  view.addEventListener("cmux-theme", onTheme);
  return () => {
    stopRoot();
    view.removeEventListener("cmux-theme", onTheme);
  };
}

function readAppearance(): string {
  if (typeof document === "undefined") return "dark brand 0";
  const root = document.documentElement;
  const { agentMarks } = root.dataset;
  const theme = root.dataset.theme ?? root.style.colorScheme;
  return `${theme === "light" ? "light" : "dark"} ${agentMarks === "mono" ? "mono" : "brand"} ${themeEpoch}`;
}

const readServerAppearance = () => "dark brand 0";
const tone = (value: BrandTone, dark: boolean) => (typeof value === "string" ? value : dark ? value[0] : value[1]);

function escapeAttr(value: string): string {
  return value.replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

function encodeSvgDataUri(svg: string): string {
  return `url("data:image/svg+xml,${svg
    .replace(/%/g, "%25")
    .replace(/#/g, "%23")
    .replace(/"/g, "'")
    .replace(/</g, "%3C")
    .replace(/>/g, "%3E")}")`;
}

const MAX_MARK_CACHE = 256;
const brandMarkStyleCache = new Map<string, CSSProperties>();
const accountMarkStyleCache = new Map<string, { className: string; style: CSSProperties }>();
const resolvedColorCache = new Map<string, string | null>();

function boundedSet<K, V>(cache: Map<K, V>, key: K, value: V): V {
  if (cache.size >= MAX_MARK_CACHE) cache.delete(cache.keys().next().value!);
  cache.set(key, value);
  return value;
}

function buildBrandMarkSvg(spec: AgentBrandSpec, dark: boolean, brandStyle: boolean): string {
  const tile = brandStyle ? spec.tile : undefined;
  // colour-allow: standalone SVG data URI cannot resolve CSS custom properties; matches AgentMark monochrome tone
  const fill = brandStyle ? tone(spec.tone, dark) : dark ? "#fff" : "#000";
  const viewBox = (tile?.viewBox ?? spec.viewBox).join(" ");
  let body = "";
  if (tile) {
    body += `<rect x="${tile.viewBox[0]}" y="${tile.viewBox[1]}" width="${tile.viewBox[2]}" height="${tile.viewBox[3]}" rx="${tile.radius}" fill="${escapeAttr(tone(tile.tone, dark))}"/>`;
  }
  const renderPath = (path: AgentBrandSpec["paths"][number], paint?: string) => {
    const own = brandStyle && path.tone ? tone(path.tone, dark) : undefined;
    const opacity = brandStyle ? undefined : path.monoOpacity;
    if (opacity === 0) return "";
    const color = paint ?? own;
    const opAttr = opacity !== undefined ? ` opacity="${opacity}"` : "";
    if (path.strokeWidth) {
      return `<path d="${path.d}" fill="none" stroke="${escapeAttr(color ?? fill)}" stroke-width="${path.strokeWidth}"${opAttr}/>`;
    }
    const fillAttr = color ? ` fill="${escapeAttr(color)}"` : "";
    const ruleAttr = path.evenOdd ? ` fill-rule="evenodd"` : "";
    return `<path d="${path.d}"${fillAttr}${ruleAttr}${opAttr}/>`;
  };
  for (const path of spec.paths) body += renderPath(path);
  if (brandStyle && spec.overlays?.length) {
    let defs = "<defs>";
    let overlays = "";
    spec.overlays.forEach((gradient, index) => {
      const id = `g${index}`;
      defs += `<linearGradient id="${id}" gradientUnits="userSpaceOnUse" x1="${gradient.x1}" y1="${gradient.y1}" x2="${gradient.x2}" y2="${gradient.y2}">`;
      for (const [offset, color, opacity] of gradient.stops) {
        defs += `<stop offset="${offset}" stop-color="${escapeAttr(color)}" stop-opacity="${opacity}"/>`;
      }
      defs += "</linearGradient>";
      for (const path of spec.paths) {
        if (!path.strokeWidth) overlays += renderPath(path, `url(#${id})`);
      }
    });
    defs += "</defs>";
    body = defs + body + overlays;
  }
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="${viewBox}" fill="${escapeAttr(fill)}">${body}</svg>`;
}

function getBrandMarkStyle(brandKey: string, glyph: number, dark: boolean, brandStyle: boolean): CSSProperties | null {
  const full = AGENT_BRANDS[brandKey as keyof typeof AGENT_BRANDS] as AgentBrandSpec | undefined;
  if (!full) return null;
  const small = Boolean(full.small && glyph <= AGENT_BRAND_SMALL_POINT_SIZE);
  const cacheKey = `${brandKey}:${small ? 1 : 0}:${dark ? 1 : 0}:${brandStyle ? 1 : 0}`;
  const cached = brandMarkStyleCache.get(cacheKey);
  if (cached) return cached;
  const spec: AgentBrandSpec =
    small && full.small
      ? { ...full, viewBox: full.small.viewBox, paths: full.small.paths, overlays: undefined, small: undefined }
      : full;
  return boundedSet(brandMarkStyleCache, cacheKey, {
    backgroundImage: encodeSvgDataUri(buildBrandMarkSvg(spec, dark, brandStyle)),
  });
}

function resolveCssColor(cssColor: string): string | null {
  const trimmed = cssColor.trim();
  const varMatch = /^var\((--[^),\s]+)(?:\s*,\s*([^)]+))?\)$/.exec(trimmed);
  if (!varMatch && !trimmed.includes("var(") && !trimmed.includes("light-dark(") && !trimmed.includes("color-mix(")) {
    return trimmed;
  }
  if (typeof document !== "undefined" && varMatch) {
    const inline = document.documentElement.style.getPropertyValue(varMatch[1]!).trim();
    if (inline && !inline.includes("var(") && !inline.includes("light-dark(") && !inline.includes("color-mix(")) {
      return inline;
    }
  }
  const cached = resolvedColorCache.get(trimmed);
  if (cached !== undefined) return cached;
  let resolved: string | null = null;
  if (typeof document !== "undefined") {
    const root = document.documentElement;
    const view = document.defaultView;
    if (view && typeof view.getComputedStyle === "function") {
      // One probe per unique CSS color expression per theme resolves unset vars, light-dark(),
      // and color-mix() into a concrete rgb()/rgba() so account marks paint as background-image
      // without per-row mask-image PaintLayers.
      const probe = document.createElement("span");
      probe.style.cssText = `position:absolute;width:0;height:0;visibility:hidden;pointer-events:none;color:var(--cmux-text-secondary);color:${trimmed}`;
      root.append(probe);
      const computed = view.getComputedStyle(probe).color.trim();
      probe.remove();
      if (computed && !computed.includes("var(")) resolved = computed;
    }
  }
  return boundedSet(resolvedColorCache, trimmed, resolved);
}

function buildAccountSvg(layers: IconLayer[], color: string): string | null {
  // Only serialize plain fill/stroke layers (e.g. account line icon); masked icons fall back cleanly.
  let body = "";
  const safeColor = escapeAttr(color);
  for (const layer of layers) {
    if (layer.op === "clearFill" || layer.op === "clearStroke") return null;
    const opAttr = layer.alpha !== undefined ? ` opacity="${layer.alpha}"` : "";
    if (layer.op === "fill") {
      const ruleAttr = layer.rule ? ` fill-rule="${layer.rule}"` : "";
      body += `<path d="${layer.d}" fill="${safeColor}"${ruleAttr}${opAttr}/>`;
    } else {
      const cap = layer.cap ?? "round";
      const join = layer.join ?? "round";
      const dash = layer.dash ? ` stroke-dasharray="${layer.dash.join(" ")}"` : "";
      const dashOffset = layer.dashPhase !== undefined ? ` stroke-dashoffset="${layer.dashPhase}"` : "";
      body += `<path d="${layer.d}" fill="none" stroke="${safeColor}" stroke-width="${ROW_STROKE_WIDTH}" stroke-linecap="${cap}" stroke-linejoin="${join}"${dash}${dashOffset}${opAttr}/>`;
    }
  }
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="${ROW_VIEWBOX}" overflow="visible">${body}</svg>`;
}

function getAccountMarkPresentation(
  pack: IconPack,
  accent: IconAccent,
  markColor: string | null,
): { className: string; style: CSSProperties } | null {
  const colorExpr = markColor ?? "var(--cmux-text-secondary)";
  const resolved = resolveCssColor(colorExpr);
  const cacheKey = `${pack.id}:${accent}:${colorExpr}:${resolved ?? "mask"}`;
  const cached = accountMarkStyleCache.get(cacheKey);
  if (cached) return cached;
  const layers = resolveIcon(pack, "account", "line", accent) ?? resolveIcon(pack, MISSING_ICON, "line", accent);
  if (!layers) return null;
  // colour-allow: opaque alpha-mask geometry for CSS mask-image; visible color comes from currentColor
  const svg = buildAccountSvg(layers, resolved ?? "#000");
  if (!svg) return null;
  const uri = encodeSvgDataUri(svg);
  if (resolved) {
    return boundedSet(accountMarkStyleCache, cacheKey, {
      className: "sc-mark sc-mark-account-bg",
      style: { backgroundImage: uri },
    });
  }
  return boundedSet(accountMarkStyleCache, cacheKey, {
    className: "sc-mark sc-mark-mask",
    style: markColor
      ? { color: markColor, maskImage: uri, WebkitMaskImage: uri }
      : { maskImage: uri, WebkitMaskImage: uri },
  });
}

interface SidebarHeaderProps {
  foldable: boolean;
  folded: boolean;
  title: string;
  chevron: number;
  onFold(): void;
}

const SidebarHeader = memo(function SidebarHeader({ foldable, folded, title, chevron, onFold }: SidebarHeaderProps) {
  if (!foldable) {
    return (
      <h2 className="sc-header">
        <span className="sc-header-name">{title}</span>
      </h2>
    );
  }
  return (
    <button type="button" className="sc-header sc-header-foldable" aria-expanded={!folded} onClick={onFold}>
      <span className="sc-header-name">{title}</span>
      <span className="sc-chevron" aria-hidden="true">
        <Icon name={folded ? "disclosure.collapsed" : "disclosure.expanded"} size={chevron} row />
      </span>
    </button>
  );
});

interface SidebarTailProps {
  tail: "more" | "loading";
  label: string;
  onMore(): void;
}

const SidebarTail = memo(function SidebarTail({ tail, label, onMore }: SidebarTailProps) {
  return (
    <button
      type="button"
      className="sc-row sc-tail"
      data-tail={tail}
      aria-disabled={tail === "loading" || undefined}
      onClick={tail === "more" ? onMore : undefined}
    >
      <span className="sc-title sc-title-plain">{label}</span>
    </button>
  );
});

interface ChatRowProps {
  id: string;
  title: string;
  meta: string | null;
  harness: string | null;
  markColor: string | null;
  markClass: string | null;
  markStyle: CSSProperties | null;
  brandKey: string | null;
  customMark: boolean;
  glyph: number;
  onRowClick(event: MouseEvent<HTMLButtonElement>): void;
  onRowMenu(event: MouseEvent<HTMLButtonElement>): void;
}

/** One chat row, drawn again only when one of its own fields changes. */
const ChatRow = memo(function ChatRow({
  id,
  title,
  meta,
  harness,
  markColor,
  markClass,
  markStyle,
  brandKey,
  customMark,
  glyph,
  onRowClick,
  onRowMenu,
}: ChatRowProps) {
  let mark: ReactElement | null = null;
  if (customMark) {
    mark = (
      <span className="sc-mark" style={markColor ? { color: markColor } : undefined}>
        {markColor ? (
          <Icon name="account" size={glyph} row />
        ) : (
          <AgentMark agent={harness ?? undefined} size={glyph} fallback={<Icon name="account" size={glyph} row />} />
        )}
      </span>
    );
  } else if (markClass && markStyle) {
    mark = (
      <span
        className={markClass}
        data-agent={brandKey ?? undefined}
        data-icon={brandKey ? undefined : "account"}
        style={markStyle}
        aria-hidden="true"
      />
    );
  }
  return (
    <button
      type="button"
      className="sc-row"
      data-chat={id}
      aria-label={rowLabel({ id, title, meta, harness })}
      onClick={onRowClick}
      onContextMenu={onRowMenu}
    >
      {mark}
      <span className={harness ? "sc-title" : "sc-title sc-title-plain"}>{title}</span>
      {meta ? <span className="sc-meta">{meta}</span> : null}
    </button>
  );
});

/** Holds the place of `count` unmounted rows (each a row and its spacing). */
function Spacer({ count, stride }: { count: number; stride: number }) {
  if (count <= 0) return null;
  return <div className="sc-spacer" aria-hidden="true" style={{ height: `${count * stride}px` }} />;
}

export function SidebarChats({ block, slice, strings, onOpen, onFold, onMore, onMenu }: SidebarChatsProps) {
  const handleRowClick = useCallback(
    (event: MouseEvent<HTMLButtonElement>) => {
      const chat = event.currentTarget.dataset.chat;
      if (chat) onOpen(chat);
    },
    [onOpen],
  );
  const handleRowMenu = useCallback(
    (event: MouseEvent<HTMLButtonElement>) => {
      event.preventDefault();
      const chat = event.currentTarget.dataset.chat;
      if (chat) onMenu(chat, { x: event.clientX, y: event.clientY });
    },
    [onMenu],
  );
  const foldable = isFoldable(block);
  const title = block.part === "pinned" ? strings.pinned : strings.earlier;
  const quiet = block.part === "earlier";
  const { start, end } = slice ? sliceRange(block, slice) : { start: 0, end: block.rows.length };
  const stride = block.metrics.row + block.metrics.spacing;
  const glyph = block.metrics.glyph;

  // Subscribed once per block (not once per row) so mounted rows carry zero store/observer overhead.
  const harnessIcons = useSyncExternalStore(subscribeHarnessIcons, harnessIconsSnapshot, harnessIconsSnapshot);
  const appearance = useSyncExternalStore(subscribeAppearance, readAppearance, readServerAppearance);
  const { pack, accent } = useIcons();
  const dark = !appearance.startsWith("light");
  const brandStyle = !appearance.includes("mono");

  const rowElements: ReactElement[] | null = block.folded ? null : [];
  if (rowElements) {
    for (let index = start; index < end; index += 1) {
      const row = block.rows[index]!;
      const harness = row.harness ?? null;
      const markColor = row.markColor ?? null;
      let markClass: string | null = null;
      let markStyle: CSSProperties | null = null;
      let brandKey: string | null = null;
      let customMark = false;
      if (harness) {
        if (markColor) {
          const account = getAccountMarkPresentation(pack, accent, markColor);
          if (account) {
            markClass = account.className;
            markStyle = account.style;
          } else {
            customMark = true;
          }
        } else {
          const own = harnessIcons.get(harness);
          const inferredBrand = agentBrand(harness);
          if (own && (own.source === "profile" || !inferredBrand)) {
            if (own.kind === "brand") {
              brandKey = own.brand;
            } else if (own.kind !== "glyph") {
              customMark = true;
            } else {
              brandKey = inferredBrand ?? null;
            }
          } else {
            brandKey = inferredBrand ?? null;
          }
          if (!customMark) {
            const brandCss = brandKey ? getBrandMarkStyle(brandKey, glyph, dark, brandStyle) : null;
            if (brandCss) {
              markClass = "sc-mark sc-mark-bg agent-mark";
              markStyle = brandCss;
            } else {
              brandKey = null;
              const account = getAccountMarkPresentation(pack, accent, null);
              if (account) {
                markClass = account.className;
                markStyle = account.style;
              } else {
                customMark = true;
              }
            }
          }
        }
      }
      rowElements.push(
        <ChatRow
          key={row.id}
          id={row.id}
          title={row.title}
          meta={row.meta ?? null}
          harness={harness}
          markColor={markColor}
          markClass={markClass}
          markStyle={markStyle}
          brandKey={brandKey}
          customMark={customMark}
          glyph={glyph}
          onRowClick={handleRowClick}
          onRowMenu={handleRowMenu}
        />,
      );
    }
  }

  return (
    <section
      className="sc-block"
      data-part={block.part}
      data-quiet={quiet || undefined}
      aria-label={title}
      style={metricVars(block)}
      onContextMenu={(event) => event.preventDefault()}
    >
      <SidebarHeader
        foldable={foldable}
        folded={block.folded}
        title={title}
        chevron={block.metrics.chevron}
        onFold={onFold}
      />
      {!block.folded && <Spacer count={start} stride={stride} />}
      {rowElements}
      {!block.folded && <Spacer count={block.rows.length - end} stride={stride} />}
      {!block.folded && block.tail ? (
        <SidebarTail
          tail={block.tail}
          label={block.tail === "more" ? strings.showMore : strings.loading}
          onMore={onMore}
        />
      ) : null}
    </section>
  );
}
