"use client";

import { useStackApp } from "@hexclave/next";
import { useEffect, useMemo, useState } from "react";
import { useTranslations } from "next-intl";
import { DashboardSectionSkeleton } from "../../components/dashboard-skeleton";
import { EmptyState, SectionError } from "../../components/page-states";
import {
  DEFAULT_MOBILE_API_ORIGIN,
  fetchConnectivitySnapshot,
  type ConnectivityBucket,
  type ConnectivityEventItem,
  type ConnectivityMacHealth,
  type ConnectivitySnapshot,
  type ConnectivityWindow,
} from "./connectivity-api";

const WINDOWS: readonly ConnectivityWindow[] = ["1h", "24h", "7d", "14d"];

type EventFilter = "all" | "drops" | "dials" | "roams" | "signaling";

function matchesFilter(event: ConnectivityEventItem, filter: EventFilter): boolean {
  if (filter === "all") return true;
  if (filter === "drops") {
    return (
      event.kind === "link_drop" ||
      event.kind === "short_lived_drop" ||
      event.kind === "probe_timeout" ||
      event.kind === "mac_silent_closed"
    );
  }
  if (filter === "dials") return event.kind === "dial_ok" || event.kind === "dial_fail";
  if (filter === "roams") return event.kind === "roam" || event.kind === "standby_promote";
  return (
    event.kind === "signaling_drop" ||
    event.kind === "mac_connect" ||
    event.kind === "mac_replace" ||
    event.kind === "mac_disconnect" ||
    event.kind === "signal_offline" ||
    event.kind === "relay_session_ended" ||
    event.kind === "acpmux_recover"
  );
}

function formatMs(value: number | null): string {
  return value === null ? "—" : `${Math.round(value)} ms`;
}

function formatPct(value: number | null): string {
  return value === null ? "—" : `${(value * 100).toFixed(1)}%`;
}

function formatLoss(value: number | null): string {
  return value === null ? "—" : `${value.toFixed(2)}%`;
}

function formatTimestamp(ms: number): string {
  const date = new Date(ms);
  return date.toLocaleString(undefined, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

function formatBucketTime(ms: number, window: ConnectivityWindow): string {
  const date = new Date(ms);
  if (window === "1h" || window === "24h") {
    return date.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
  }
  return date.toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

function pathLabel(path: string | null): string {
  switch (path) {
    case "direct":
      return "Direct";
    case "turn":
      return "TURN";
    case "turn_tls":
    case "turnTLS":
      return "TURN TLS";
    case "https_relay":
    case "httpsRelay":
      return "HTTPS Relay";
    case "no_path":
    case "noPath":
      return "No Path";
    default:
      return path ?? "—";
  }
}

export function ConnectivityPage({
  userId,
  apiOrigin = DEFAULT_MOBILE_API_ORIGIN,
}: {
  readonly userId: string;
  readonly apiOrigin?: string;
}) {
  const t = useTranslations("dashboard.connectivity");
  const stack = useStackApp();
  const [windowKey, setWindowKey] = useState<ConnectivityWindow>("24h");
  const [selectedMac, setSelectedMac] = useState<string>("");
  const [eventFilter, setEventFilter] = useState<EventFilter>("all");
  const [snapshot, setSnapshot] = useState<ConnectivitySnapshot | null>(null);
  const [loadedKey, setLoadedKey] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [refreshNonce, setRefreshNonce] = useState(0);

  const requestKey = `${userId}:${apiOrigin}:${windowKey}:${selectedMac}:${refreshNonce}`;
  const loading = loadedKey !== requestKey;

  useEffect(() => {
    const controller = new AbortController();
    const key = requestKey;
    void stack
      .getAuthJson()
      .then((auth) => {
        const token = auth.accessToken;
        if (!token) throw new Error("missing token");
        return fetchConnectivitySnapshot({
          origin: apiOrigin,
          token,
          window: windowKey,
          macDeviceId: selectedMac || null,
          signal: controller.signal,
        });
      })
      .then((next) => {
        if (controller.signal.aborted) return;
        setSnapshot(next);
        setError(null);
        setLoadedKey(key);
      })
      .catch((err) => {
        if (controller.signal.aborted) return;
        setError(err instanceof Error ? err.message : t("unavailable"));
        setLoadedKey(key);
      });
    return () => controller.abort();
  }, [apiOrigin, requestKey, selectedMac, stack, t, windowKey]);

  const macNames = useMemo(() => {
    const map = new Map<string, string>();
    for (const mac of snapshot?.summary.macs ?? []) {
      map.set(mac.deviceId, mac.name);
    }
    return map;
  }, [snapshot]);

  const filteredEvents = useMemo(
    () => (snapshot?.events ?? []).filter((e) => matchesFilter(e, eventFilter)),
    [eventFilter, snapshot],
  );

  const hasAnyData = Boolean(
    snapshot &&
      (snapshot.summary.totals.samples > 0 ||
        snapshot.events.length > 0 ||
        snapshot.summary.macs.length > 0),
  );

  return (
    <div className="mx-auto w-full max-w-5xl px-3 py-4" data-testid="connectivity-dashboard">
      <div className="mb-4 flex flex-wrap items-start justify-between gap-3 border-b border-border pb-3">
        <div>
          <h1 className="text-sm font-medium">{t("title")}</h1>
          <p className="mt-1 max-w-2xl text-muted">{t("description")}</p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <div className="inline-flex border border-border" role="group" aria-label={t("windowLabel")}>
            {WINDOWS.map((w) => (
              <button
                key={w}
                type="button"
                onClick={() => setWindowKey(w)}
                aria-pressed={windowKey === w}
                className={`px-2 py-1 text-xs ${
                  windowKey === w
                    ? "bg-code-bg font-medium text-foreground"
                    : "text-muted hover:text-foreground"
                }`}
              >
                {w}
              </button>
            ))}
          </div>
          {snapshot && snapshot.summary.macs.length > 0 ? (
            <select
              aria-label={t("macFilterLabel")}
              value={selectedMac}
              onChange={(event) => setSelectedMac(event.target.value)}
              className="border border-border bg-background px-2 py-1 text-xs text-foreground"
            >
              <option value="">{t("allMacs")}</option>
              {snapshot.summary.macs.map((mac) => (
                <option key={mac.deviceId} value={mac.deviceId}>
                  {mac.name}
                </option>
              ))}
            </select>
          ) : null}
          <button
            type="button"
            onClick={() => setRefreshNonce((n) => n + 1)}
            disabled={loading}
            className="border border-border px-2.5 py-1 text-xs hover:bg-code-bg disabled:opacity-50"
          >
            {loading ? t("refreshing") : t("refresh")}
          </button>
        </div>
      </div>

      {error ? (
        <SectionError
          error={null}
          section={t("title")}
          reason={t("unavailable")}
          onRetry={() => setRefreshNonce((n) => n + 1)}
        />
      ) : null}

      {loading && !snapshot ? (
        <div role="status" aria-label={t("loading")}>
          <DashboardSectionSkeleton variant="panel" />
        </div>
      ) : null}

      {snapshot && !hasAnyData ? (
        <EmptyState title={t("emptyTitle")} body={t("emptyDescription")} />
      ) : null}

      {snapshot && hasAnyData ? (
        <div className="space-y-6">
          <KpiGrid snapshot={snapshot} />

          <div className="grid gap-4 md:grid-cols-2">
            <RttChart buckets={snapshot.series.buckets} windowKey={windowKey} />
            <PathMixChart buckets={snapshot.series.buckets} pathMix={snapshot.summary.totals.pathMix} windowKey={windowKey} />
          </div>

          <DropsTimelineChart buckets={snapshot.series.buckets} windowKey={windowKey} />

          <MacHealthTable macs={snapshot.summary.macs} />

          <section className="border-t border-border pt-4">
            <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
              <h2 className="text-xs font-semibold uppercase tracking-wide text-muted">
                {t("eventsTitle")}
              </h2>
              <div className="inline-flex border border-border">
                {(["all", "drops", "dials", "roams", "signaling"] as const).map((key) => (
                  <button
                    key={key}
                    type="button"
                    onClick={() => setEventFilter(key)}
                    aria-pressed={eventFilter === key}
                    className={`px-2 py-1 text-xs capitalize ${
                      eventFilter === key
                        ? "bg-code-bg font-medium text-foreground"
                        : "text-muted hover:text-foreground"
                    }`}
                  >
                    {key}
                  </button>
                ))}
              </div>
            </div>
            {filteredEvents.length === 0 ? (
              <p className="py-4 text-xs text-muted">{t("noEvents")}</p>
            ) : (
              <div className="overflow-x-auto border border-border">
                <table className="w-full text-left text-xs">
                  <thead className="border-b border-border bg-code-bg text-muted">
                    <tr>
                      <th className="px-2.5 py-1.5 font-medium">Time</th>
                      <th className="px-2.5 py-1.5 font-medium">Source</th>
                      <th className="px-2.5 py-1.5 font-medium">Event</th>
                      <th className="px-2.5 py-1.5 font-medium">Mac</th>
                      <th className="px-2.5 py-1.5 font-medium">Path</th>
                      <th className="px-2.5 py-1.5 font-medium">Timing</th>
                      <th className="px-2.5 py-1.5 font-medium">Detail</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-border font-mono">
                    {filteredEvents.map((ev) => (
                      <tr key={ev.id}>
                        <td className="whitespace-nowrap px-2.5 py-1.5 text-muted">
                          {formatTimestamp(ev.ts)}
                        </td>
                        <td className="whitespace-nowrap px-2.5 py-1.5">{ev.source}</td>
                        <td className="whitespace-nowrap px-2.5 py-1.5">
                          <EventBadge kind={ev.kind} />
                        </td>
                        <td className="whitespace-nowrap px-2.5 py-1.5">
                          {ev.macDeviceId
                            ? macNames.get(ev.macDeviceId) ?? `…${ev.macDeviceId.slice(-6)}`
                            : "—"}
                        </td>
                        <td className="whitespace-nowrap px-2.5 py-1.5">
                          {[ev.transport, ev.path ? pathLabel(ev.path) : null]
                            .filter(Boolean)
                            .join(" · ") || "—"}
                        </td>
                        <td className="whitespace-nowrap px-2.5 py-1.5">
                          {ev.setupMs !== null
                            ? `${ev.setupMs} ms setup`
                            : ev.rttMs !== null
                              ? `${ev.rttMs} ms rtt`
                              : ev.durationMs !== null
                                ? `${ev.durationMs} ms`
                                : "—"}
                        </td>
                        <td className="max-w-xs truncate px-2.5 py-1.5 text-muted">
                          {[ev.reasonCode, ev.detail].filter(Boolean).join(" · ") || "—"}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>
        </div>
      ) : null}
    </div>
  );
}

function KpiGrid({ snapshot }: { readonly snapshot: ConnectivitySnapshot }) {
  const { totals } = snapshot.summary;
  const cards: Array<{ label: string; value: string; sub: string }> = [
    {
      label: "Connect success",
      value: formatPct(totals.connectSuccessRate),
      sub: `${totals.dialOk} ok · ${totals.dialFail} failed`,
    },
    {
      label: "Short-lived drops",
      value: String(totals.shortLivedDrops),
      sub: `${totals.linkDrops} total drops · ${totals.probeTimeouts} probe timeouts`,
    },
    {
      label: "Setup p50 / p95",
      value: `${formatMs(totals.setupP50Ms)} / ${formatMs(totals.setupP95Ms)}`,
      sub: `${totals.samples} telemetry samples`,
    },
    {
      label: "Tunnel RTT p50 / p95",
      value: `${formatMs(totals.rttP50Ms)} / ${formatMs(totals.rttP95Ms)}`,
      sub: `Avg loss ${formatLoss(totals.avgLossPct)}`,
    },
    {
      label: "Signaling stability",
      value: String(totals.signalingDrops + totals.silentReaps),
      sub: `${totals.signalingDrops} drops · ${totals.silentReaps} silent reaps · ${totals.macReplaces} replaces`,
    },
    {
      label: "Mobility & recovery",
      value: String(totals.roams + totals.standbyPromotes + totals.acpmuxRecovers),
      sub: `${totals.roams} roams · ${totals.standbyPromotes} standby · ${totals.pathSwitches} path switches`,
    },
  ];
  return (
    <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-3" data-testid="connectivity-kpi-grid">
      {cards.map((card) => (
        <div key={card.label} className="border border-border p-3">
          <div className="text-[11px] font-medium uppercase tracking-wide text-muted">
            {card.label}
          </div>
          <div className="mt-1 font-mono text-lg font-semibold text-foreground">{card.value}</div>
          <div className="mt-1 text-xs text-muted">{card.sub}</div>
        </div>
      ))}
    </div>
  );
}

function RttChart({
  buckets,
  windowKey,
}: {
  readonly buckets: readonly ConnectivityBucket[];
  readonly windowKey: ConnectivityWindow;
}) {
  const points = buckets.filter((b) => b.rttP50Ms !== null || b.rttP95Ms !== null);
  const maxRtt = Math.max(50, ...points.flatMap((b) => [b.rttP50Ms ?? 0, b.rttP95Ms ?? 0]));
  const width = 440;
  const height = 140;
  const padX = 32;
  const padY = 14;
  const plotW = width - padX * 2;
  const plotH = height - padY * 2;

  const polyline = (get: (b: ConnectivityBucket) => number | null): string => {
    if (points.length === 0) return "";
    return points
      .map((b, i) => {
        const val = get(b);
        if (val === null) return null;
        const x = padX + (points.length === 1 ? plotW / 2 : (i / (points.length - 1)) * plotW);
        const y = padY + plotH - Math.min(1, val / maxRtt) * plotH;
        return `${x.toFixed(1)},${y.toFixed(1)}`;
      })
      .filter((p): p is string => p !== null)
      .join(" ");
  };

  return (
    <section className="border border-border p-3">
      <div className="mb-2 flex items-center justify-between text-xs">
        <span className="font-medium">Tunnel RTT (ms)</span>
        <span className="font-mono text-muted">p50 solid · p95 dashed</span>
      </div>
      {points.length === 0 ? (
        <p className="py-10 text-center text-xs text-muted">No RTT samples in this window.</p>
      ) : (
        <svg viewBox={`0 0 ${width} ${height}`} className="h-36 w-full" role="img" aria-label="Tunnel RTT over time">
          <line x1={padX} y1={padY} x2={padX} y2={padY + plotH} stroke="currentColor" strokeOpacity={0.2} />
          <line x1={padX} y1={padY + plotH} x2={padX + plotW} y2={padY + plotH} stroke="currentColor" strokeOpacity={0.2} />
          <text x={4} y={padY + 4} fontSize={9} fill="currentColor" opacity={0.6}>
            {Math.round(maxRtt)}
          </text>
          <text x={4} y={padY + plotH} fontSize={9} fill="currentColor" opacity={0.6}>
            0
          </text>
          <polyline
            fill="none"
            stroke="#f59e0b"
            strokeWidth={1.5}
            strokeDasharray="4 3"
            points={polyline((b) => b.rttP95Ms)}
          />
          <polyline fill="none" stroke="#10b981" strokeWidth={2} points={polyline((b) => b.rttP50Ms)} />
          <text x={padX} y={height - 2} fontSize={9} fill="currentColor" opacity={0.6}>
            {formatBucketTime(points[0]!.ts, windowKey)}
          </text>
          <text x={padX + plotW} y={height - 2} textAnchor="end" fontSize={9} fill="currentColor" opacity={0.6}>
            {formatBucketTime(points[points.length - 1]!.ts, windowKey)}
          </text>
        </svg>
      )}
    </section>
  );
}

function PathMixChart({
  buckets,
  pathMix,
  windowKey,
}: {
  readonly buckets: readonly ConnectivityBucket[];
  readonly pathMix: Readonly<Record<string, number>>;
  readonly windowKey: ConnectivityWindow;
}) {
  const active = buckets.filter((b) => b.direct + b.turn + b.turnTls + b.httpsRelay + b.noPath > 0);
  const total = Object.values(pathMix).reduce((a, b) => a + b, 0);
  const segments = [
    { key: "direct", label: "Direct", color: "#10b981", count: pathMix.direct ?? 0 },
    { key: "turn", label: "TURN", color: "#3b82f6", count: pathMix.turn ?? 0 },
    { key: "turn_tls", label: "TURN TLS", color: "#8b5cf6", count: pathMix.turn_tls ?? 0 },
    { key: "https_relay", label: "HTTPS Relay", color: "#f59e0b", count: pathMix.https_relay ?? 0 },
    { key: "no_path", label: "No Path", color: "#ef4444", count: pathMix.no_path ?? 0 },
  ];
  const width = 440;
  const height = 120;
  const maxBar = Math.max(1, ...active.map((b) => b.direct + b.turn + b.turnTls + b.httpsRelay + b.noPath));
  const barW = active.length > 0 ? Math.max(4, Math.floor((width - 16) / active.length) - 2) : 8;

  return (
    <section className="border border-border p-3">
      <div className="mb-2 flex flex-wrap items-center justify-between gap-2 text-xs">
        <span className="font-medium">Path Mix</span>
        <div className="flex flex-wrap gap-2 font-mono text-[11px] text-muted">
          {segments
            .filter((s) => s.count > 0)
            .map((s) => (
              <span key={s.key} className="inline-flex items-center gap-1">
                <span className="inline-block size-2 rounded-full" style={{ backgroundColor: s.color }} />
                {s.label} {total > 0 ? `${Math.round((s.count / total) * 100)}%` : "0%"}
              </span>
            ))}
        </div>
      </div>
      {active.length === 0 ? (
        <p className="py-10 text-center text-xs text-muted">No path telemetry in this window.</p>
      ) : (
        <svg viewBox={`0 0 ${width} ${height}`} className="h-32 w-full" role="img" aria-label="Path mix over time">
          {active.map((b, i) => {
            const x = 8 + i * (barW + 2);
            const parts = [
              { count: b.direct, color: "#10b981" },
              { count: b.turn, color: "#3b82f6" },
              { count: b.turnTls, color: "#8b5cf6" },
              { count: b.httpsRelay, color: "#f59e0b" },
              { count: b.noPath, color: "#ef4444" },
            ];
            let cursorY = height - 16;
            return (
              <g key={b.ts}>
                {parts.map((part, idx) => {
                  if (part.count <= 0) return null;
                  const h = (part.count / maxBar) * (height - 24);
                  cursorY -= h;
                  return <rect key={idx} x={x} y={cursorY} width={barW} height={h} fill={part.color} />;
                })}
              </g>
            );
          })}
          <text x={8} y={height - 2} fontSize={9} fill="currentColor" opacity={0.6}>
            {formatBucketTime(active[0]!.ts, windowKey)}
          </text>
          <text x={width - 8} y={height - 2} textAnchor="end" fontSize={9} fill="currentColor" opacity={0.6}>
            {formatBucketTime(active[active.length - 1]!.ts, windowKey)}
          </text>
        </svg>
      )}
    </section>
  );
}

function DropsTimelineChart({
  buckets,
  windowKey,
}: {
  readonly buckets: readonly ConnectivityBucket[];
  readonly windowKey: ConnectivityWindow;
}) {
  const active = buckets.filter(
    (b) => b.drops + b.shortLivedDrops + b.roams + b.signalingDrops > 0,
  );
  const width = 900;
  const height = 100;
  const maxY = Math.max(
    1,
    ...active.map((b) => b.drops + b.shortLivedDrops + b.roams + b.signalingDrops),
  );
  const barW = active.length > 0 ? Math.max(6, Math.floor((width - 20) / active.length) - 2) : 10;

  return (
    <section className="border border-border p-3">
      <div className="mb-2 flex flex-wrap items-center justify-between gap-2 text-xs">
        <span className="font-medium">Drops, Short-lived Drops &amp; Roams</span>
        <div className="flex flex-wrap gap-3 font-mono text-[11px] text-muted">
          <span className="inline-flex items-center gap-1">
            <span className="inline-block size-2 rounded-full bg-red-500" />
            Short-lived
          </span>
          <span className="inline-flex items-center gap-1">
            <span className="inline-block size-2 rounded-full bg-amber-500" />
            Drops
          </span>
          <span className="inline-flex items-center gap-1">
            <span className="inline-block size-2 rounded-full bg-purple-500" />
            Signaling
          </span>
          <span className="inline-flex items-center gap-1">
            <span className="inline-block size-2 rounded-full bg-sky-500" />
            Roams
          </span>
        </div>
      </div>
      {active.length === 0 ? (
        <p className="py-6 text-center text-xs text-muted">Zero drops or roams recorded in this window.</p>
      ) : (
        <svg viewBox={`0 0 ${width} ${height}`} className="h-24 w-full" role="img" aria-label="Drops and roams over time">
          {active.map((b, i) => {
            const x = 10 + i * (barW + 2);
            const parts = [
              { count: b.shortLivedDrops, color: "#ef4444" },
              { count: b.drops, color: "#f59e0b" },
              { count: b.signalingDrops, color: "#a855f7" },
              { count: b.roams, color: "#0ea5e9" },
            ];
            let cursorY = height - 16;
            return (
              <g key={b.ts}>
                {parts.map((part, idx) => {
                  if (part.count <= 0) return null;
                  const h = (part.count / maxY) * (height - 24);
                  cursorY -= h;
                  return <rect key={idx} x={x} y={cursorY} width={barW} height={h} fill={part.color} />;
                })}
              </g>
            );
          })}
          <text x={10} y={height - 2} fontSize={9} fill="currentColor" opacity={0.6}>
            {formatBucketTime(active[0]!.ts, windowKey)}
          </text>
          <text x={width - 10} y={height - 2} textAnchor="end" fontSize={9} fill="currentColor" opacity={0.6}>
            {formatBucketTime(active[active.length - 1]!.ts, windowKey)}
          </text>
        </svg>
      )}
    </section>
  );
}

function MacHealthTable({ macs }: { readonly macs: readonly ConnectivityMacHealth[] }) {
  if (macs.length === 0) return null;
  return (
    <section className="border-t border-border pt-4">
      <h2 className="mb-3 text-xs font-semibold uppercase tracking-wide text-muted">Your Macs</h2>
      <div className="overflow-x-auto border border-border">
        <table className="w-full text-left text-xs">
          <thead className="border-b border-border bg-code-bg text-muted">
            <tr>
              <th className="px-2.5 py-1.5 font-medium">Mac</th>
              <th className="px-2.5 py-1.5 font-medium">Status</th>
              <th className="px-2.5 py-1.5 font-medium">RTT p50</th>
              <th className="px-2.5 py-1.5 font-medium">Last Path</th>
              <th className="px-2.5 py-1.5 font-medium">Drops</th>
              <th className="px-2.5 py-1.5 font-medium">Short-lived</th>
              <th className="px-2.5 py-1.5 font-medium">Samples</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-border font-mono">
            {macs.map((mac) => (
              <tr key={mac.deviceId}>
                <td className="px-2.5 py-1.5 font-sans font-medium">{mac.name}</td>
                <td className="px-2.5 py-1.5">
                  <span
                    className={`inline-flex items-center gap-1.5 ${
                      mac.online ? "text-emerald-600 dark:text-emerald-400" : "text-muted"
                    }`}
                  >
                    <span
                      className={`inline-block size-2 rounded-full ${
                        mac.online ? "bg-emerald-500" : "bg-neutral-400"
                      }`}
                    />
                    {mac.online ? "Online" : "Offline"}
                  </span>
                </td>
                <td className="px-2.5 py-1.5">{formatMs(mac.rttP50Ms)}</td>
                <td className="px-2.5 py-1.5">{pathLabel(mac.lastPath)}</td>
                <td className="px-2.5 py-1.5">{mac.drops}</td>
                <td className="px-2.5 py-1.5">{mac.shortLivedDrops}</td>
                <td className="px-2.5 py-1.5">{mac.samples}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}

function EventBadge({ kind }: { readonly kind: string }) {
  const tone =
    kind === "short_lived_drop" || kind === "dial_fail" || kind === "mac_silent_closed"
      ? "text-red-600 dark:text-red-400"
      : kind === "link_drop" || kind === "probe_timeout" || kind === "signaling_drop"
        ? "text-amber-600 dark:text-amber-400"
        : kind === "dial_ok" || kind === "standby_promote" || kind === "acpmux_recover"
          ? "text-emerald-600 dark:text-emerald-400"
          : "text-foreground";
  return <span className={tone}>{kind}</span>;
}
