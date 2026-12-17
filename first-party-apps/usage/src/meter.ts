/** The live agent/API usage folded by the host from chat.list. */
export interface MeterWindow {
  id: string
  usedPercent: number
  resetsAtMs: number | null
}

export interface MeterProvider {
  provider: string
  chats: number
  working: number
  tokens24h: number | null
  costUsd24h: number | null
  calls24h: number | null
  limits: {
    plan: string | null
    windows: MeterWindow[]
    chat: string
    reportedAtMs: number | null
  } | null
}

export interface MeterTotals {
  chats: number
  working: number
  tokens24h: number | null
  costUsd24h: number | null
  calls24h: number | null
}

export interface MeterSnapshot {
  providers: MeterProvider[]
  totals: MeterTotals
}

const object = (value: unknown): Record<string, unknown> => (value && typeof value === "object" ? (value as Record<string, unknown>) : {})
const text = (value: unknown): string | null => (typeof value === "string" && value.length > 0 ? value : null)
const finite = (value: unknown): number | null => (typeof value === "number" && Number.isFinite(value) ? value : null)
const whole = (value: unknown): number => Math.max(0, Math.floor(finite(value) ?? 0))
const optionalWhole = (value: unknown): number | null => (finite(value) === null ? null : whole(value))

function normalizeWindow(value: unknown): MeterWindow | null {
  const raw = object(value)
  const id = text(raw.id)
  const usedPercent = finite(raw.usedPercent)
  if (!id || usedPercent === null) return null
  return {
    id,
    usedPercent: Math.max(0, Math.min(100, usedPercent)),
    resetsAtMs: finite(raw.resetsAtMs)
  }
}

function normalizeProvider(value: unknown): MeterProvider | null {
  const raw = object(value)
  const provider = text(raw.provider)
  if (!provider) return null
  const limitsRaw = raw.limits === null ? null : object(raw.limits)
  const windows = limitsRaw ? (Array.isArray(limitsRaw.windows) ? limitsRaw.windows.map(normalizeWindow).filter((x): x is MeterWindow => x !== null) : []) : []
  return {
    provider,
    chats: whole(raw.chats),
    working: whole(raw.working),
    tokens24h: finite(raw.tokens24h),
    costUsd24h: finite(raw.costUsd24h),
    calls24h: finite(raw.calls24h),
    limits:
      limitsRaw && windows.length > 0
        ? {
            plan: text(limitsRaw.plan),
            windows,
            chat: text(limitsRaw.chat) ?? "",
            reportedAtMs: finite(limitsRaw.reportedAtMs)
          }
        : null
  }
}

const add = (a: number | null, b: number | null) => (b === null ? a : (a ?? 0) + b)

/** Normalizes the typed host signal so app rendering remains safe across old cached values. */
export function normalizeMeter(value: unknown): MeterSnapshot | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null
  const raw = object(value)
  const hasProviders = Array.isArray(raw.providers)
  const hasTotals = raw.totals !== null && typeof raw.totals === "object" && !Array.isArray(raw.totals)
  if (!hasProviders && !hasTotals) return null
  const providers = (hasProviders ? raw.providers : []).map(normalizeProvider).filter((x): x is MeterProvider => x !== null)
  const totalsRaw = object(raw.totals)
  const totals = {
    chats: optionalWhole(totalsRaw.chats),
    working: optionalWhole(totalsRaw.working),
    tokens24h: finite(totalsRaw.tokens24h),
    costUsd24h: finite(totalsRaw.costUsd24h),
    calls24h: finite(totalsRaw.calls24h)
  }
  const derived = providers.reduce(
    (sum, provider) => ({
      chats: sum.chats + provider.chats,
      working: sum.working + provider.working,
      tokens24h: add(sum.tokens24h, provider.tokens24h),
      costUsd24h: add(sum.costUsd24h, provider.costUsd24h),
      calls24h: add(sum.calls24h, provider.calls24h)
    }),
    { chats: 0, working: 0, tokens24h: null as number | null, costUsd24h: null as number | null, calls24h: null as number | null }
  )
  return {
    providers,
    totals: {
      chats: totals.chats ?? derived.chats,
      working: totals.working ?? derived.working,
      tokens24h: totals.tokens24h ?? derived.tokens24h,
      costUsd24h: totals.costUsd24h ?? derived.costUsd24h,
      calls24h: totals.calls24h ?? derived.calls24h
    }
  }
}
