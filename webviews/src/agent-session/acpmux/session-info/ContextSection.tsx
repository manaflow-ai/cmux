// Session Info's Context, open (Claude Code desktop's): "43% used" with the tokens used of the
// window on the right, a bar split by what fills the window, then a row per part with its colored
// square, its tokens and its share of the window. A Claude Code chat's /context breakdown
// (`summary.contextBreakdown`) splits it by category, with the MCP tools, memory files and skills
// it names under folds; without one, the parts are what is used and the free space. The composer's
// context ring draws the same breakdown in its details (ComposerPickers ContextRing). Where the agent
// lists `/compact`, Compact session sends it, with the tokens left until the agent compacts on its
// own beside it (Leo, 2026-10-28: "You don't have the compact session"). It stays live while a turn
// runs: the /compact queues behind the turn, as one typed in the composer would (Leo, 2026-10-31:
// "Compact button literally doesn't even work"; it was disabled while working, and a chat is
// nearly always working).
import { useState } from "react";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { Button } from "../../../ui/Button";
import "../../../ui/controls.css";

import "./sessionInfo.css";
import "./ContextSection.css";
import { type ContextPart, contextParts, type Breakdown, contextBreakdown } from "./contextSectionModel";
import { intl } from "../../../ui/intl";
const LIST_LABEL = {
  mcpTools: "sessionInfo.context.mcpTools",
  memoryFiles: "sessionInfo.context.memoryFiles",
  skills: "sessionInfo.context.skills",
} as const;
const COMPACT_TOKEN_OPTS: Intl.NumberFormatOptions = { notation: "compact", maximumFractionDigits: 1 };
const SHARE_PERCENT_OPTS: Intl.NumberFormatOptions = { style: "percent", maximumFractionDigits: 1 };
const EMPTY_OPEN_SET: ReadonlySet<string> = new Set();

/// The bar's segments: each used category and the autocompact buffer, in the rows' order, with the
/// neighbours of one color as one segment, so the greys read as one block as Claude Code desktop's do.
function barSegments(breakdown: Breakdown) {
  const segments: { kind: string; hue?: string; share: number }[] = [];
  for (const row of breakdown.rows) {
    if ((row.kind !== "used" && row.kind !== "buffer") || (row.share ?? 0) <= 0) continue;
    const last = segments.at(-1);
    if (last && last.kind === row.kind && last.hue === row.hue) last.share += row.share ?? 0;
    else segments.push({ kind: row.kind, hue: row.hue, share: row.share ?? 0 });
  }
  return segments;
}

/// The space above a row that starts a group, as Claude Code desktop's Context card spaces them: a
/// row's height before the buffer and free space, a gap before the deferred categories.
function groupGap(rows: Breakdown["rows"], index: number): "group" | "deferred" | undefined {
  const row = rows[index];
  const before = rows[index - 1];
  if (!before || before.kind === row.kind) return undefined;
  if (row.kind === "deferred") return "deferred";
  return before.kind === "used" ? "group" : undefined;
}

/// The breakdown's bar, its rows and its folds, as Session Info and the ring's details draw them.
export function ContextBreakdownView({ breakdown }: { breakdown: Breakdown }) {
  const t = useT();
  const [open, setOpen] = useState<ReadonlySet<string>>(EMPTY_OPEN_SET);
  const tokens = intl.NumberFormat(undefined, COMPACT_TOKEN_OPTS);
  const share = intl.NumberFormat(undefined, SHARE_PERCENT_OPTS);
  const toggle = (id: string) =>
    setOpen((was) => {
      const next = new Set(was);
      if (!next.delete(id)) next.add(id);
      return next;
    });
  return (
    <div className="acpmux-context-breakdown">
      <div className="acpmux-session-info-context__bar" aria-hidden="true">
        {barSegments(breakdown).map((segment, index) => (
          <span
            key={index}
            data-kind={segment.kind}
            data-hue={segment.hue}
            style={{ width: `${segment.share * 100}%` }}
          />
        ))}
      </div>
      <ul className="acpmux-session-info-list">
        {breakdown.rows.map((row, index) => (
          <li
            key={`${row.name}-${index}`}
            className="acpmux-session-info-row"
            data-kind={row.kind}
            data-gap={groupGap(breakdown.rows, index)}
          >
            <span
              className="acpmux-session-info-context__swatch"
              data-kind={row.kind}
              data-hue={row.hue}
              aria-hidden="true"
            />
            <span className="acpmux-session-info-row__name">{row.name}</span>
            <span className="acpmux-session-info-row__end acpmux-session-info-context__count">
              {tokens.format(row.tokens)}
            </span>
            <span className="acpmux-session-info-context__share">
              {row.share === undefined ? "—" : share.format(row.share)}
            </span>
          </li>
        ))}
      </ul>
      {breakdown.lists.map((list) => (
        <div key={list.id} data-list={list.id}>
          <button
            type="button"
            className="acpmux-session-info-row acpmux-session-info-row--button acpmux-context-breakdown__fold"
            aria-expanded={open.has(list.id)}
            onClick={() => toggle(list.id)}
          >
            <Icon name="disclosure.collapsed" size={16} />
            <span className="acpmux-session-info-row__name">{t(LIST_LABEL[list.id])}</span>
            <span className="acpmux-session-info-row__end">{list.items.length}</span>
          </button>
          {open.has(list.id) && (
            <ul className="acpmux-session-info-list acpmux-context-breakdown__items">
              {list.items.map((item, index) => (
                <li key={`${item.name}-${index}`} className="acpmux-session-info-row">
                  <span className="acpmux-session-info-row__name">{item.name}</span>
                  {item.detail && <span className="acpmux-session-info-row__detail">{item.detail}</span>}
                  <span className="acpmux-session-info-row__end">{tokens.format(item.tokens)}</span>
                </li>
              ))}
            </ul>
          )}
        </div>
      ))}
    </div>
  );
}

export function ContextSection({
  usage,
  percent,
  breakdown: reported,
  onCompact,
}: {
  usage: { used: number; size: number };
  percent: number;
  /// Claude Code's /context, as acpmux kept it (`summary.contextBreakdown`).
  breakdown?: unknown;
  /// Sends the chat's agent its `/compact` (App.tsx `compactChat`); unset where the agent lists no
  /// compact command or the chat cannot be sent to, so no Compact shows.
  onCompact?: () => void;
}) {
  const t = useT();
  const tokens = intl.NumberFormat(undefined, COMPACT_TOKEN_OPTS);
  const share = intl.NumberFormat(undefined, SHARE_PERCENT_OPTS);
  const parts = contextParts(usage);
  const breakdown = contextBreakdown(reported);
  // Claude Code's free space is what is left before its autocompact buffer: the tokens until it
  // compacts on its own. Without a buffer row the harness does not say, so no count shows.
  let free: Breakdown["rows"][number] | undefined;
  if (breakdown) {
    let hasBuffer = false;
    let freeRow: Breakdown["rows"][number] | undefined;
    for (let i = 0; i < breakdown.rows.length; i += 1) {
      const row = breakdown.rows[i]!;
      if (row.kind === "buffer") hasBuffer = true;
      else if (row.kind === "free" && !freeRow) freeRow = row;
      if (hasBuffer && freeRow) break;
    }
    if (hasBuffer) free = freeRow;
  }
  const label = (id: ContextPart["id"]) => t(id === "used" ? "sessionInfo.context.used" : "sessionInfo.context.free");
  return (
    <div className="acpmux-session-info-context" data-section="context">
      <div className="acpmux-session-info-context__total">
        <span>{t("context.percent", { percent })}</span>
        <span className="acpmux-session-info-context__tokens">
          {tokens.format(usage.used)} / {tokens.format(usage.size)}
        </span>
      </div>
      {breakdown ? (
        <ContextBreakdownView breakdown={breakdown} />
      ) : (
        <>
          <div className="acpmux-session-info-context__bar" aria-hidden="true">
            {parts.map((part) =>
              part.id !== "free" && part.share > 0 ? (
                <span key={part.id} data-part={part.id} style={{ width: `${part.share * 100}%` }} />
              ) : null,
            )}
          </div>
          <ul className="acpmux-session-info-list">
            {parts.map((part) => (
              <li key={part.id} className="acpmux-session-info-row" data-part={part.id}>
                <span className="acpmux-session-info-context__swatch" data-part={part.id} aria-hidden="true" />
                <span className="acpmux-session-info-row__name">{label(part.id)}</span>
                <span className="acpmux-session-info-row__end acpmux-session-info-context__count">
                  {tokens.format(part.tokens)}
                </span>
                <span className="acpmux-session-info-context__share">{share.format(part.share)}</span>
              </li>
            ))}
          </ul>
        </>
      )}
      {onCompact && (
        <div className="acpmux-session-info-context__actions">
          {free && (
            <span className="acpmux-session-info-context__until">
              {t("sessionInfo.context.untilAutoCompact", { tokens: tokens.format(free.tokens) })}
            </span>
          )}
          <Button size="sm" variant="subtle" className="acpmux-session-info-context__compact" onClick={onCompact}>
            {t("sessionInfo.context.compactSession")}
          </Button>
        </div>
      )}
    </div>
  );
}
