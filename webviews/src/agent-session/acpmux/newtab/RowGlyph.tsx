// The New Tab rows' glyph (POLISH, cx-9br4q): one icon from the cmux pack in the rows' dim text, the
// same in the field's suggestions, Open Tabs and Recently Closed. A tab's or page's favicon takes the
// icon's place inside the same box, at the icon's size, at every density (Lucas 2026-11-18).
import { useMemo, type CSSProperties } from "react";
import { AgentMark } from "../../shared/AgentMark";
import { CommandGlyph } from "../icons/CommandGlyph";
import { Icon } from "../icons/Icon";
import { NAMES, type GlyphKind } from "./rowGlyphNames";
import { useFaviconInk } from "./faviconInk";
import type { ScreenRow } from "./screenModel";

/// `src` as a CSS `url()` that loads what `<img src>` loads: tabs and line breaks dropped, as the URL parser drops
/// them, and a quote or backslash percent-encoded (a data URL decodes them back), so it stays one CSS token.
const CSS_URL_STRIP_RE = /[\t\n\r]/g;
const CSS_URL_ESCAPE_RE = /["\\]/g;

function cssURL(src: string): string {
  const stripped = CSS_URL_STRIP_RE.test(src) ? src.replace(CSS_URL_STRIP_RE, "") : src;
  CSS_URL_STRIP_RE.lastIndex = 0;
  const safe = CSS_URL_ESCAPE_RE.test(stripped)
    ? stripped.replace(CSS_URL_ESCAPE_RE, (c) => encodeURIComponent(c))
    : stripped;
  CSS_URL_ESCAPE_RE.lastIndex = 0;
  return `url("${safe}")`;
}

/// A favicon in the glyph box. A one-colour mark (faviconInk.ts) draws as a mask, so the theme can put it in
/// the label colour where its own ink would vanish; a one-ink tile keeps its pixels, which the theme inverts
/// there (screen.css `data-ink`); any other favicon draws as is.
function Favicon({ src }: { src: string }) {
  const ink = useFaviconInk(src);
  const maskStyle = useMemo(
    () => (ink === "dark" || ink === "light" ? ({ "--nt-favicon": cssURL(src) } as CSSProperties) : undefined),
    [ink, src],
  );
  if (maskStyle) return <span className="nt-row-favicon" data-ink={ink} style={maskStyle} />;
  return <img className="nt-row-favicon" src={src} alt="" draggable={false} {...(ink ? { "data-ink": ink } : {})} />;
}

export function RowGlyph({ kind, icon }: { kind: GlyphKind; icon?: string }) {
  if (icon)
    return (
      <span className="nt-row-glyph" data-kind={kind} aria-hidden="true">
        <Favicon src={icon} />
      </span>
    );
  return (
    <span className="nt-row-glyph nt-row-icon" data-kind={kind}>
      <Icon name={NAMES[kind]} size={14} />
    </span>
  );
}

export function SuggestionGlyph({ row }: { row: ScreenRow }) {
  if (row.type === "create") return <RowGlyph kind={row.kind === "chat" ? "agent" : row.kind} />;
  if (row.type === "ask")
    return (
      <span className="nt-row-glyph nt-row-icon" aria-hidden="true">
        <AgentMark agent={row.mark ?? row.harness} size={14} fallback={<Icon name="agent.chat" size={14} />} />
      </span>
    );
  if (row.type === "action")
    return (
      <span className="nt-row-glyph nt-row-icon" aria-hidden="true">
        <CommandGlyph symbol={row.symbol} />
      </span>
    );
  const icon = row.type === "tab" || row.type === "history" ? row.icon : undefined;
  return <RowGlyph kind={row.type} {...(icon ? { icon } : {})} />;
}
