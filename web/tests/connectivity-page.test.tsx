import { describe, expect, test } from "bun:test";
import { parseEvents, parseSeries, parseSummary } from "../dashboard-app/screens/connectivity/connectivity-api";

describe("connectivity dashboard parsers", () => {
  test("parses personal summary, series, and events without unsafe casts", () => {
    const summary = parseSummary({
      window: "24h",
      fromMs: 1000,
      toMs: 2000,
      totals: {
        samples: 12,
        dialOk: 9,
        dialFail: 1,
        connectSuccessRate: 0.9,
        linkDrops: 2,
        shortLivedDrops: 0,
        roams: 3,
        probeTimeouts: 1,
        standbyPromotes: 1,
        signalingDrops: 0,
        silentReaps: 0,
        macReplaces: 1,
        acpmuxRecovers: 0,
        pathSwitches: 2,
        setupP50Ms: 240,
        setupP95Ms: 620,
        rttP50Ms: 18,
        rttP95Ms: 42,
        avgLossPct: 0.12,
        pathMix: { direct: 10, turn: 2 },
        transportMix: { wireguard: 12 },
      },
      macs: [
        {
          deviceId: "mac-1",
          name: "Austin's MacBook Pro",
          online: true,
          lastSeenAt: "2026-12-03T18:00:00.000Z",
          samples: 12,
          drops: 2,
          shortLivedDrops: 0,
          rttP50Ms: 18,
          lastPath: "direct",
        },
      ],
    });
    expect(summary.window).toBe("24h");
    expect(summary.totals.connectSuccessRate).toBe(0.9);
    expect(summary.totals.shortLivedDrops).toBe(0);
    expect(summary.macs[0]?.name).toBe("Austin's MacBook Pro");

    const series = parseSeries({
      window: "24h",
      bucketMs: 3600000,
      fromMs: 1000,
      toMs: 2000,
      buckets: [
        {
          ts: 1000,
          samples: 4,
          rttP50Ms: 16,
          rttP95Ms: 35,
          direct: 4,
          turn: 0,
          turnTls: 0,
          httpsRelay: 0,
          noPath: 0,
          drops: 0,
          shortLivedDrops: 0,
          roams: 1,
          signalingDrops: 0,
          dialOk: 2,
          dialFail: 0,
          pathSwitches: 0,
        },
      ],
    });
    expect(series.buckets).toHaveLength(1);
    expect(series.buckets[0]?.direct).toBe(4);

    const events = parseEvents({
      events: [
        {
          id: 7,
          ts: 1500,
          source: "phone",
          kind: "standby_promote",
          macDeviceId: "mac-1",
          transport: "wireguard",
          path: "direct",
          detail: null,
        },
      ],
    });
    expect(events).toHaveLength(1);
    expect(events[0]?.kind).toBe("standby_promote");
  });
});
