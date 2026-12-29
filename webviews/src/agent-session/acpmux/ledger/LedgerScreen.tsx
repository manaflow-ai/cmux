// Costs (History > Costs): what agents spent on this machine, from `_acpmux/ledger`
// (ledgerModel.ts). A totals strip, a range and a group-by, then one row per session or group,
// most expensive first, each with a bar for its share and a mark for where its cost came from.
// A session row opens its chat. The price table's version sits small under the strip. History keeps
// the range, the grouping and the last answer while another tab shows (`LedgerCache`), so a return
// paints them at once while the range reads again.
//
// Tokens in is what the agent sent that was not a cache read: uncached input plus cache writes.
// Cache reads are the same context sent again at a tenth of the price; counted in, a long chat's
// input reads as many times what it is. What those reads saved against the input price is its own
// tile, and the note line says what share of all input came from cache.
//
// Cache reads and cache writes have tiles of their own, and each row says its share from cache.
//
// Copy CSV puts the rows shown (the range and the grouping) on the clipboard as CSV, the columns
// `acpmux ledger --csv` prints, for an audit or a spreadsheet. Save writes the same range and
// grouping to a file through the host's save panel, as that CSV or as JSON (`ledgerJson`): every
// session, read again at acpmux's most when the page holds only the top ones.
import React, { memo, useCallback, useEffect, useRef, useState, useLayoutEffect } from "react";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../../ui/Menu";
import { Select } from "../../../ui/Select";
import { Tabs, TabsList, TabsTrigger } from "../../../ui/Tabs";
import { VirtualList } from "../../../ui/VirtualList";
import { currentLanguage, useT, type Translate } from "../i18n";
import {
  cacheShare,
  formatCost,
  formatCount,
  formatDuration,
  groupLabel,
  LEDGER_EXPORT_LIMIT,
  LEDGER_GROUPS,
  LEDGER_RANGES,
  ledgerCsv,
  ledgerFileName,
  ledgerJson,
  ledgerShortfall,
  ledgerLines,
  ledgerParams,
  readLedger,
  tokensIn,
  type CostSource,
  type LedgerExportKind,
  type LedgerGroup,
  type LedgerLine,
  type LedgerRange,
  type LedgerReply,
  type LedgerTotals,
} from "./ledgerModel";
import { isOlderDaemon } from "../queue/queueModel";
import { UNKNOWN } from "../usageStats";
import type { LedgerCache } from "./ledgerCache";
import "./ledger.css";
import { intl } from "../../../ui/intl";
import { WithFacts } from "../chips/FactsHoverCard";

/// How rows read (gallery `agent-pane.costs`): `bars` a label over a share bar with the cost at the
/// end (shipped), `table` a column per measure, `stacked` the bar beneath a two-line label.
export type LedgerLook = "bars" | "table" | "stacked";

type LedgerState =
  | { phase: "loading"; reply?: LedgerReply }
  | { phase: "ready"; reply: LedgerReply }
  | { phase: "older" }
  | { phase: "failed"; reply?: LedgerReply };

const ROW_HEIGHT: Record<LedgerLook, number> = { bars: 52, table: 36, stacked: 60 };

/// What the note line says after a Save.
type SaveWord = "saved" | "copied" | "failed";

/// How a Save ended: the file was saved, the host could not save it so it went to the clipboard,
/// or the person dismissed the save panel.
export type LedgerSaveOutcome = "saved" | "copied" | "cancelled";

type Props = {
  /// `_acpmux/ledger` with `params` (direct.ts `ledger`).
  load(params: Record<string, unknown>): Promise<unknown>;
  /// Shows a session's chat.
  openSession(sessionId: string): void;
  /// Copies text, false when the clipboard refused it; without it there is no Copy CSV.
  copy?: (text: string) => Promise<boolean>;
  /// Saves a file (queue/historyPages.ts: the host's save panel, else the clipboard); rejects when
  /// neither took it. Unset: no Save.
  save?(text: string, suggestedName: string, kind: LedgerExportKind): Promise<LedgerSaveOutcome>;
  /// The Save menu starts open (the gallery).
  initialSaveOpen?: boolean;
  look?: LedgerLook;
  initialRange?: LedgerRange;
  initialGroup?: LedgerGroup;
  now?: number;
  cache?: LedgerCache;
};

function runCopyText(copy: (text: string) => Promise<boolean>, text: string): Promise<boolean> {
  try {
    return Promise.resolve(copy(text));
  } catch (error) {
    return Promise.reject(error);
  }
}

async function runLedgerSave(
  fetchAll: (() => Promise<unknown>) | undefined,
  fallback: LedgerReply,
  kind: LedgerExportKind,
  range: LedgerRange,
  group: LedgerGroup,
  save: NonNullable<Props["save"]>,
  isCurrent: () => boolean,
): Promise<{ outcome: SaveWord | undefined; shortfall?: { shown: number; total: number } } | null> {
  try {
    const data = fetchAll ? readLedger(await fetchAll()) : fallback;
    if (!isCurrent()) return null;
    const text = kind === "csv" ? ledgerCsv(data, group) : ledgerJson(data, range, group);
    const outcome = await save(text, ledgerFileName(data, range, group), kind);
    if (!isCurrent()) return null;
    const shortfall = ledgerShortfall(data, group);
    return {
      outcome: outcome === "cancelled" ? undefined : outcome,
      ...(shortfall ? { shortfall } : {}),
    };
  } catch {
    if (!isCurrent()) return null;
    return { outcome: "failed" };
  }
}

export function LedgerScreen({
  load,
  openSession,
  copy,
  save,
  initialSaveOpen,
  look = "bars",
  initialRange = "7d",
  initialGroup = "session",
  now,
  cache,
}: Props) {
  const t = useT();
  const locale = currentLanguage();
  const [range, setRange] = useState<LedgerRange>(() => cache?.view()?.range ?? initialRange);
  const [group, setGroup] = useState<LedgerGroup>(() => cache?.view()?.group ?? initialGroup);
  const [state, setState] = useState<LedgerState>(() => {
    const kept = cache?.view()?.reply;
    return kept ? { phase: "loading", reply: kept } : { phase: "loading" };
  });
  // What the last Copy CSV did, for the answer and grouping it copied: a new read or grouping
  // clears it.
  const [copied, setCopied] = useState<{ ok: boolean; of: LedgerReply; group: LedgerGroup } | undefined>();
  // What the last Save did, for the range and grouping it wrote.
  const [lastSave, setLastSave] = useState<{
    range: LedgerRange;
    group: LedgerGroup;
    outcome: SaveWord;
    /// Sessions the file is missing: more than acpmux returns in one read.
    shortfall?: { shown: number; total: number };
  }>();
  const request = useRef(0);
  const copyRequest = useRef(0);
  const saveRequest = useRef(0);
  const mounted = useRef(true);
  const loadRef = useRef(load);
  useLayoutEffect(() => {
    loadRef.current = load;
  }, [load]);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      copyRequest.current += 1;
      saveRequest.current += 1;
    };
  }, []);
  useEffect(() => {
    copyRequest.current += 1;
    saveRequest.current += 1;
  }, [range, group]);

  const read = useCallback(
    (which: LedgerRange) => {
      const id = ++request.current;
      // The last answer stays on screen while the next range loads.
      setState((previous) => ({
        phase: "loading",
        ...("reply" in previous && previous.reply ? { reply: previous.reply } : {}),
      }));
      loadRef.current(ledgerParams(which, now ?? Date.now())).then(
        (value) => {
          if (id === request.current) setState({ phase: "ready", reply: readLedger(value) });
        },
        (error: unknown) => {
          if (id !== request.current) return;
          // A failed read keeps the rows it had, and the status line says the read failed.
          setState((previous) =>
            isOlderDaemon(error)
              ? { phase: "older" }
              : { phase: "failed", ...("reply" in previous && previous.reply ? { reply: previous.reply } : {}) },
          );
        },
      );
    },
    [now],
  );

  useEffect(() => {
    read(range);
    const requests = request;
    return () => {
      // A reply after the page left is dropped.
      requests.current++;
    };
  }, [range, read]);

  const reply = "reply" in state ? state.reply : undefined;
  useEffect(() => {
    cache?.keep({ range, group, ...(reply ? { reply } : {}) });
  }, [cache, range, group, reply]);
  const lines = reply ? ledgerLines(reply, group) : [];
  // Only the answer for the range shown: while the next range loads, the last one is still on
  // screen, and copying it would export the wrong window.
  const copyCsv =
    copy && state.phase === "ready" && reply && lines.length > 0
      ? () => {
          const id = ++copyRequest.current;
          void runCopyText(copy, ledgerCsv(reply, group)).then(
            (ok) => {
              if (!mounted.current || copyRequest.current !== id) return;
              setCopied({ ok, of: reply, group });
            },
            () => {
              if (!mounted.current || copyRequest.current !== id) return;
              setCopied({ ok: false, of: reply, group });
            },
          );
        }
      : undefined;
  const copyNotice = copied && copied.of === reply && copied.group === group ? copied : undefined;
  const saved = lastSave?.range === range && lastSave.group === group ? lastSave : undefined;
  const saveNotice = saved?.outcome;
  // Like Copy CSV, only the answer for the range shown.
  const saveFile =
    save && state.phase === "ready" && reply && lines.length > 0
      ? async (kind: LedgerExportKind) => {
          const id = ++saveRequest.current;
          const isCurrent = () => mounted.current && saveRequest.current === id;
          // The page holds the top sessions only: the file reads them all, for the same range.
          const fetchAll =
            group === "session" && reply.totals.sessions > reply.rows.length
              ? () => loadRef.current(ledgerParams(range, reply.range.until ?? now ?? Date.now(), LEDGER_EXPORT_LIMIT))
              : undefined;
          const result = await runLedgerSave(fetchAll, reply, kind, range, group, save, isCurrent);
          if (!result || !isCurrent()) return;
          // A file short of sessions says so, saved or copied: its rows are not the whole range.
          setLastSave(
            result.outcome
              ? { range, group, outcome: result.outcome, ...(result.shortfall ? { shortfall: result.shortfall } : {}) }
              : undefined,
          );
        }
      : undefined;
  const fromCache = reply ? cacheShare(reply.totals) : undefined;
  // acpmux returns at most LEDGER_ROW_LIMIT sessions, the most recent; the totals count them all.
  const moreSessions =
    group === "session" && reply && reply.totals.sessions > reply.rows.length ? reply.totals.sessions : undefined;
  const status =
    state.phase === "older"
      ? t("ledger.older")
      : state.phase === "failed"
        ? t("ledger.failed")
        : !reply
          ? t("ledger.loading")
          : lines.length === 0
            ? t("ledger.empty")
            : "";

  const renderRow = (index: number, style: React.CSSProperties) => {
    const line = lines[index];
    if (!line) return null;
    return (
      <Line
        key={`${group}:${line.key}`}
        line={line}
        label={groupLabel(group, line, locale)}
        look={look}
        locale={locale}
        style={style}
        onOpen={line.sessionId ? openSession : undefined}
      />
    );
  };

  return (
    <div className="cst" data-look={look} data-loading={state.phase === "loading" || undefined}>
      <div className="cst-controls">
        <Tabs variant="segmented" value={range} onValueChange={(value) => setRange(value as LedgerRange)}>
          <TabsList aria-label={t("ledger.range")}>
            {LEDGER_RANGES.map((each) => (
              <TabsTrigger key={each} value={each}>
                {t(`ledger.range.${each}`)}
              </TabsTrigger>
            ))}
          </TabsList>
        </Tabs>
        <span className="cst-fill" />
        {copy && (
          <button
            type="button"
            className="cst-link"
            disabled={!(state.phase === "ready" && reply && lines.length > 0)}
            onClick={copyCsv}
          >
            {t("ledger.copyCsv")}
          </button>
        )}
        {save && (
          <Menu {...(initialSaveOpen ? { open: true } : {})}>
            <MenuButton
              className="cst-link"
              data-menu="costs-save"
              label={t("ledger.export")}
              disabled={!(state.phase === "ready" && reply && lines.length > 0)}
            >
              {t("ledger.export")}
            </MenuButton>
            <MenuPopup side="bottom" align="end" className="acpmux-quick-menu" label={t("ledger.export")}>
              <MenuItem className="acpmux-quick-item" onSelect={() => void saveFile?.("csv")}>
                {t("ledger.export.csv")}
              </MenuItem>
              <MenuItem className="acpmux-quick-item" onSelect={() => void saveFile?.("json")}>
                {t("ledger.export.json")}
              </MenuItem>
            </MenuPopup>
          </Menu>
        )}
        <Select
          label={t("ledger.group")}
          value={group}
          closeOnPick
          align="end"
          options={LEDGER_GROUPS.map((each) => ({ value: each, label: t(`ledger.group.${each}`) }))}
          onChange={(value) => setGroup(value as LedgerGroup)}
        />
      </div>
      <Strip totals={reply?.totals} locale={locale} t={t} />
      <div className="cst-table-note">
        {reply?.priceTable && <span>{t("ledger.priceTable", { version: reply.priceTable.version })}</span>}
        {fromCache !== undefined && fromCache > 0 && (
          <span>
            {t("ledger.cacheShare", {
              share: intl.NumberFormat(locale, { style: "percent", maximumFractionDigits: 0 }).format(fromCache),
            })}
          </span>
        )}
        {reply && reply.totals.unpricedTurns > 0 && (
          <span>{t("ledger.unpriced", { n: formatCount(reply.totals.unpricedTurns, locale) })}</span>
        )}
        {moreSessions !== undefined && (
          <span>
            {t("ledger.more", {
              shown: formatCount(reply!.rows.length, locale),
              total: formatCount(moreSessions, locale),
            })}
          </span>
        )}
        {copyNotice && (
          <output className="cst-copied" data-tone={copyNotice.ok ? "ok" : "error"}>
            {t(copyNotice.ok ? "ledger.copied" : "ledger.copyFailed")}
          </output>
        )}
        {saveNotice && (
          <output
            className="cst-copied"
            data-tone={saveNotice === "failed" ? "error" : saved?.shortfall ? "warning" : "ok"}
          >
            {t(`ledger.export.${saveNotice}`)}
            {/* Whole numbers: a compact 5K of 6K would hide how many are missing. */}
            {saved?.shortfall && saveNotice !== "failed"
              ? ` · ${t("ledger.export.partial", {
                  shown: intl.NumberFormat(locale).format(saved.shortfall.shown),
                  total: intl.NumberFormat(locale).format(saved.shortfall.total),
                })}`
              : null}
          </output>
        )}
        <span className="cst-fill" />
        {/* What the marks after a cost mean, for the marks this list shows. */}
        {visibleLegendSources(lines).map((source) => (
          <span key={source} className="cst-legend">
            <SourceMark source={source} />
            {t(SOURCE_KEY[source]!)}
          </span>
        ))}
      </div>
      {look === "table" && lines.length > 0 && (
        <div className="cst-head" aria-hidden="true">
          <span className="cst-head-label">{t(`ledger.group.${group}`)}</span>
          <span>{t("ledger.total.cost")}</span>
          <span>{t("ledger.total.tokensIn")}</span>
          <span data-col="cacheRead">{t("ledger.column.cacheRead")}</span>
          <span data-col="cacheWrite">{t("ledger.column.cacheWrite")}</span>
          <span data-col="fromCache">{t("ledger.column.fromCache")}</span>
          <span>{t("ledger.total.tokensOut")}</span>
          <span>{t("ledger.total.turns")}</span>
          <span>{t("ledger.total.time")}</span>
        </div>
      )}
      <div className="cst-scroll">
        {lines.length > 0 && (
          <VirtualList
            className="cst-list"
            // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- VirtualList's role prop, its scroller is a div
            role="list"
            label={t("ledger.title")}
            count={lines.length}
            estimateSize={() => ROW_HEIGHT[look]}
            overscan={8}
            renderRow={renderRow}
          />
        )}
        <div className="cst-status" aria-live="polite">
          {status}
          {state.phase === "failed" && (
            <button type="button" className="cst-link" onClick={() => read(range)}>
              {t("ledger.retry")}
            </button>
          )}
        </div>
      </div>
    </div>
  );
}

function Strip({ totals, locale, t }: { totals?: LedgerTotals; locale: string; t: Translate }) {
  // The tiles hold their place before the first answer: dashes, never a strip that pops in.
  const value = (render: (totals: LedgerTotals) => string) => (totals ? render(totals) : "–");
  const tiles: [string, string][] = [
    [t("ledger.total.cost"), value((each) => formatCost(each.costUsd, locale))],
    [t("ledger.total.tokensIn"), value((each) => formatCount(tokensIn(each), locale))],
    [t("ledger.total.cacheRead"), value((each) => formatCount(each.cacheReadTokens, locale))],
    [t("ledger.total.cacheWrite"), value((each) => formatCount(each.cacheWriteTokens, locale))],
    [t("ledger.total.tokensOut"), value((each) => formatCount(each.outputTokens, locale))],
    [t("ledger.total.cacheSaved"), value((each) => formatCost(each.cacheSavedUsd, locale))],
    [t("ledger.total.turns"), value((each) => formatCount(each.turns, locale))],
    [t("ledger.total.tools"), value((each) => formatCount(each.toolCalls, locale))],
    [t("ledger.total.time"), value((each) => formatDuration(each.wallMs, locale))],
  ];
  return (
    <dl className="cst-strip">
      {tiles.map(([label, shown]) => (
        <div key={label} className="cst-tile">
          <dt>{label}</dt>
          <dd>{shown}</dd>
        </div>
      ))}
    </dl>
  );
}

/// The share of a row's input read from cache (`cacheShare`), as the note line writes it; the
/// unknown mark with no input.
function fromCacheText(totals: LedgerTotals, locale: string): string {
  const share = cacheShare(totals);
  return share === undefined
    ? UNKNOWN
    : intl.NumberFormat(locale, { style: "percent", maximumFractionDigits: 0 }).format(share);
}

const SOURCE_KEY: Record<
  CostSource,
  "ledger.source.harness" | "ledger.source.table" | "ledger.source.mixed" | "ledger.source.unpriced" | undefined
> = {
  harness: "ledger.source.harness",
  table: "ledger.source.table",
  mixed: "ledger.source.mixed",
  unpriced: "ledger.source.unpriced",
  none: undefined,
};

const LEGEND: readonly CostSource[] = ["table", "mixed", "unpriced"];

function visibleLegendSources(lines: readonly { source: string }[]): (typeof LEGEND)[number][] {
  if (lines.length === 0) return [];
  const seen = new Set<string>();
  for (let i = 0; i < lines.length; i += 1) {
    seen.add(lines[i]!.source);
  }
  const out: (typeof LEGEND)[number][] = [];
  for (let i = 0; i < LEGEND.length; i += 1) {
    const source = LEGEND[i]!;
    if (seen.has(source)) out.push(source);
  }
  return out;
}

/// One row. Memoized: a row redraws only when its own numbers change.
const Line = memo(function Line({
  line,
  label,
  look,
  locale,
  style,
  onOpen,
}: {
  line: LedgerLine;
  label: string;
  look: LedgerLook;
  locale: string;
  style: React.CSSProperties;
  onOpen?: (sessionId: string) => void;
}) {
  const t = useT();
  const { totals } = line;
  const sourceKey = SOURCE_KEY[line.source];
  const source = sourceKey ? t(sourceKey) : undefined;
  const cost = formatCost(totals.costUsd, locale);
  const counts = t("ledger.row.meta", {
    turns: formatCount(totals.turns, locale),
    tokens: formatCount(tokensIn(totals) + totals.outputTokens, locale),
  });
  // A row with no input still says so ("— from cache"), as the table's column does.
  const fromCache = t("ledger.row.fromCache", { share: fromCacheText(totals, locale) });
  const meta = `${counts} · ${fromCache}`;
  const bar = (
    <span className="cst-bar" style={{ "--cst-share": line.share } as React.CSSProperties} aria-hidden="true" />
  );
  const body =
    look === "table" ? (
      <>
        {/* The tooltip keeps the cache counts where a narrow page drops their columns. */}
        <WithFacts
          facts={[
            {
              value: `${label}\n${t("ledger.row.cache", {
                read: formatCount(totals.cacheReadTokens, locale),
                write: formatCount(totals.cacheWriteTokens, locale),
              })} · ${fromCache}`,
            },
          ]}
        >
          {(facts) => (
            <span {...facts} className="cst-label">
              {label}
            </span>
          )}
        </WithFacts>
        <span className="cst-num">
          {cost}
          <SourceMark source={line.source} />
        </span>
        <span className="cst-num">{formatCount(tokensIn(totals), locale)}</span>
        <span className="cst-num" data-col="cacheRead">
          {formatCount(totals.cacheReadTokens, locale)}
        </span>
        <span className="cst-num" data-col="cacheWrite">
          {formatCount(totals.cacheWriteTokens, locale)}
        </span>
        <span className="cst-num" data-col="fromCache">
          {fromCacheText(totals, locale)}
        </span>
        <span className="cst-num">{formatCount(totals.outputTokens, locale)}</span>
        <span className="cst-num">{formatCount(totals.turns, locale)}</span>
        <span className="cst-num">{formatDuration(totals.wallMs, locale)}</span>
        {bar}
      </>
    ) : (
      <>
        {look === "bars" && bar}
        <span className="cst-text">
          <span className="cst-label">{label}</span>
          <span className="cst-detail">{line.detail ? `${line.detail} · ${meta}` : meta}</span>
        </span>
        <span className="cst-cost">
          {cost}
          <SourceMark source={line.source} />
        </span>
        {look === "stacked" && bar}
      </>
    );
  return (
    <div
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a virtualized row (absolute, transformed), not a flow <li>
      role="listitem"
      className="cst-item"
      style={style}
    >
      {onOpen && line.sessionId ? (
        <button
          type="button"
          className="cst-row"
          data-look={look}
          aria-label={`${label}, ${cost}${source ? `, ${source}` : ""}`}
          onClick={() => onOpen(line.sessionId!)}
        >
          {body}
        </button>
      ) : (
        <div className="cst-row" data-look={look}>
          {body}
        </div>
      )}
    </div>
  );
});

/// Where the cost came from, as a small mark after it: none for a cost the agent reported, a
/// hollow dot for one priced from the table, half for a mix, a dash for no price.
function SourceMark({ source }: { source: CostSource }) {
  if (source === "harness" || source === "none") return null;
  return <span className="cst-source" data-source={source} aria-hidden="true" />;
}
