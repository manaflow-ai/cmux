// The context ring's hover card (Leo 2026-10-21, after Claude's and Codex's own). A harness with no
// breakdown gets Codex's compact three-line tooltip; Claude's reported breakdown keeps the richer
// card with its stacked bar and Details link. Both use the shared glass hover card (.ui-card.ui-glass).
import "./contextCard.css";

import { useT } from "./i18n";
import { contextBreakdown, type Breakdown } from "./session-info/contextSectionModel";
import { compactBreakdownRows, CACHE_SOON_MS, cacheTimeLeft, useCacheTimeLeft } from "./contextCardModel";
import { intl } from "../../ui/intl";
import type { CompactSource } from "./usageStats";

/// The setting each `CompactSource` names, as the person writes it (not translated).
const COMPACT_SETTING: Record<CompactSource, string> = {
  settings: "autoCompactWindow",
  env: "CLAUDE_CODE_AUTO_COMPACT_WINDOW",
};

/// Under the reading, when the chat compacts below its model's window: both windows, and the
/// setting that chose the lower one when the harness said (cmux feedback: a 1M model whose ring
/// read "/ 400K" with nothing saying why). The share stays of the compaction window (Leo,
/// 2026-11-02), the window Claude Code's own /context reads against.
export function CompactsAtLine({
  size,
  modelWindow,
  source,
  className,
}: {
  size: number;
  modelWindow?: number;
  source?: CompactSource;
  className: string;
}) {
  const t = useT();
  if (modelWindow === undefined || modelWindow <= size) return null;
  const tokens = intl.NumberFormat(undefined, { notation: "compact", maximumFractionDigits: 1 });
  const line = t("context.compactsAt", { size: tokens.format(size), window: tokens.format(modelWindow) });
  return (
    <div className={className} data-compacts-at="">
      <div>{line}</div>
      {/* Its own line: a setting name never breaks off mid-sentence at a narrow card's edge. */}
      {source && <div>{t("context.compactSetBy", { setting: COMPACT_SETTING[source] })}</div>}
    </div>
  );
}
/// The prompt cache's line: a countdown while warm, then "Cache expired". acpmux sends the expiry
/// (claude_stdio/prompt_cache.rs) only for a harness that reports its cache and a known TTL.
function CacheLine({ expiresAt, now }: { expiresAt: number; now?: () => number }) {
  const t = useT();
  const left = useCacheTimeLeft(expiresAt, now) ?? 0;
  const state = left <= 0 ? "expired" : left <= CACHE_SOON_MS ? "soon" : "warm";
  return (
    <div className="acpmux-context-card-cache" data-state={state}>
      {state === "expired" ? t("context.cacheExpired") : t("context.cacheWarm", { left: cacheTimeLeft(left) })}
    </div>
  );
}

/// From this share of the window used, Compact conversation reads emphasised (the coordinator's pick
/// for Leo's 2026-11-25 ask): about where Claude Code starts warning of auto-compaction.
export const COMPACT_EMPHASIS_PERCENT = 80;

export function ContextCardBody({
  used,
  size,
  modelWindow,
  compactSource,
  onOpenDetails,
  onCompact,
  compactDisabled = false,
  breakdown: reported,
  cacheExpiresAt,
  now,
}: {
  used: number;
  /// The window the chat compacts at (`compactingUsage`).
  size: number;
  /// The model's window, when the chat compacts below it.
  modelWindow?: number;
  compactSource?: CompactSource;
  setup?: number;
  onOpenDetails?(): void;
  /// Sends the agent's /compact, as typing it does (Leo 2026-11-25: "honestly do we want a compact
  /// button here or..."). The row shows always where the agent offers /compact, and reads emphasised
  /// from COMPACT_EMPHASIS_PERCENT of the window used.
  onCompact?(): void;
  /// A turn or a compaction is running: the row keeps its place, disabled, so the card never resizes.
  compactDisabled?: boolean;
  breakdown?: unknown;
  /// When the chat's prompt cache lapses (unix ms, from acpmux); no line without it.
  cacheExpiresAt?: number;
  /// The clock the countdown reads (the gallery pins it).
  now?: () => number;
}) {
  const t = useT();
  const tokens = intl.NumberFormat(undefined, {
    notation: "compact",
    maximumFractionDigits: 1,
  });
  const percent = Math.round(Math.min(1, Math.max(0, used / size)) * 100);
  const breakdown: Breakdown | undefined = contextBreakdown(reported);
  const compactRows = breakdown ? compactBreakdownRows(breakdown) : [];
  return (
    <>
      {/* The summary sits on the card's text inset; Details below runs edge to edge (contextCard.css). */}
      <div className="acpmux-context-card-body">
        <div className="acpmux-context-card-title">{t("context.title")}</div>
        <div className="acpmux-context-card-line">
          <span className="acpmux-context-card-compact-tokens">
            {t("context.cardLine", { percent, used: tokens.format(used), size: tokens.format(size) })}
          </span>
        </div>
        <progress
          className="acpmux-context-card-bar"
          aria-label={t("context.cardLine", { percent, used: tokens.format(used), size: tokens.format(size) })}
          aria-valuetext={t("context.cardLine", { percent, used: tokens.format(used), size: tokens.format(size) })}
          value={percent}
          max={100}
        />
        <CompactsAtLine
          size={size}
          modelWindow={modelWindow}
          source={compactSource}
          className="acpmux-context-card-compacts-at"
        />
        {cacheExpiresAt !== undefined && <CacheLine expiresAt={cacheExpiresAt} now={now} />}
        {compactRows.length > 0 && (
          <ul className="acpmux-context-card-parts">
            {compactRows.map((row) => (
              <li className="acpmux-context-card-part" key={row.name}>
                <span className="acpmux-context-card-swatch" data-tone={row.tone} aria-hidden="true" />
                <span>
                  {row.group === "messages"
                    ? t("context.messages")
                    : row.group === "tools"
                      ? t("sessionInfo.context.mcpTools")
                      : row.group === "system"
                        ? t("context.setup")
                        : row.name}
                </span>
                <span className="acpmux-context-card-part-tokens">{tokens.format(row.tokens)}</span>
              </li>
            ))}
          </ul>
        )}
      </div>
      {onCompact && (
        <div className="acpmux-context-card-foot">
          <button
            type="button"
            className="acpmux-context-card-details acpmux-context-card-compact"
            data-emphasis={percent >= COMPACT_EMPHASIS_PERCENT ? "" : undefined}
            disabled={compactDisabled}
            onClick={onCompact}
          >
            {t("context.compactConversation")}
          </button>
        </div>
      )}
      {onOpenDetails && (
        <div className="acpmux-context-card-foot">
          <button type="button" className="acpmux-context-card-details" onClick={onOpenDetails}>
            {t("context.details")}
            {/* The composer's chevron-right path (ComposerPickers ChevronRightIcon), drawn as an icon so
                its box, not a font's › glyph, centres on the label. */}
            <svg
              className="acpmux-context-card-details-chevron"
              width={14}
              height={14}
              viewBox="0 0 16 16"
              fill="none"
              stroke="currentColor"
              strokeWidth={1.5}
              strokeLinecap="round"
              strokeLinejoin="round"
              aria-hidden="true"
              focusable="false"
            >
              <path d="m6.25 4.25 3.5 3.75-3.5 3.75" />
            </svg>
          </button>
        </div>
      )}
    </>
  );
}
