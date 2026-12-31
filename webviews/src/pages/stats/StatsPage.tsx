// The Stats page (hq#1920): what this machine's agents did, from the local session logs only.
// Tiles first (agent time, time waiting on you, turns, peak parallel agents, streak), then the
// activity heatmap, the time of day, each agent's share, how turns ended and what needed you, then
// the person's opt-in usage patterns (commands, splits, agents, connections; counts only).
import { useSyncExternalStore } from "react";
import { useAutoRetry } from "../../agent-session/acpmux/autoRetry";
import type { Strings } from "../shared/i18n";
import { harnessName } from "./harnessNames";
import {
  attentionRows,
  formatCount,
  formatDay,
  formatDays,
  formatDuration,
  formatHour,
  formatWait,
  heatmap,
  hourShares,
  stripLabel,
  usageGroups,
} from "./shape";
import type { StatsStore } from "./store";
import { RANGES, type StatsSummary, type UsagePatterns } from "./types";
import { intl } from "../../ui/intl";

const RATIO_FORMAT_OPTS: Intl.NumberFormatOptions = { maximumFractionDigits: 2 };
const MULTIPLE_FORMAT_OPTS: Intl.NumberFormatOptions = { minimumFractionDigits: 1, maximumFractionDigits: 1 };
const EMPTY_HEAT_CELLS: ReturnType<typeof heatmap> = [];

export function StatsPage({ store, strings }: { store: StatsStore; strings: Strings }) {
  const snapshot = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const { summary, range } = snapshot;
  // A read that failed (acpmux starting or not answering) is read again on its own (Leo, 2026-11-22: a
  // "try again" is a vacuous decision); only one that lasts the deadline says so, in one quiet line.
  const { stillTrying } = useAutoRetry(snapshot.failed, () => void store.refresh(), { busy: snapshot.loading });

  if (snapshot.unavailable) return <p className="stats-message">{strings.t("stats.page.unavailable")}</p>;

  return (
    <div className="stats">
      <header className="stats-header">
        <div>
          <h1 className="stats-title">{strings.t("stats.page.title")}</h1>
        </div>
        <fieldset className="stats-ranges" aria-label={strings.t("stats.range.label")}>
          {RANGES.map((option) => (
            <button
              key={option}
              type="button"
              aria-pressed={option === range}
              className={option === range ? "stats-range is-selected" : "stats-range"}
              onClick={() => void store.setRange(option)}
            >
              {strings.t(`stats.range.${option}`)}
            </button>
          ))}
        </fieldset>
      </header>
      {/* The last summary stays while a failed read is asked again; past the deadline one quiet line says so. */}
      {snapshot.failed && stillTrying ? (
        <p className="stats-message stats-muted">{snapshot.failed.message ?? strings.t("stats.page.stillLoading")}</p>
      ) : null}
      {summary ? (
        <Summary summary={summary} strings={strings} />
      ) : snapshot.failed && stillTrying ? null : (
        <p className="stats-message stats-muted">{strings.t("stats.page.loading")}</p>
      )}
    </div>
  );
}

function Summary({ summary, strings }: { summary: StatsSummary; strings: Strings }) {
  const language = strings.language;
  // The range this summary covers: while another range loads, the old summary keeps its own grid.
  const range = Math.round((summary.until - summary.since) / 86_400_000);
  const count = (value: number) => formatCount(value, language);
  const duration = (ms: number) => formatDuration(ms, language);
  const empty = summary.turns === 0 && summary.workingMs === 0;
  const attention = attentionRows(summary);
  const ratio = intl.NumberFormat(language, RATIO_FORMAT_OPTS);
  const cells = heatmap(summary.days, summary.until, summary.tzOffsetMinutes, range);
  let days: typeof cells = EMPTY_HEAT_CELLS;
  if (range <= 31) {
    let firstDay = 0;
    while (firstDay < cells.length && !cells[firstDay]!.day) firstDay += 1;
    days = firstDay === 0 ? cells : cells.slice(firstDay);
  }
  const tiles: { key: string; value: string; detail?: string }[] = [
    { key: "stats.tile.agentTime", value: duration(summary.workingMs) },
    { key: "stats.tile.waiting", value: duration(summary.waitingMs) },
    { key: "stats.tile.turns", value: count(summary.turns) },
    { key: "stats.tile.peak", value: count(summary.peakParallel) },
    {
      key: "stats.tile.streak",
      value: formatDays(summary.streak.current, language),
      detail: strings.format("stats.tile.longest", formatDays(summary.streak.longest, language)),
    },
    { key: "stats.tile.sessions", value: count(summary.sessions) },
    { key: "stats.tile.toolCalls", value: count(summary.toolCalls) },
    { key: "stats.tile.steers", value: count(summary.steers) },
    { key: "stats.tile.approvals", value: count(summary.permissionRequests) },
  ];
  // Hours of agent work per hour on the clock (acpmux's `busyMs`, the union of working time);
  // absent from an older acpmux, and nothing to say before anything worked.
  const multiple = summary.busyMs ? summary.workingMs / summary.busyMs : null;
  return (
    <>
      {multiple !== null && (
        <section className="stats-payoff" aria-label={strings.t("stats.payoff.label")}>
          <div className="stats-tile-label">{strings.t("stats.payoff.label")}</div>
          <div className="stats-payoff-value">
            {strings.format(
              "stats.payoff.multiple",
              intl.NumberFormat(language, MULTIPLE_FORMAT_OPTS).format(multiple),
            )}
          </div>
          <div className="stats-payoff-detail">
            {strings.format("stats.payoff.detail", duration(summary.workingMs), duration(summary.busyMs!))}
          </div>
        </section>
      )}
      {summary.permissionAuto > 0 && (
        <section className="stats-payoff" aria-label={strings.t("stats.autoAnswers.label")}>
          <div className="stats-tile-label">{strings.t("stats.autoAnswers.label")}</div>
          <div className="stats-payoff-value">{count(summary.permissionAuto)}</div>
          {summary.permissionWaitAvoidedMs !== undefined && (
            <div className="stats-payoff-detail">
              {strings.format("stats.autoAnswers.waitAvoided", formatWait(summary.permissionWaitAvoidedMs, language))}
            </div>
          )}
        </section>
      )}
      <section className="stats-tiles">
        {tiles.map((tile) => (
          <div key={tile.key} className="stats-tile">
            <div className="stats-tile-label">{strings.t(tile.key)}</div>
            <div className="stats-tile-value">{tile.value}</div>
            {tile.detail && <div className="stats-tile-detail">{tile.detail}</div>}
          </div>
        ))}
      </section>
      {empty && <p className="stats-message stats-muted">{strings.t("stats.page.empty")}</p>}
      <section className="stats-section">
        <h2 className="stats-section-title">{strings.t("stats.section.activity")}</h2>
        {range > 31 ? (
          <div className="stats-heatmap">
            {cells.map((cell, index) => (
              <div
                key={cell.day ?? `pad-${index}`}
                className={cell.day ? `stats-heat stats-heat-${cell.level}` : "stats-heat is-padding"}
                title={cell.day ? `${formatDay(cell.day, language)} · ${duration(cell.workingMs)}` : undefined}
              />
            ))}
          </div>
        ) : (
          // A week or a month is too few columns for the weekday grid: one row of days fills the width.
          <div className="stats-days">
            {days.map((cell, index) => (
              <div
                key={cell.day}
                className="stats-day"
                // tooltip-allow: the day shows a short label; the tooltip is its date and working time
                title={`${formatDay(cell.day!, language)} · ${duration(cell.workingMs)}`}
              >
                <div className={`stats-heat stats-heat-${cell.level}`} />
                <span className="stats-day-label">
                  {stripLabel(cell.day!, days.length - 1 - index, range, language)}
                </span>
              </div>
            ))}
          </div>
        )}
      </section>
      <section className="stats-section">
        <h2 className="stats-section-title">{strings.t("stats.section.hours")}</h2>
        <div className="stats-hours">
          {hourShares(summary.hours).map((share, hour) => (
            <div
              key={hour}
              className="stats-hour"
              title={`${formatHour(hour, language)} · ${duration(summary.hours[hour] ?? 0)}`}
            >
              <div className="stats-hour-bar" style={{ height: `${Math.round(share * 100)}%` }} />
            </div>
          ))}
        </div>
      </section>
      {summary.harnesses.length > 0 && (
        <section className="stats-section">
          <h2 className="stats-section-title">{strings.t("stats.section.harnesses")}</h2>
          <ul className="stats-harnesses">
            {summary.harnesses.map((harness) => (
              <li key={harness.harness} className="stats-harness">
                <span className="stats-harness-name">{harnessName(harness.harness)}</span>
                <span className="stats-harness-track">
                  <span
                    className="stats-harness-bar"
                    style={{ width: `${Math.round((100 * harness.workingMs) / Math.max(1, summary.workingMs))}%` }}
                  />
                </span>
                <span className="stats-harness-value">{duration(harness.workingMs)}</span>
                <span className="stats-harness-value stats-muted">{count(harness.turns)}</span>
              </li>
            ))}
          </ul>
        </section>
      )}
      <section className="stats-section">
        <h2 className="stats-section-title">{strings.t("stats.section.outcomes")}</h2>
        <dl className="stats-outcomes">
          {(
            [
              ["stats.outcome.completed", summary.turnsCompleted],
              ["stats.outcome.cancelled", summary.turnsCancelled],
              ["stats.outcome.failed", summary.turnsFailed],
            ] as const
          ).map(([key, value]) => (
            <div key={key} className="stats-outcome">
              <dt>{strings.t(key)}</dt>
              <dd>{count(value)}</dd>
            </div>
          ))}
        </dl>
      </section>
      {attention.length > 0 && (
        <section className="stats-section stats-attention">
          <h2 className="stats-section-title">{strings.t("stats.section.attention")}</h2>
          <dl className="stats-outcomes">
            {attention.map((row) => (
              <div key={row.key} className="stats-outcome">
                <dt>{strings.t(row.key)}</dt>
                <dd>
                  {"wait" in row
                    ? formatWait(row.wait, language)
                    : "count" in row
                      ? count(row.count)
                      : ratio.format(row.ratio)}
                </dd>
              </div>
            ))}
          </dl>
        </section>
      )}
      {summary.usagePatterns && <UsageSection patterns={summary.usagePatterns} strings={strings} />}
    </>
  );
}

/** Usage Patterns: off says how to turn it on; on shows each family's top keys as bars. */
export function UsageSection({ patterns, strings }: { patterns: UsagePatterns; strings: Strings }) {
  const language = strings.language;
  const count = (value: number) => formatCount(value, language);
  const groups = usageGroups(patterns.rollup.counts);
  const peak = patterns.rollup.peaks["connections.open"];
  const since = patterns.rollup.since;
  return (
    <section className="stats-section stats-usage">
      <h2 className="stats-section-title">{strings.t("stats.section.usage")}</h2>
      {!patterns.enabled && groups.length === 0 ? (
        <p className="stats-message stats-muted">{strings.t("stats.usage.off")}</p>
      ) : groups.length === 0 ? (
        <p className="stats-message stats-muted">{strings.t("stats.usage.empty")}</p>
      ) : (
        <>
          {!patterns.enabled && <p className="stats-muted">{strings.t("stats.usage.off")}</p>}
          {since > 0 && (
            <p className="stats-muted stats-usage-since">
              {strings.format("stats.usage.since", formatDay(new Date(since).toISOString().slice(0, 10), language))}
            </p>
          )}
          <div className="stats-usage-groups">
            {groups.map((group) => (
              <div key={group.family} className="stats-usage-group">
                <div className="stats-usage-head">
                  <span>{strings.t(group.titleKey)}</span>
                  <span className="stats-harness-value">
                    {count(group.family === "machine" ? group.distinct : group.total)}
                  </span>
                </div>
                {group.rows.length > 0 && (
                  <ul className="stats-harnesses">
                    {group.rows.map((row) => (
                      <li key={row.key} className="stats-harness">
                        <span className="stats-harness-name stats-usage-key">
                          {group.family.startsWith("agent-") ? harnessName(row.key) : row.key}
                        </span>
                        <span className="stats-harness-track">
                          <span
                            className="stats-harness-bar"
                            style={{
                              width: `${Math.round((100 * row.count) / Math.max(1, group.rows[0]?.count ?? 1))}%`,
                            }}
                          />
                        </span>
                        <span className="stats-harness-value">{count(row.count)}</span>
                      </li>
                    ))}
                  </ul>
                )}
              </div>
            ))}
          </div>
          {peak !== undefined && peak > 0 && (
            <dl className="stats-outcomes">
              <div className="stats-outcome">
                <dt>{strings.t("stats.usage.peak")}</dt>
                <dd>{count(peak)}</dd>
              </div>
            </dl>
          )}
        </>
      )}
    </section>
  );
}
