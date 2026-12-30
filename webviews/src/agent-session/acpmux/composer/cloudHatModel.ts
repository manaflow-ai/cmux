// Pure Cloud v3 composer-hat status model, slow-wake hysteresis, and React store hook.
//
// Consumes `CloudV3WebviewAdapter` snapshots (`clients/ts/cloud/src/v3/uiAdapter.ts`) and derives
// at most one calm, prioritized status row for the composer hat — returning `null` whenever Cloud
// is healthy on WSS with zero queued prompts and no slow wake in progress.
//
// Hysteresis discipline:
// - Normal ~105-200 ms UFFD wakes stay completely invisible (`CLOUD_WAKE_SHOW_DELAY_MS = 500`).
// - Once a slow wake crosses 500 ms and becomes visible, it holds for at least
//   `CLOUD_WAKE_MIN_DWELL_MS = 350` ms so it never flashes for a single frame when the wake lands.
// - At rest, zero timers are scheduled; while waiting on a threshold or dwell, one visibility-aware
//   timer runs and hibernates when the page is hidden (`ui/visibleInterval.ts`).
import { useEffect, useMemo, useState, useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/** Normal ~105-200 ms UFFD wakes remain completely invisible; only wakes >= 500 ms surface. */
export const CLOUD_WAKE_SHOW_DELAY_MS = 500;

/** Once the waking row becomes visible, keep it drawn for at least 350 ms so it never flashes. */
export const CLOUD_WAKE_MIN_DWELL_MS = 350;

const MAX_PORTAL_URL_LENGTH = 2048;
function hasControlChar(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) return true;
  }
  return false;
}
const WHITESPACE_RE = /\s/;

export type CloudV3TransportMode = "wss" | "sse_fallback" | "reconnecting" | "captive_portal" | "offline";

export type CloudV3StatusBannerKind =
  | "session_superseded"
  | "captive_portal"
  | "offline"
  | "reconnecting"
  | "sse_fallback"
  | "outbox_flushing";

export interface CloudV3OutboxBannerView {
  readonly count: number;
  readonly message: string;
  readonly flushing: boolean;
}

export interface CloudV3CaptivePortalBannerView {
  readonly visible: true;
  readonly message: string;
  readonly detail: string;
  readonly portalUrl: string | null;
  readonly portalHost: string | null;
  readonly loggedOut: false;
}

export interface CloudV3StatusBannerView {
  readonly kind: CloudV3StatusBannerKind;
  readonly severity: "info" | "warning" | "error";
  readonly title: string;
  readonly detail: string;
  readonly pendingOutboxCount: number;
  readonly portalUrl: string | null;
  readonly portalHost: string | null;
  readonly loggedOut: boolean;
  readonly canRetry: boolean;
}

/**
 * Structural view of `CloudV3WebviewViewModel` / `CloudV3ConnectionSnapshot` from
 * `clients/ts/cloud/src/v3/uiAdapter.ts` so `webviews` stays decoupled from runtime cloud imports
 * while accepting `CloudV3WebviewAdapter.getSnapshot()` directly.
 */
export interface CloudV3WebviewSnapshot {
  readonly transportMode: CloudV3TransportMode;
  readonly fencingEpochStale: boolean;
  readonly pendingOutboxCount: number;
  readonly outboxBanner: CloudV3OutboxBannerView | null;
  readonly captivePortalBanner: CloudV3CaptivePortalBannerView | null;
  readonly statusBanner?: CloudV3StatusBannerView | null;
  readonly isOnline?: boolean;
  readonly isConnected?: boolean;
  readonly isDegraded?: boolean;
}

/** `useSyncExternalStore`-compatible source (directly satisfied by `CloudV3WebviewAdapter`). */
export interface CloudV3WebviewSnapshotSource {
  readonly subscribe: (listener: () => void) => () => void;
  readonly getSnapshot: () => CloudV3WebviewSnapshot | null;
}

export type CloudHatRowKind =
  | "session_superseded"
  | "captive_portal"
  | "offline"
  | "waking"
  | "reconnecting"
  | "sse_fallback"
  | "outbox_flushing";

export type CloudHatRowTone = "error" | "warning" | "neutral" | "subtle";

export type CloudHatRowActionKind = "reload" | "retry";

export interface CloudHatRowModel {
  readonly kind: CloudHatRowKind;
  readonly label: string;
  readonly detail: string | null;
  readonly tone: CloudHatRowTone;
  readonly dismissible: boolean;
  readonly pendingOutboxCount: number;
  /** Strictly sanitized `http:`/`https:` captive-portal URL (never `javascript:`, `data:`, userinfo, or control chars). */
  readonly portalUrl: string | null;
  /** Safe hostname parsed from `portalUrl`, or `null`. */
  readonly portalHost: string | null;
  /** Explicit non-logout cue (`false` for all transient network & captive-portal states). */
  readonly loggedOut: boolean;
  readonly actionKind: CloudHatRowActionKind | null;
  readonly actionLabel: string | null;
}

export interface SanitizedCloudPortalLink {
  readonly url: string;
  readonly host: string;
}

export interface DeriveCloudHatRowOptions {
  /** Timestamp (ms) when a Cloud wake began, or `null`/`undefined` when not waking. */
  readonly wakeStartedAtMs?: number | null;
  /** Current timestamp (ms) used to evaluate slow-wake threshold and dwell. */
  readonly nowMs?: number;
  /**
   * Timestamp (ms) when the waking row first became visible (optional).
   * When set, enforces `CLOUD_WAKE_MIN_DWELL_MS` after the wake finishes so the row never flashes.
   */
  readonly wakeShownSinceMs?: number | null;
  /** Override slow-wake delay threshold (defaults to `CLOUD_WAKE_SHOW_DELAY_MS = 500`). */
  readonly wakeShowDelayMs?: number;
  /** Override minimum visible dwell once shown (defaults to `CLOUD_WAKE_MIN_DWELL_MS = 350`). */
  readonly wakeMinDwellMs?: number;
}

export interface UseCloudHatRowOptions {
  /** Timestamp (ms) when the current Cloud wake began, or `null`/`undefined` when not waking. */
  readonly wakeStartedAtMs?: number | null;
  /** Optional clock override (defaults to `Date.now`). */
  readonly now?: () => number;
  /** Override slow-wake delay threshold (defaults to `CLOUD_WAKE_SHOW_DELAY_MS = 500`). */
  readonly wakeShowDelayMs?: number;
  /** Override minimum visible dwell once shown (defaults to `CLOUD_WAKE_MIN_DWELL_MS = 350`). */
  readonly wakeMinDwellMs?: number;
}

/**
 * Strictly validates an untrusted captive-portal URL for safe rendering in `<a href>`:
 * - Only absolute `http:` or `https:` schemes (rejects `javascript:`, `data:`, `vbscript:`, `file:`, relative paths).
 * - Rejects ASCII control characters (`\x00-\x1f`, `\x7f`), embedded whitespace, and URLs over 2048 chars.
 * - Rejects embedded credentials / userinfo (`user:pass@host` or `user@host`).
 */
export function sanitizeCloudPortalUrl(rawUrl: string | null | undefined): SanitizedCloudPortalLink | null {
  if (typeof rawUrl !== "string") return null;
  if (hasControlChar(rawUrl)) return null;
  const trimmed = rawUrl.replace(/^ +| +$/g, "");
  if (trimmed.length === 0 || trimmed.length > MAX_PORTAL_URL_LENGTH) return null;
  if (WHITESPACE_RE.test(trimmed)) return null;

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }

  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
  if (parsed.username.length > 0 || parsed.password.length > 0) return null;
  if (hasAuthorityAtSign(trimmed)) return null;

  const host = parsed.hostname;
  if (!host || hasControlChar(host) || WHITESPACE_RE.test(host) || host.includes("@")) return null;

  const serialized = parsed.toString();
  if (serialized.length > MAX_PORTAL_URL_LENGTH || hasControlChar(serialized)) return null;

  return { url: serialized, host };
}

function hasAuthorityAtSign(url: string): boolean {
  const schemeEnd = url.indexOf("://");
  if (schemeEnd === -1) return true;
  const rest = url.slice(schemeEnd + 3);
  const slashIdx = rest.search(/[/?#]/);
  const authority = slashIdx === -1 ? rest : rest.slice(0, slashIdx);
  return authority.includes("@");
}

function normalizeCount(value: number | null | undefined): number {
  if (typeof value !== "number" || !Number.isFinite(value) || value <= 0) return 0;
  return Math.floor(value);
}

function normalizeDuration(value: number | undefined, fallback: number): number {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) return fallback;
  return value;
}

function formatMessageCount(count: number): string {
  return count === 1 ? "1 message" : `${count} messages`;
}

function formatQueuedSendingLabel(count: number): string {
  return count === 1 ? "Sending 1 queued message…" : `Sending ${count} queued messages…`;
}

/**
 * Evaluates whether the slow-wake indicator should currently be visible, applying both the
 * `CLOUD_WAKE_SHOW_DELAY_MS` (500 ms) show delay and `CLOUD_WAKE_MIN_DWELL_MS` (350 ms) dwell.
 */
export function isCloudWakeVisible(options?: DeriveCloudHatRowOptions): boolean {
  if (!options) return false;
  const showDelayMs = normalizeDuration(options.wakeShowDelayMs, CLOUD_WAKE_SHOW_DELAY_MS);
  const minDwellMs = normalizeDuration(options.wakeMinDwellMs, CLOUD_WAKE_MIN_DWELL_MS);
  const nowMs = options.nowMs;
  if (typeof nowMs !== "number" || !Number.isFinite(nowMs)) return false;

  const startedAt = options.wakeStartedAtMs;
  if (typeof startedAt === "number" && Number.isFinite(startedAt)) {
    if (nowMs - startedAt >= showDelayMs) return true;
  }

  const shownSince = options.wakeShownSinceMs;
  if (typeof shownSince === "number" && Number.isFinite(shownSince)) {
    if (nowMs >= shownSince && nowMs - shownSince < minDwellMs) return true;
  }

  return false;
}

/**
 * Stateful slow-wake hysteresis model (mirroring `TurnPresence` in `turnPresence.ts`):
 * - Stays `shown = false` for fast UFFD wakes under `showDelayMs` (500 ms).
 * - Transitions to `shown = true` once a wake lasts >= `showDelayMs`.
 * - Once shown, holds for at least `minDwellMs` (350 ms) even if the wake completes immediately.
 * - Reports `nextWake()` so callers schedule at most one timer and zero timers at rest.
 */
export class CloudWakeHysteresis {
  private wakingNow: boolean;
  private wakingSince: number | undefined;
  private shownNow = false;
  private shownSince: number | undefined;
  private readonly showDelayMs: number;
  private readonly minDwellMs: number;

  constructor(waking: boolean, at: number, options?: { readonly showDelayMs?: number; readonly minDwellMs?: number }) {
    this.showDelayMs = normalizeDuration(options?.showDelayMs, CLOUD_WAKE_SHOW_DELAY_MS);
    this.minDwellMs = normalizeDuration(options?.minDwellMs, CLOUD_WAKE_MIN_DWELL_MS);
    this.wakingNow = waking;
    this.wakingSince = waking ? at : undefined;
    this.advance(at);
  }

  get waking(): boolean {
    return this.wakingNow;
  }

  get shown(): boolean {
    return this.shownNow;
  }

  get shownAt(): number | undefined {
    return this.shownSince;
  }

  /** Updates waking state at timestamp `at` (ms). */
  set(waking: boolean, at: number): void {
    this.advance(at);
    if (waking !== this.wakingNow) {
      this.wakingNow = waking;
      this.wakingSince = waking ? at : undefined;
    }
    this.advance(at);
  }

  /** Advances hysteresis to timestamp `at` (ms), applying any transition due at or before `at`. */
  advance(at: number): void {
    const due = this.due();
    if (due !== undefined && at >= due) {
      if (this.wakingNow) {
        this.shownNow = true;
        this.shownSince = due;
      } else {
        this.shownNow = false;
        this.shownSince = undefined;
      }
    }
  }

  /** Timestamp (ms) of the next state change with no new input, or `undefined` when at rest. */
  nextWake(): number | undefined {
    return this.due();
  }

  private due(): number | undefined {
    if (!this.shownNow && this.wakingNow && this.wakingSince !== undefined) {
      return this.wakingSince + this.showDelayMs;
    }
    if (this.shownNow && !this.wakingNow && this.shownSince !== undefined) {
      return this.shownSince + this.minDwellMs;
    }
    return undefined;
  }
}

/**
 * Derives the single prioritized Cloud v3 composer-hat row (`null` when healthy).
 *
 * Priority order:
 *  1. `session_superseded` (fencing epoch conflict — actionable Reattach)
 *  2. `captive_portal` (Wi-Fi sign-in wall — sanitized link, Retry, explicit non-logout cue)
 *  3. `offline` (offline + queued prompt pluralization)
 *  4. `waking` (only when wake elapsed >= 500 ms or within 350 ms minimum visible dwell)
 *  5. `reconnecting` (reconnecting + queued prompt count if any)
 *  6. `sse_fallback` (quiet subtle "HTTPS fallback" indicator)
 *  7. `outbox_flushing` (flushing queued messages over healthy link)
 *  8. `null` (healthy WSS with 0 queued messages and no slow wake)
 */
export function deriveCloudHatRow(
  snapshot: CloudV3WebviewSnapshot | null | undefined,
  options?: DeriveCloudHatRowOptions,
): CloudHatRowModel | null {
  const wakeVisible = isCloudWakeVisible(options);

  if (!snapshot) {
    return wakeVisible ? buildWakingRow(0) : null;
  }

  const pendingCount = Math.max(
    normalizeCount(snapshot.pendingOutboxCount),
    normalizeCount(snapshot.outboxBanner?.count),
    normalizeCount(snapshot.statusBanner?.pendingOutboxCount),
  );

  // 1. Session superseded (fencing epoch conflict)
  if (snapshot.fencingEpochStale || snapshot.statusBanner?.kind === "session_superseded") {
    return {
      kind: "session_superseded",
      label: "Session updated on another device",
      detail: "Reattach to resume with the latest session state.",
      tone: "error",
      dismissible: false,
      pendingOutboxCount: pendingCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      actionKind: "reload",
      actionLabel: "Reattach",
    };
  }

  // 2. Captive portal (hotel / airport / corporate Wi-Fi sign-in wall)
  if (
    snapshot.captivePortalBanner !== null ||
    snapshot.transportMode === "captive_portal" ||
    snapshot.statusBanner?.kind === "captive_portal"
  ) {
    const rawPortalUrl = snapshot.captivePortalBanner?.portalUrl ?? snapshot.statusBanner?.portalUrl ?? null;
    const sanitized = sanitizeCloudPortalUrl(rawPortalUrl);
    const detail =
      pendingCount > 0
        ? `Still signed in · ${formatMessageCount(pendingCount)} queued — will send after sign-in`
        : "Still signed in — your session will resume after sign-in.";
    return {
      kind: "captive_portal",
      label: "Waiting for Wi-Fi sign-in…",
      detail,
      tone: "warning",
      dismissible: false,
      pendingOutboxCount: pendingCount,
      portalUrl: sanitized?.url ?? null,
      portalHost: sanitized?.host ?? null,
      loggedOut: false,
      actionKind: "retry",
      actionLabel: "Retry",
    };
  }

  // 3. Offline
  if (snapshot.transportMode === "offline" || snapshot.isOnline === false) {
    const detail =
      pendingCount > 0
        ? `${formatMessageCount(pendingCount)} queued — will send automatically when back online`
        : "Will reconnect automatically when back online";
    return {
      kind: "offline",
      label: "Offline",
      detail,
      tone: "warning",
      dismissible: false,
      pendingOutboxCount: pendingCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      actionKind: "retry",
      actionLabel: "Retry",
    };
  }

  // 4. Slow Cloud wake (>= 500 ms threshold or 350 ms minimum visible dwell)
  if (wakeVisible) {
    return buildWakingRow(pendingCount);
  }

  // 5. Reconnecting
  if (snapshot.transportMode === "reconnecting") {
    return {
      kind: "reconnecting",
      label: "Reconnecting to Cloud…",
      detail: pendingCount > 0 ? `${formatMessageCount(pendingCount)} queued` : null,
      tone: "neutral",
      dismissible: false,
      pendingOutboxCount: pendingCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      actionKind: "retry",
      actionLabel: "Retry",
    };
  }

  // 6. Corporate-proxy HTTPS/SSE fallback (quiet, non-alarming)
  if (snapshot.transportMode === "sse_fallback") {
    return {
      kind: "sse_fallback",
      label: "HTTPS fallback",
      detail: pendingCount > 0 ? formatQueuedSendingLabel(pendingCount) : null,
      tone: "subtle",
      dismissible: false,
      pendingOutboxCount: pendingCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      actionKind: null,
      actionLabel: null,
    };
  }

  // 7. Outbox flushing over healthy WSS
  if (pendingCount > 0) {
    return {
      kind: "outbox_flushing",
      label: formatQueuedSendingLabel(pendingCount),
      detail: null,
      tone: "neutral",
      dismissible: false,
      pendingOutboxCount: pendingCount,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      actionKind: null,
      actionLabel: null,
    };
  }

  // 8. Healthy on WSS with 0 queued messages and no slow wake
  return null;
}

function buildWakingRow(pendingOutboxCount: number): CloudHatRowModel {
  return {
    kind: "waking",
    label: "Waking Cloud…",
    detail: pendingOutboxCount > 0 ? `${formatMessageCount(pendingOutboxCount)} queued` : null,
    tone: "neutral",
    dismissible: false,
    pendingOutboxCount,
    portalUrl: null,
    portalHost: null,
    loggedOut: false,
    actionKind: null,
    actionLabel: null,
  };
}

/** Structural equality helper so React never re-renders on identical derived hat rows. */
export function sameCloudHatRow(
  a: CloudHatRowModel | null | undefined,
  b: CloudHatRowModel | null | undefined,
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.kind === b.kind &&
    a.label === b.label &&
    a.detail === b.detail &&
    a.tone === b.tone &&
    a.dismissible === b.dismissible &&
    a.pendingOutboxCount === b.pendingOutboxCount &&
    a.portalUrl === b.portalUrl &&
    a.portalHost === b.portalHost &&
    a.loggedOut === b.loggedOut &&
    a.actionKind === b.actionKind &&
    a.actionLabel === b.actionLabel
  );
}

const noopSubscribe = () => () => undefined;
const nullRowSnapshot = (): CloudHatRowModel | null => null;

// Per-adapter memoized projection so high-frequency streaming ticks (`lastSeenSeq`) never re-render
// React when the derived composer-hat row is unchanged (e.g. `null` on healthy WSS).
const transportRowGetters = new WeakMap<CloudV3WebviewSnapshotSource, () => CloudHatRowModel | null>();

function getCachedTransportRowSnapshot(source: CloudV3WebviewSnapshotSource): () => CloudHatRowModel | null {
  const existing = transportRowGetters.get(source);
  if (existing) return existing;
  let lastRaw: CloudV3WebviewSnapshot | null | undefined;
  let lastRow: CloudHatRowModel | null = null;
  const getter = (): CloudHatRowModel | null => {
    const raw = source.getSnapshot();
    if (raw === lastRaw) return lastRow;
    lastRaw = raw;
    const next = deriveCloudHatRow(raw);
    if (!sameCloudHatRow(lastRow, next)) {
      lastRow = next;
    }
    return lastRow;
  };
  transportRowGetters.set(source, getter);
  return getter;
}

const HIGHER_THAN_WAKE: ReadonlySet<CloudHatRowKind> = new Set(["session_superseded", "captive_portal", "offline"]);

/**
 * React hook subscribing to a `CloudV3WebviewAdapter` (`useSyncExternalStore`) and applying
 * slow-wake hysteresis (`500 ms` show delay + `350 ms` minimum visible dwell) with zero timers
 * at rest and referential stability across unchanged snapshots.
 */
export function useCloudHatRow(
  source: CloudV3WebviewSnapshotSource | null | undefined,
  options?: UseCloudHatRowOptions,
): CloudHatRowModel | null {
  const getTransportRow = source ? getCachedTransportRowSnapshot(source) : nullRowSnapshot;
  const transportRow = useSyncExternalStore(
    source ? source.subscribe : noopSubscribe,
    getTransportRow,
    nullRowSnapshot,
  );

  const wakeStartedAtMs = options?.wakeStartedAtMs ?? null;
  const showDelayMs = normalizeDuration(options?.wakeShowDelayMs, CLOUD_WAKE_SHOW_DELAY_MS);
  const minDwellMs = normalizeDuration(options?.wakeMinDwellMs, CLOUD_WAKE_MIN_DWELL_MS);
  const clock = options?.now ?? Date.now;

  // Holds the timestamp when the slow-wake row became visible (or `null` when hidden).
  const [wakeShownSinceMs, setWakeShownSinceMs] = useState<number | null>(() => {
    if (wakeStartedAtMs === null) return null;
    const nowMs = clock();
    return nowMs - wakeStartedAtMs >= showDelayMs ? wakeStartedAtMs + showDelayMs : null;
  });

  useEffect(() => {
    let active = true;
    let timer: ReturnType<typeof setTimeout> | undefined;

    const clearTimer = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };

    const evaluate = () => {
      if (!active) return;
      clearTimer();
      const nowMs = clock();

      if (wakeStartedAtMs !== null) {
        const showAt = wakeStartedAtMs + showDelayMs;
        if (nowMs >= showAt) {
          setWakeShownSinceMs((prev) => (prev === null ? showAt : prev));
          return;
        }
        if (!isPageHidden()) {
          // timeout: slow-wake threshold timer (500 ms); hibernates while page is hidden.
          timer = setTimeout(evaluate, Math.max(0, showAt - nowMs));
        }
        return;
      }

      if (wakeShownSinceMs !== null) {
        const hideAt = wakeShownSinceMs + minDwellMs;
        if (nowMs >= hideAt) {
          setWakeShownSinceMs(null);
          return;
        }
        if (!isPageHidden()) {
          // timeout: slow-wake minimum dwell timer (350 ms); hibernates while page is hidden.
          timer = setTimeout(evaluate, Math.max(0, hideAt - nowMs));
        }
      }
    };

    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!active) return;
      if (hidden) clearTimer();
      else evaluate();
    });

    evaluate();
    return () => {
      active = false;
      clearTimer();
      stopVisibility();
    };
  }, [wakeStartedAtMs, wakeShownSinceMs, showDelayMs, minDwellMs, clock]);

  const wakeVisible = wakeShownSinceMs !== null;
  const wakingPendingCount = transportRow?.pendingOutboxCount ?? 0;

  // Referentially stable waking row when slow-wake is active and no higher-priority state wins.
  const wakingRow = useMemo(
    () => (wakeVisible ? buildWakingRow(wakingPendingCount) : null),
    [wakeVisible, wakingPendingCount],
  );

  if (transportRow && HIGHER_THAN_WAKE.has(transportRow.kind)) {
    return transportRow;
  }
  if (wakingRow) {
    return wakingRow;
  }
  return transportRow;
}
