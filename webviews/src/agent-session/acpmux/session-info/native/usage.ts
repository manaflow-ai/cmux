// Session Info's Usage model, derived from the same usageStats source as UsageSection.tsx.
// The page formats and orders values; the App only draws rows and forwards actions.
import type { Translate } from "../../i18n";
import type { AcpmuxSessionEntry } from "../../sessionList";
import { byUsage, cacheUsageRows, type SessionUsageStats, UNKNOWN, usageCost, usageTokens } from "../../usageStats";
import type { AcpmuxTimeBreakdown, AcpmuxUsageLimits } from "../../model";
import { hasUnknownCategoryTokens, normalizedTimeBreakdown } from "../timeBreakdownModel";
import { planLimitRows } from "../../usageLimits";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection } from "./model";

export const USAGE_SYMBOL = "waveform.path";
export const USAGE_SHOWN = 5;

const EMPTY_PLAN_ROWS: readonly { id: string; name: string; value: string }[] = [];

type CachedTime = {
  spansRef: unknown;
  spansLen: number;
  categoriesRef: unknown;
  totalMs: number;
  totalTokens: number | undefined;
  tokensComplete: boolean | undefined;
  time: AcpmuxTimeBreakdown;
  hasTime: boolean;
  unknownCategoryTokens: boolean;
  firstTurnByCategory: Map<string, string | undefined>;
};

const timeCache = new WeakMap<AcpmuxTimeBreakdown, CachedTime>();

function getCachedTime(raw: AcpmuxTimeBreakdown): CachedTime {
  const spansRef = raw.spans;
  const spansLen = Array.isArray(spansRef) ? spansRef.length : -1;
  const categoriesRef = raw.categories;
  const totalMs = raw.totalMs;
  const totalTokens = raw.totalTokens;
  const tokensComplete = raw.tokensComplete;
  const cached = timeCache.get(raw);
  if (
    cached !== undefined &&
    cached.spansRef === spansRef &&
    cached.spansLen === spansLen &&
    cached.categoriesRef === categoriesRef &&
    cached.totalMs === totalMs &&
    cached.totalTokens === totalTokens &&
    cached.tokensComplete === tokensComplete
  ) {
    return cached;
  }
  const time = normalizedTimeBreakdown(raw);
  const hasTime = time.totalMs > 0 || time.spans.length > 0;
  const firstTurnByCategory = new Map<string, string | undefined>();
  const spans = time.spans;
  for (let index = 0; index < spans.length; index += 1) {
    const span = spans[index]!;
    if (!firstTurnByCategory.has(span.category)) {
      firstTurnByCategory.set(span.category, span.turnId);
    }
  }
  const entry: CachedTime = {
    spansRef,
    spansLen,
    categoriesRef,
    totalMs,
    totalTokens,
    tokensComplete,
    time,
    hasTime,
    unknownCategoryTokens: hasTime && hasUnknownCategoryTokens(time),
    firstTurnByCategory,
  };
  timeCache.set(raw, entry);
  return entry;
}

const elapsed = (ms: number) => {
  const minutes = Math.floor(ms / 60_000);
  const seconds = Math.floor((ms % 60_000) / 1_000);
  return minutes ? `${minutes}m ${seconds}s` : `${seconds}s`;
};

function timeLabel(id: string, t: Translate): string {
  switch (id) {
    case "read":
      return t("timeBreakdown.read");
    case "edit":
      return t("timeBreakdown.edit");
    case "run":
      return t("timeBreakdown.run");
    case "think":
      return t("timeBreakdown.think");
    case "person":
      return t("timeBreakdown.person");
    case "model":
      return t("timeBreakdown.model");
    default:
      return id;
  }
}

function pushOwnRows(
  rows: NativeInfoRow[],
  stats: SessionUsageStats,
  t: Translate,
  locale: string | undefined,
  actions: NativeInfoActions,
  onCompact?: () => void,
  onShowSubagents?: () => void,
): void {
  rows.push({
    id: "own:cost",
    title: t("sessionInfo.usage.cost24h"),
    trailing: stats.costUsd24h === undefined ? UNKNOWN : usageCost(stats.costUsd24h, locale),
  });
  const cacheRows = cacheUsageRows(t, stats, locale);
  for (let index = 0; index < cacheRows.length; index += 1) {
    const row = cacheRows[index]!;
    rows.push({ id: `own:${row.id}`, title: row.name, trailing: row.value });
  }
  rows.push({
    id: "own:tokens",
    title: t("sessionInfo.usage.tokens24h"),
    trailing: stats.tokens24h === undefined ? UNKNOWN : usageTokens(stats.tokens24h, locale),
  });
  const contextRow: NativeInfoRow = {
    id: "own:context",
    title: t("sessionInfo.usage.perCall"),
    trailing:
      stats.contextTokens !== undefined && stats.contextWindow
        ? `${usageTokens(stats.contextTokens, locale)} / ${usageTokens(stats.contextWindow, locale)}`
        : stats.contextTokens === undefined
          ? UNKNOWN
          : usageTokens(stats.contextTokens, locale),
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
          ? stats.autocompactCap === undefined
            ? UNKNOWN
            : usageTokens(stats.autocompactCap, locale)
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
    trailing: stats.compactions24h === undefined ? UNKNOWN : String(stats.compactions24h),
  });
  const subagentsRow: NativeInfoRow = {
    id: "own:subagents",
    title: t("sessionInfo.usage.subagents"),
    trailing:
      stats.subagentsLive === undefined && stats.subagents1h === undefined && stats.subagents24h === undefined
        ? UNKNOWN
        : t("sessionInfo.usage.subagentsValue", {
            live: stats.subagentsLive === undefined ? UNKNOWN : String(stats.subagentsLive),
            hour: stats.subagents1h === undefined ? UNKNOWN : String(stats.subagents1h),
            day: stats.subagents24h === undefined ? UNKNOWN : String(stats.subagents24h),
          }),
  };
  if (onShowSubagents) {
    subagentsRow.buttons = [
      {
        label: t("sessionInfo.usage.showSubagents"),
        action: actions.add("usage.subagents", onShowSubagents),
      },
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
    const sessions = input.sessions;
    for (let index = 0; index < sessions.length; index += 1) {
      if (sessions[index]!.usageStats) {
        hasSessionUsage = true;
        break;
      }
    }
  }
  const planRows = input.planLimits ? planLimitRows(input.planLimits, t, Date.now(), input.locale) : EMPTY_PLAN_ROWS;
  const cachedTime = input.timeBreakdown ? getCachedTime(input.timeBreakdown) : undefined;
  const hasTime = cachedTime !== undefined && cachedTime.hasTime;
  if (!input.own && !hasTime && !hasSessionUsage && !planRows.length) return undefined;
  const sort = input.sort ?? "cost";
  const ranked = input.ranked ?? (input.open ? byUsage(input.sessions, sort) : []);
  const expanded = input.expanded === true;
  const folds = ranked.length > USAGE_SHOWN;
  const shownCount = folds && !expanded ? USAGE_SHOWN : ranked.length;
  const rows: NativeInfoRow[] = [];
  if (input.own) pushOwnRows(rows, input.own, t, input.locale, actions, input.onCompact, input.onShowSubagents);
  if (hasTime) {
    const time = cachedTime.time;
    rows.push({
      id: "time:head",
      title: t("timeBreakdown.title"),
      trailing:
        elapsed(time.totalMs) +
        (time.totalTokens === undefined
          ? ""
          : ` · ${t(time.tokensComplete ? "timeBreakdown.totalTokens" : "timeBreakdown.partialTokens", { tokens: usageTokens(time.totalTokens, input.locale) })}`),
    });
    const firstTurnByCategory = input.onShowTurn ? cachedTime.firstTurnByCategory : undefined;
    const categories = time.categories;
    for (let index = 0; index < categories.length; index += 1) {
      const category = categories[index]!;
      const turnId = firstTurnByCategory?.get(category.id);
      const row: NativeInfoRow = {
        id: `time:${category.id}`,
        title: timeLabel(category.id, t),
        // Category attribution is intentionally omitted: the journal measures the turn's tokens,
        // but cannot prove which phase consumed them. The web chart shows the same explicit note.
        trailing: elapsed(category.wallMs),
      };
      if (turnId && input.onShowTurn) {
        const onShowTurn = input.onShowTurn;
        row.action = actions.add(`time.show:${category.id}`, () => onShowTurn(turnId));
      }
      rows.push(row);
    }
    if (cachedTime.unknownCategoryTokens) {
      rows.push({ id: "time:tokens-unknown", title: t("timeBreakdown.tokensUnavailable") });
    }
  }
  // The plan's limits, as the composer ring's plan usage popover shows them (PlanUsageCard.tsx).
  if (planRows.length) {
    rows.push({ id: "plan", title: t("sessionInfo.usage.planLimits") });
    for (let index = 0; index < planRows.length; index += 1) {
      const row = planRows[index]!;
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
  for (let index = 0; index < shownCount; index += 1) {
    const entry = ranked[index]!;
    const stats = entry.usageStats;
    if (!stats) continue;
    const place = entry.peer ?? entry.host;
    const named = entry.displayTitle || entry.title || entry.name || entry.sessionId;
    const title =
      entry.peer &&
      named.length > entry.peer.length &&
      named.charCodeAt(entry.peer.length) === 47 &&
      named.startsWith(entry.peer)
        ? named.slice(entry.peer.length + 1)
        : named;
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
      const sessionId = entry.sessionId;
      row.action = actions.add(`usage.open:${sessionId}`, () => onOpen(sessionId));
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
