"use client";

export type ConnectivityWindow = "1h" | "24h" | "7d" | "14d";

export type ConnectivityTotals = {
  readonly samples: number;
  readonly dialOk: number;
  readonly dialFail: number;
  readonly connectSuccessRate: number | null;
  readonly linkDrops: number;
  readonly shortLivedDrops: number;
  readonly roams: number;
  readonly probeTimeouts: number;
  readonly standbyPromotes: number;
  readonly signalingDrops: number;
  readonly silentReaps: number;
  readonly macReplaces: number;
  readonly acpmuxRecovers: number;
  readonly pathSwitches: number;
  readonly setupP50Ms: number | null;
  readonly setupP95Ms: number | null;
  readonly rttP50Ms: number | null;
  readonly rttP95Ms: number | null;
  readonly avgLossPct: number | null;
  readonly pathMix: Readonly<Record<string, number>>;
  readonly transportMix: Readonly<Record<string, number>>;
};

export type ConnectivityMacHealth = {
  readonly deviceId: string;
  readonly name: string;
  readonly online: boolean;
  readonly lastSeenAt: string | null;
  readonly samples: number;
  readonly drops: number;
  readonly shortLivedDrops: number;
  readonly rttP50Ms: number | null;
  readonly lastPath: string | null;
};

export type ConnectivitySummary = {
  readonly window: ConnectivityWindow;
  readonly fromMs: number;
  readonly toMs: number;
  readonly totals: ConnectivityTotals;
  readonly macs: readonly ConnectivityMacHealth[];
};

export type ConnectivityBucket = {
  readonly ts: number;
  readonly samples: number;
  readonly rttP50Ms: number | null;
  readonly rttP95Ms: number | null;
  readonly direct: number;
  readonly turn: number;
  readonly turnTls: number;
  readonly httpsRelay: number;
  readonly noPath: number;
  readonly drops: number;
  readonly shortLivedDrops: number;
  readonly roams: number;
  readonly signalingDrops: number;
  readonly dialOk: number;
  readonly dialFail: number;
  readonly pathSwitches: number;
};

export type ConnectivitySeries = {
  readonly window: ConnectivityWindow;
  readonly bucketMs: number;
  readonly fromMs: number;
  readonly toMs: number;
  readonly buckets: readonly ConnectivityBucket[];
};

export type ConnectivityEventItem = {
  readonly id: number;
  readonly ts: number;
  readonly source: string;
  readonly kind: string;
  readonly macDeviceId: string | null;
  readonly sessionId: string | null;
  readonly transport: string | null;
  readonly path: string | null;
  readonly setupMs: number | null;
  readonly rttMs: number | null;
  readonly durationMs: number | null;
  readonly reasonCode: string | null;
  readonly detail: string | null;
};

export type ConnectivitySnapshot = {
  readonly summary: ConnectivitySummary;
  readonly series: ConnectivitySeries;
  readonly events: readonly ConnectivityEventItem[];
};

export const DEFAULT_MOBILE_API_ORIGIN =
  process.env.NEXT_PUBLIC_MOBILE_API_ORIGIN ?? "https://mobile-api.cmux.dev";

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function num(value: unknown, fallback = 0): number {
  return typeof value === "number" && Number.isFinite(value) ? value : fallback;
}

function optNum(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

function str(value: unknown, fallback = ""): string {
  return typeof value === "string" ? value : fallback;
}

function optStr(value: unknown): string | null {
  return typeof value === "string" ? value : null;
}

function numMap(value: unknown): Record<string, number> {
  if (!isRecord(value)) return {};
  const out: Record<string, number> = {};
  for (const [k, v] of Object.entries(value)) {
    if (typeof v === "number" && Number.isFinite(v)) out[k] = v;
  }
  return out;
}

function parseWindow(value: unknown): ConnectivityWindow {
  return value === "1h" || value === "24h" || value === "7d" || value === "14d" ? value : "24h";
}

export function parseSummary(raw: unknown): ConnectivitySummary {
  if (!isRecord(raw) || !isRecord(raw.totals)) {
    throw new Error("invalid connectivity summary");
  }
  const t = raw.totals;
  const macsRaw = Array.isArray(raw.macs) ? raw.macs : [];
  const macs: ConnectivityMacHealth[] = [];
  for (const item of macsRaw) {
    if (!isRecord(item)) continue;
    macs.push({
      deviceId: str(item.deviceId),
      name: str(item.name, "Mac"),
      online: item.online === true,
      lastSeenAt: optStr(item.lastSeenAt),
      samples: num(item.samples),
      drops: num(item.drops),
      shortLivedDrops: num(item.shortLivedDrops),
      rttP50Ms: optNum(item.rttP50Ms),
      lastPath: optStr(item.lastPath),
    });
  }
  return {
    window: parseWindow(raw.window),
    fromMs: num(raw.fromMs),
    toMs: num(raw.toMs),
    totals: {
      samples: num(t.samples),
      dialOk: num(t.dialOk),
      dialFail: num(t.dialFail),
      connectSuccessRate: optNum(t.connectSuccessRate),
      linkDrops: num(t.linkDrops),
      shortLivedDrops: num(t.shortLivedDrops),
      roams: num(t.roams),
      probeTimeouts: num(t.probeTimeouts),
      standbyPromotes: num(t.standbyPromotes),
      signalingDrops: num(t.signalingDrops),
      silentReaps: num(t.silentReaps),
      macReplaces: num(t.macReplaces),
      acpmuxRecovers: num(t.acpmuxRecovers),
      pathSwitches: num(t.pathSwitches),
      setupP50Ms: optNum(t.setupP50Ms),
      setupP95Ms: optNum(t.setupP95Ms),
      rttP50Ms: optNum(t.rttP50Ms),
      rttP95Ms: optNum(t.rttP95Ms),
      avgLossPct: optNum(t.avgLossPct),
      pathMix: numMap(t.pathMix),
      transportMix: numMap(t.transportMix),
    },
    macs,
  };
}

export function parseSeries(raw: unknown): ConnectivitySeries {
  if (!isRecord(raw)) throw new Error("invalid connectivity series");
  const list = Array.isArray(raw.buckets) ? raw.buckets : [];
  const buckets: ConnectivityBucket[] = [];
  for (const item of list) {
    if (!isRecord(item)) continue;
    buckets.push({
      ts: num(item.ts),
      samples: num(item.samples),
      rttP50Ms: optNum(item.rttP50Ms),
      rttP95Ms: optNum(item.rttP95Ms),
      direct: num(item.direct),
      turn: num(item.turn),
      turnTls: num(item.turnTls),
      httpsRelay: num(item.httpsRelay),
      noPath: num(item.noPath),
      drops: num(item.drops),
      shortLivedDrops: num(item.shortLivedDrops),
      roams: num(item.roams),
      signalingDrops: num(item.signalingDrops),
      dialOk: num(item.dialOk),
      dialFail: num(item.dialFail),
      pathSwitches: num(item.pathSwitches),
    });
  }
  return {
    window: parseWindow(raw.window),
    bucketMs: num(raw.bucketMs),
    fromMs: num(raw.fromMs),
    toMs: num(raw.toMs),
    buckets,
  };
}

export function parseEvents(raw: unknown): ConnectivityEventItem[] {
  if (!isRecord(raw) || !Array.isArray(raw.events)) return [];
  const out: ConnectivityEventItem[] = [];
  for (const item of raw.events) {
    if (!isRecord(item)) continue;
    out.push({
      id: num(item.id),
      ts: num(item.ts),
      source: str(item.source),
      kind: str(item.kind),
      macDeviceId: optStr(item.macDeviceId),
      sessionId: optStr(item.sessionId),
      transport: optStr(item.transport),
      path: optStr(item.path),
      setupMs: optNum(item.setupMs),
      rttMs: optNum(item.rttMs),
      durationMs: optNum(item.durationMs),
      reasonCode: optStr(item.reasonCode),
      detail: optStr(item.detail),
    });
  }
  return out;
}

async function fetchJson(url: string, token: string, signal?: AbortSignal): Promise<unknown> {
  const response = await fetch(url, {
    method: "GET",
    mode: "cors",
    credentials: "omit",
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: "application/json",
    },
    signal,
  });
  if (!response.ok) {
    throw new Error(`HTTP ${response.status}`);
  }
  return response.json();
}

export async function fetchConnectivitySnapshot(options: {
  readonly origin?: string;
  readonly token: string;
  readonly window: ConnectivityWindow;
  readonly macDeviceId?: string | null;
  readonly signal?: AbortSignal;
}): Promise<ConnectivitySnapshot> {
  const origin = (options.origin ?? DEFAULT_MOBILE_API_ORIGIN).replace(/\/+$/, "");
  const params = new URLSearchParams({ window: options.window });
  if (options.macDeviceId) params.set("macDeviceId", options.macDeviceId);
  const query = params.toString();
  const [summaryRaw, seriesRaw, eventsRaw] = await Promise.all([
    fetchJson(`${origin}/v1/me/connectivity/summary?${query}`, options.token, options.signal),
    fetchJson(`${origin}/v1/me/connectivity/series?${query}`, options.token, options.signal),
    fetchJson(`${origin}/v1/me/connectivity/events?${query}&limit=120`, options.token, options.signal),
  ]);
  return {
    summary: parseSummary(summaryRaw),
    series: parseSeries(seriesRaw),
    events: parseEvents(eventsRaw),
  };
}
