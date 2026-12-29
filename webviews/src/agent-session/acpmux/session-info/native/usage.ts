// Session Info's Usage model, derived from the same usageStats source as UsageSection.tsx.
// The page formats and orders values; the App only draws rows and forwards actions.
import type { StringKey, Translate } from "../../i18n";
import type { AcpmuxSessionEntry } from "../../sessionList";
import { byUsage, cacheUsageRows, type SessionUsageStats, UNKNOWN, usageCost, usageTokens } from "../../usageStats";
import type { AcpmuxTimeBreakdown, AcpmuxUsageLimits } from "../../model";
import { hasUnknownCategoryTokens, normalizedTimeBreakdown } from "../timeBreakdownModel";
import { planLimitRows } from "../../usageLimits";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection } from "./model";

export const USAGE_SYMBOL = "waveform.path";
export const USAGE_SHOWN = 5;

const TIME_LABELS: Readonly<Record<string, StringKey>> = {
  read: "timeBreakdown.read",
  edit: "timeBreakdown.edit",
  run: "timeBreakdown.run",
  think: "timeBreakdown.think",
  person: "timeBreakdown.person",
  model: "timeBreakdown.model",
};

const known = <T>(value: T | undefined, format: (value: T) => string) =>
  value === undefined ? UNKNOWN : format(value);

const elapsed = (ms: number) => {
  const minutes = Math.floor(ms / 60_000);
  const seconds = Math.floor((ms % 60_000) / 1_000);
  return minutes ? `${minutes}m ${seconds}s` : `${seconds}s`;
};

const timeLabel = (id: string, t: Translate) => {
  const key = TIME_LABELS[id];
  return key ? t(key) : id;
};

function pushOwnRows(
  rows: NativeInfoRow[],
  stats: SessionUsageStats,
  t: Translate,
  locale: string | undefined,
  actions: NativeInfoActions,
  onCompact?: () => void,
  onShowSubagents?: () => void,
): void {
  const tokens = (value: number) => usageTokens(value, locale);
  rows.push({
    id: "own:cost",
    title: t("sessionInfo.usage.cost24h"),
    trailing: known(stats.costUsd24h, (cost) => usageCost(cost, locale)),
  });
  const cacheRows = cacheUsageRows(t, stats, locale);
  for (let i = 0; i < cacheRows.length; i += 1) {
    const row = cacheRows[i]!;
    rows.push({ id: `own:${row.id}`, title: row.name, trailing: row.value });
  }
  rows.push({
    id: "own:tokens",
    title: t("sessionInfo.usage.tokens24h"),
    trailing: known(stats.tokens24h, tokens),
  });
  const contextRow: NativeInfoRow = {
    id: "own:context",
    title: t("sessionInfo.usage.perCall"),
    trailing:
      stats.contextTokens !== undefined && stats.contextWindow
        ? `${tokens(stats.contextTokens)} / ${tokens(stats.contextWindow)}`
        : known(stats.contextTokens, tokens),
  };
  if (onCompact) {
    contextRow.buttons = [{ label: t("context.compact"), action: actions.add("usage.compact", onCompact) }];
  }
  rows.push(contextRow);
  const capRow: NativeInfoRow = {
    id: "own:cap",
    title: t("sessionInfo.usage.autocompact"),
    trailing:
      stats.autocompact === "none"
        ? t("sessionInfo.usage.noCap")
        : stats.autocompact === "capped"
          ? known(stats.autocompactCap, tokens)
          : UNKNOWN,
  };
  if (stats.autocompact === "none") {
    capRow.buttons = [
      {
        label: t("sessionInfo.usage.restartWithCap"),
        action: actions.add("usage.restartWithCap", () => undefined),
        disabled: true,
      },
    ];
    capRow.help = t("sessionInfo.usage.restartWithCapSoon");
  }
  rows.push(capRow);
  rows.push({
    id: "own:compactions",
    title: t("sessionInfo.usage.compactions24h"),
    trailing: known(stats.compactions24h, String),
  });
  const noSubagents =
    stats.subagentsLive === undefined && stats.subagents1h === undefined && stats.subagents24h === undefined;
  const subagentsRow: NativeInfoRow = {
    id: "own:subagents",
    title: t("sessionInfo.usage.subagents"),
    trailing: noSubagents
      ? UNKNOWN
      : t("sessionInfo.usage.subagentsValue", {
          live: known(stats.subagentsLive, String),
          hour: known(stats.subagents1h, String),
          day: known(stats.subagents24h, String),
        }),
  };
  if (onShowSubagents) {
    subagentsRow.buttons = [
      { label: t("sessionInfo.usage.showSubagents"), action: actions.add("usage.subagents", onShowSubagents) },
    ];
  }
  rows.push(subagentsRow);
  if (stats.launcher) {
    rows.push({
      id: "own:launcher",
      title: t("sessionInfo.usage.launcher"),
      trailing: stats.launcher,
    });
  }
}

export type UsageInput = {
  own?: SessionUsageStats;
  timeBreakdown?: AcpmuxTimeBreakdown;
  /// The account's plan usage limits this chat's harness reported (acpmux `usageLimits`).
  planLimits?: AcpmuxUsageLimits;
  sessions: readonly AcpmuxSessionEntry[];
  /// Parent may provide a memoized ranking; when absent, ranking only happens while open.
  ranked?: readonly AcpmuxSessionEntry[];
  /// Parent's memoized existence check keeps a folded section visible without sorting its rows.
  hasSessionUsage?: boolean;
  chatId?: string;
  onOpen?: (sessionId: string) => void;
  onCompact?: () => void;
  onShowSubagents?: () => void;
  onShowTurn?: (turnId: string) => void;
  locale?: string;
  sort?: "cost" | "context";
  onSortChange?: (sort: "cost" | "context") => void;
  expanded?: boolean;
  onExpandedChange?: (expanded: boolean) => void;
  open: boolean;
};

export function usageSection(
  input: UsageInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  let hasSessionUsage = input.hasSessionUsage;
  if (hasSessionUsage === undefined) {
    hasSessionUsage = false;
    for (let i = 0; i < input.sessions.length; i += 1) {
      if (input.sessions[i]!.usageStats) {
        hasSessionUsage = true;
        break;
      }
    }
  }
  const planRows = planLimitRows(input.planLimits, t, Date.now(), input.locale);
  const time = normalizedTimeBreakdown(input.timeBreakdown);
  const hasTime = time.totalMs > 0 || time.spans.length > 0;
  if (!input.own && !hasTime && !hasSessionUsage && !planRows.length) return undefined;
  const ranked = input.ranked ?? (input.open ? byUsage(input.sessions, input.sort ?? "cost") : []);
  const expanded = input.expanded === true;
  const sort = input.sort ?? "cost";
  const folds = ranked.length > USAGE_SHOWN;
  const shownCount = folds && !expanded ? USAGE_SHOWN : ranked.length;
  const rows: NativeInfoRow[] = [];
  if (input.own) pushOwnRows(rows, input.own, t, input.locale, actions, input.onCompact, input.onShowSubagents);
  if (hasTime) {
    rows.push({
      id: "time:head",
      title: t("timeBreakdown.title"),
      trailing:
        elapsed(time.totalMs) +
        (time.totalTokens === undefined
          ? ""
          : ` · ${t(time.tokensComplete ? "timeBreakdown.totalTokens" : "timeBreakdown.partialTokens", { tokens: usageTokens(time.totalTokens, input.locale) })}`),
    });
    let firstTurnByCategory: Map<string, string | undefined> | undefined;
    const onShowTurn = input.onShowTurn;
    if (onShowTurn && time.spans.length > 0) {
      firstTurnByCategory = new Map();
      for (let i = 0; i < time.spans.length; i += 1) {
        const span = time.spans[i]!;
        if (!firstTurnByCategory.has(span.category)) {
          firstTurnByCategory.set(span.category, span.turnId);
        }
      }
    }
    for (let i = 0; i < time.categories.length; i += 1) {
      const category = time.categories[i]!;
      const turnId = firstTurnByCategory?.get(category.id);
      const row: NativeInfoRow = {
        id: `time:${category.id}`,
        title: timeLabel(category.id, t),
        // Category attribution is intentionally omitted: the journal measures the turn's tokens,
        // but cannot prove which phase consumed them. The web chart shows the same explicit note.
        trailing: elapsed(category.wallMs),
      };
      if (turnId && onShowTurn) {
        row.action = actions.add(`time.show:${category.id}`, () => onShowTurn(turnId));
      }
      rows.push(row);
    }
    if (hasUnknownCategoryTokens(time)) {
      rows.push({ id: "time:tokens-unknown", title: t("timeBreakdown.tokensUnavailable") });
    }
  }
  // The plan's limits, as the composer ring's plan usage popover shows them (PlanUsageCard.tsx).
  if (planRows.length) {
    rows.push({ id: "plan", title: t("sessionInfo.usage.planLimits") });
    for (let i = 0; i < planRows.length; i += 1) {
      const row = planRows[i]!;
      rows.push({ id: `plan:${row.id}`, title: row.name, trailing: row.value });
    }
  }
  if (ranked.length && input.onSortChange) {
    const onSortChange = input.onSortChange;
    rows.push({
      id: "sort",
      title: t("sessionInfo.usage.allSessions"),
      buttons: [
        {
          label: t("sessionInfo.usage.sortCost"),
          action: actions.add("usage.sort:cost", () => onSortChange("cost")),
          disabled: sort === "cost",
        },
        {
          label: t("sessionInfo.usage.sortContext"),
          action: actions.add("usage.sort:context", () => onSortChange("context")),
          disabled: sort === "context",
        },
      ],
    });
  }
  const onOpen = input.onOpen;
  for (let i = 0; i < shownCount; i += 1) {
    const entry = ranked[i]!;
    const stats = entry.usageStats;
    if (!stats) continue;
    const place = entry.peer ?? entry.host;
    const named = entry.displayTitle || entry.title || entry.name || entry.sessionId;
    const title = entry.peer && named.startsWith(`${entry.peer}/`) ? named.slice(entry.peer.length + 1) : named;
    const value = sort === "context" ? stats.contextTokens : stats.costUsd24h;
    const row: NativeInfoRow = {
      id: `session:${entry.sessionId}`,
      symbol: "bubble.left",
      title,
      trailing:
        value === undefined
          ? UNKNOWN
          : sort === "context"
            ? usageTokens(value, input.locale)
            : usageCost(value, input.locale),
    };
    if (entry.harness) row.harness = entry.harness;
    if (place) row.detail = place;
    if (entry.sessionId !== input.chatId && onOpen) {
      row.action = actions.add(`usage.open:${entry.sessionId}`, () => onOpen(entry.sessionId));
    }
    rows.push(row);
  }
  const section: NativeInfoSection = {
    id: "usage",
    group: "about",
    title: t("sessionInfo.usage"),
    symbol: USAGE_SYMBOL,
    meta: input.own
      ? input.own.costUsd24h !== undefined
        ? t("sessionInfo.usage.cost24hValue", {
            cost: usageCost(input.own.costUsd24h, input.locale),
          })
        : input.own.tokens24h !== undefined
          ? t("sessionInfo.usage.tokens24hValue", {
              tokens: usageTokens(input.own.tokens24h, input.locale),
            })
          : undefined
      : undefined,
    open: input.open,
    foldable: true,
    reorderable: true,
    rows,
  };
  if (folds && input.onExpandedChange) {
    const onExpandedChange = input.onExpandedChange;
    section.more = {
      label: expanded ? t("summary.showFewer") : t("summary.viewAll", { n: ranked.length }),
      action: actions.add("usage.more", () => onExpandedChange(!expanded)),
    };
  }
  return section;
}
