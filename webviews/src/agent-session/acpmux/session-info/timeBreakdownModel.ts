import type { AcpmuxTimeBreakdown, AcpmuxTimeCategory, AcpmuxTimeSpan } from "../model";

export const TIME_SPANS_PER_PAGE = 24;
export const MAX_RETAINED_SPANS = 512;
export const TIME_CATEGORIES = ["read", "edit", "run", "think", "person", "model"] as const;
const TIME_CATEGORY_SET: ReadonlySet<string> = new Set(TIME_CATEGORIES);

/** Values safe for layout. Journal records can be partially written or from an older daemon. */
export function validTimeSpan(span: unknown): span is AcpmuxTimeSpan {
  if (!span || typeof span !== "object") return false;
  const value = span as AcpmuxTimeSpan;
  return (
    Number.isFinite(value.startAt) &&
    Number.isFinite(value.endAt) &&
    value.startAt >= 0 &&
    value.endAt >= value.startAt &&
    Number.isFinite(value.turnSeq) &&
    value.turnSeq >= 0 &&
    typeof value.category === "string" &&
    TIME_CATEGORY_SET.has(value.category)
  );
}

export function validTimeCategory(category: unknown): category is AcpmuxTimeCategory {
  if (!category || typeof category !== "object") return false;
  const value = category as AcpmuxTimeCategory;
  return (
    typeof value.id === "string" && TIME_CATEGORY_SET.has(value.id) && Number.isFinite(value.wallMs) && value.wallMs > 0
  );
}

function compareTimeSpans(a: AcpmuxTimeSpan, b: AcpmuxTimeSpan): number {
  return a.startAt - b.startAt || a.endAt - b.endAt || a.turnSeq - b.turnSeq;
}

/** Sanitizes and orders untrusted daemon data without mutating the snapshot. */
export function normalizedTimeBreakdown(input: unknown): AcpmuxTimeBreakdown {
  const breakdown = input && typeof input === "object" ? (input as Partial<AcpmuxTimeBreakdown>) : undefined;
  const rawSpans = breakdown && Array.isArray(breakdown.spans) ? breakdown.spans : undefined;
  const spans: AcpmuxTimeSpan[] = [];
  let sorted = true;
  let prev: AcpmuxTimeSpan | undefined;
  if (rawSpans) {
    for (let i = 0; i < rawSpans.length; i += 1) {
      const raw = rawSpans[i];
      if (!validTimeSpan(raw)) continue;
      const normalized: AcpmuxTimeSpan = {
        ...raw,
        turnId: typeof raw.turnId === "string" && raw.turnId ? raw.turnId : undefined,
        tokens: Number.isFinite(raw.tokens) && raw.tokens! >= 0 ? raw.tokens : undefined,
        turnTokens: Number.isFinite(raw.turnTokens) && raw.turnTokens! >= 0 ? raw.turnTokens : undefined,
      };
      if (sorted && prev !== undefined && compareTimeSpans(prev, normalized) > 0) sorted = false;
      prev = normalized;
      spans.push(normalized);
    }
    if (!sorted && spans.length > 1) spans.sort(compareTimeSpans);
  }
  const rawCategories = breakdown && Array.isArray(breakdown.categories) ? breakdown.categories : undefined;
  const categories: AcpmuxTimeCategory[] = [];
  if (rawCategories) {
    for (let i = 0; i < rawCategories.length; i += 1) {
      const raw = rawCategories[i];
      if (!validTimeCategory(raw)) continue;
      categories.push({
        ...raw,
        tokens: Number.isFinite(raw.tokens) && raw.tokens! >= 0 ? raw.tokens : undefined,
      });
    }
  }
  const retained = spans.length > MAX_RETAINED_SPANS ? spans.slice(-MAX_RETAINED_SPANS) : spans;
  const totalMs =
    breakdown && typeof breakdown.totalMs === "number" && Number.isFinite(breakdown.totalMs) && breakdown.totalMs >= 0
      ? breakdown.totalMs
      : 0;
  const totalTokens =
    breakdown &&
    typeof breakdown.totalTokens === "number" &&
    Number.isFinite(breakdown.totalTokens) &&
    breakdown.totalTokens >= 0
      ? breakdown.totalTokens
      : undefined;
  return {
    ...breakdown,
    totalMs,
    totalTokens,
    tokensComplete: breakdown?.tokensComplete === true,
    spans: retained,
    categories,
  };
}

export function pageCount(spanCount: number, pageSize = TIME_SPANS_PER_PAGE): number {
  return Math.max(1, Math.ceil(Math.max(0, spanCount) / Math.max(1, pageSize)));
}

/** Returns one bounded page, newest page first (page 0 is the most recent spans). */
export function timeSpanPage(
  spans: readonly AcpmuxTimeSpan[],
  page: number,
  pageSize = TIME_SPANS_PER_PAGE,
): AcpmuxTimeSpan[] {
  const size = Math.max(1, pageSize);
  const pages = pageCount(spans.length, size);
  const safePage = Math.min(Math.max(0, Math.floor(page)), pages - 1);
  const end = spans.length - safePage * size;
  return spans.slice(Math.max(0, end - size), end);
}

export function hasUnknownCategoryTokens(breakdown: AcpmuxTimeBreakdown): boolean {
  if (!breakdown.tokensComplete) return true;
  const categories = breakdown.categories;
  if (!Array.isArray(categories)) return false;
  for (let i = 0; i < categories.length; i += 1) {
    const category = categories[i];
    if (validTimeCategory(category) && category.tokens === undefined) return true;
  }
  return false;
}

export function turnTokenForSpan(span: AcpmuxTimeSpan): number | undefined {
  return Number.isFinite(span.turnTokens) && span.turnTokens! >= 0 ? span.turnTokens : undefined;
}
