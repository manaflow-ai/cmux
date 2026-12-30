// l10n-allow-file: unit tests for Cloud v3 composer-hat status derivation, hysteresis, and Cloud Home hat parity.
import { describe, expect, test } from "bun:test";
import { chatProcessesHere, opensProcessTerminal } from "../processTerminal";
import { childAsks } from "../subagents/childAsks";
import {
  CLOUD_WAKE_MIN_DWELL_MS,
  CLOUD_WAKE_SHOW_DELAY_MS,
  CloudWakeHysteresis,
  deriveCloudHatRow,
  isCloudWakeVisible,
  sameCloudHatRow,
  sanitizeCloudPortalUrl,
  type CloudHatRowModel,
  type CloudV3WebviewSnapshot,
} from "./cloudHatModel";

function makeSnapshot(overrides: Partial<CloudV3WebviewSnapshot> = {}): CloudV3WebviewSnapshot {
  return {
    transportMode: "wss",
    fencingEpochStale: false,
    pendingOutboxCount: 0,
    outboxBanner: null,
    captivePortalBanner: null,
    statusBanner: null,
    isOnline: true,
    isConnected: true,
    isDegraded: false,
    ...overrides,
  };
}

describe("deriveCloudHatRow — zero extra chrome when connected & prioritized recovery states", () => {
  test("returns null when connected normally (WSS or transparent SSE fallback) with 0 queued messages", () => {
    expect(deriveCloudHatRow(makeSnapshot())).toBeNull();
    expect(deriveCloudHatRow(makeSnapshot({ transportMode: "sse_fallback" }))).toBeNull();
    expect(deriveCloudHatRow(null)).toBeNull();
    expect(deriveCloudHatRow(undefined)).toBeNull();
  });

  test("sse_fallback with queued messages shows calm outbox reassurance without transport jargon", () => {
    const row = deriveCloudHatRow(makeSnapshot({ transportMode: "sse_fallback", pendingOutboxCount: 2 }));
    expect(row).toEqual({
      kind: "outbox_flushing",
      label: "Sending 2 queued messages…",
      detail: null,
      tone: "neutral",
      dismissible: false,
      pendingOutboxCount: 2,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      actionKind: null,
      actionLabel: null,
    });
  });

  test("1. session_superseded emits actionable Reattach error row", () => {
    const row = deriveCloudHatRow(makeSnapshot({ fencingEpochStale: true }));
    expect(row).toEqual({
      kind: "session_superseded",
      label: "Session updated on another device",
      detail: "Reattach to resume with the latest session state.",
      tone: "error",
      dismissible: false,
      pendingOutboxCount: 0,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      actionKind: "reload",
      actionLabel: "Reattach",
    });
  });

  test("2. captive_portal emits sanitized URL, Retry action, and explicit non-logout cue", () => {
    const row = deriveCloudHatRow(
      makeSnapshot({
        transportMode: "captive_portal",
        pendingOutboxCount: 2,
        captivePortalBanner: {
          visible: true,
          message: "Waiting for Wi-Fi sign-in…",
          detail: "Your session is still signed in.",
          portalUrl: "https://wifi.hotel.example/login?ap=42",
          portalHost: "wifi.hotel.example",
          loggedOut: false,
        },
      }),
    );
    expect(row).toEqual({
      kind: "captive_portal",
      label: "Waiting for Wi-Fi sign-in…",
      detail: "Still signed in · 2 messages queued — will send after sign-in",
      tone: "warning",
      dismissible: false,
      pendingOutboxCount: 2,
      portalUrl: "https://wifi.hotel.example/login?ap=42",
      portalHost: "wifi.hotel.example",
      loggedOut: false,
      actionKind: "retry",
      actionLabel: "Retry",
    });

    const emptyOutbox = deriveCloudHatRow(
      makeSnapshot({
        transportMode: "captive_portal",
        captivePortalBanner: {
          visible: true,
          message: "Waiting for Wi-Fi sign-in…",
          detail: "Your session is still signed in.",
          portalUrl: null,
          portalHost: null,
          loggedOut: false,
        },
      }),
    );
    expect(emptyOutbox?.detail).toBe("Still signed in — your session will resume after sign-in.");
    expect(emptyOutbox?.loggedOut).toBe(false);
  });

  test("3. offline pluralizes queued messages cleanly (0, 1, and 2+)", () => {
    const zero = deriveCloudHatRow(makeSnapshot({ transportMode: "offline", isOnline: false, pendingOutboxCount: 0 }));
    expect(zero?.kind).toBe("offline");
    expect(zero?.label).toBe("Offline");
    expect(zero?.detail).toBe("Will reconnect automatically when back online");
    expect(zero?.actionKind).toBeNull();
    expect(zero?.actionLabel).toBeNull();

    const one = deriveCloudHatRow(makeSnapshot({ transportMode: "offline", isOnline: false, pendingOutboxCount: 1 }));
    expect(one?.detail).toBe("1 message queued — will send automatically when back online");

    const two = deriveCloudHatRow(makeSnapshot({ transportMode: "offline", isOnline: false, pendingOutboxCount: 2 }));
    expect(two?.detail).toBe("2 messages queued — will send automatically when back online");
  });

  test("4. waking stays invisible under 500 ms and emits neutral non-dismissible row at >= 500 ms", () => {
    const healthy = makeSnapshot();
    expect(deriveCloudHatRow(healthy, { wakeStartedAtMs: 1_000, nowMs: 1_000 })).toBeNull();
    expect(deriveCloudHatRow(healthy, { wakeStartedAtMs: 1_000, nowMs: 1_105 })).toBeNull();
    expect(deriveCloudHatRow(healthy, { wakeStartedAtMs: 1_000, nowMs: 1_200 })).toBeNull();
    expect(deriveCloudHatRow(healthy, { wakeStartedAtMs: 1_000, nowMs: 1_499 })).toBeNull();

    const slow = deriveCloudHatRow(healthy, { wakeStartedAtMs: 1_000, nowMs: 1_500 });
    expect(slow).toEqual({
      kind: "waking",
      label: "Waking Cloud…",
      detail: null,
      tone: "neutral",
      dismissible: false,
      pendingOutboxCount: 0,
      portalUrl: null,
      portalHost: null,
      loggedOut: false,
      actionKind: null,
      actionLabel: null,
    });

    // Also works when snapshot is null (waking before first transport snapshot arrives).
    expect(deriveCloudHatRow(null, { wakeStartedAtMs: 1_000, nowMs: 1_600 })?.kind).toBe("waking");
  });

  test("5. reconnecting shows queued prompt count when present", () => {
    const bare = deriveCloudHatRow(makeSnapshot({ transportMode: "reconnecting" }));
    expect(bare?.kind).toBe("reconnecting");
    expect(bare?.label).toBe("Reconnecting to Cloud…");
    expect(bare?.detail).toBeNull();
    expect(bare?.actionKind).toBeNull();
    expect(bare?.actionLabel).toBeNull();

    const queued = deriveCloudHatRow(makeSnapshot({ transportMode: "reconnecting", pendingOutboxCount: 3 }));
    expect(queued?.detail).toBe("3 messages queued");
  });

  test("6. outbox_flushing pluralizes queued messages and clamps invalid counts", () => {
    const one = deriveCloudHatRow(makeSnapshot({ pendingOutboxCount: 1 }));
    expect(one?.kind).toBe("outbox_flushing");
    expect(one?.label).toBe("Sending 1 queued message…");

    const two = deriveCloudHatRow(makeSnapshot({ pendingOutboxCount: 2 }));
    expect(two?.kind).toBe("outbox_flushing");
    expect(two?.label).toBe("Sending 2 queued messages…");

    expect(deriveCloudHatRow(makeSnapshot({ pendingOutboxCount: -3 }))).toBeNull();
    expect(deriveCloudHatRow(makeSnapshot({ pendingOutboxCount: Number.NaN }))).toBeNull();
  });

  test("enforces strict priority order across all states", () => {
    const portal = {
      visible: true as const,
      message: "Waiting for Wi-Fi sign-in…",
      detail: "Still signed in",
      portalUrl: "https://wifi.hotel.test/login",
      portalHost: "wifi.hotel.test",
      loggedOut: false as const,
    };
    const wakeOpts = { wakeStartedAtMs: 0, nowMs: 1_000 };

    // 1. session_superseded > everything
    expect(
      deriveCloudHatRow(
        makeSnapshot({
          fencingEpochStale: true,
          captivePortalBanner: portal,
          transportMode: "offline",
          pendingOutboxCount: 2,
        }),
        wakeOpts,
      )?.kind,
    ).toBe("session_superseded");

    // 2. captive_portal > offline, waking, reconnecting, outbox_flushing
    expect(
      deriveCloudHatRow(
        makeSnapshot({ captivePortalBanner: portal, transportMode: "offline", isOnline: false, pendingOutboxCount: 2 }),
        wakeOpts,
      )?.kind,
    ).toBe("captive_portal");

    // 3. offline > waking, reconnecting, outbox_flushing
    expect(
      deriveCloudHatRow(makeSnapshot({ transportMode: "offline", isOnline: false, pendingOutboxCount: 2 }), wakeOpts)
        ?.kind,
    ).toBe("offline");

    // 4. waking (>= 500 ms) > reconnecting, outbox_flushing
    expect(
      deriveCloudHatRow(makeSnapshot({ transportMode: "reconnecting", pendingOutboxCount: 2 }), wakeOpts)?.kind,
    ).toBe("waking");
    expect(
      deriveCloudHatRow(makeSnapshot({ transportMode: "sse_fallback", pendingOutboxCount: 2 }), wakeOpts)?.kind,
    ).toBe("waking");

    // 5. reconnecting > outbox_flushing (when wake is below 500 ms)
    expect(
      deriveCloudHatRow(makeSnapshot({ transportMode: "reconnecting", pendingOutboxCount: 2 }), {
        wakeStartedAtMs: 900,
        nowMs: 1_050,
      })?.kind,
    ).toBe("reconnecting");
  });
});

describe("slow-wake hysteresis (500 ms delay + 350 ms minimum dwell)", () => {
  test("exports exact canonical hysteresis thresholds", () => {
    expect(CLOUD_WAKE_SHOW_DELAY_MS).toBe(500);
    expect(CLOUD_WAKE_MIN_DWELL_MS).toBe(350);
  });

  test("fast UFFD wakes (~105-200 ms) stay completely invisible with zero dwell", () => {
    const h = new CloudWakeHysteresis(false, 0);
    expect(h.shown).toBe(false);
    expect(h.nextWake()).toBeUndefined();

    h.set(true, 100);
    expect(h.shown).toBe(false);
    expect(h.nextWake()).toBe(600);

    h.advance(205);
    expect(h.shown).toBe(false);

    // Wake finishes after 180 ms -> never shown, timer cleared.
    h.set(false, 280);
    expect(h.shown).toBe(false);
    expect(h.nextWake()).toBeUndefined();
  });

  test("slow wake >= 500 ms holds for at least 350 ms dwell so it never flashes for 1 frame", () => {
    const h = new CloudWakeHysteresis(false, 0);
    h.set(true, 1_000);

    h.advance(1_499);
    expect(h.shown).toBe(false);
    expect(h.nextWake()).toBe(1_500);

    // Becomes visible at 1_500 ms.
    h.advance(1_500);
    expect(h.shown).toBe(true);
    expect(h.shownAt).toBe(1_500);
    expect(h.nextWake()).toBeUndefined();

    // Wake finishes 20 ms later -> holds until 1_500 + 350 = 1_850 ms.
    h.set(false, 1_520);
    expect(h.shown).toBe(true);
    expect(h.nextWake()).toBe(1_850);

    h.advance(1_849);
    expect(h.shown).toBe(true);

    h.advance(1_850);
    expect(h.shown).toBe(false);
    expect(h.shownAt).toBeUndefined();
    expect(h.nextWake()).toBeUndefined();
  });

  test("long wake already past 350 ms dwell hides immediately on completion", () => {
    const h = new CloudWakeHysteresis(true, 1_000);
    h.advance(1_500);
    expect(h.shown).toBe(true);

    h.set(false, 2_200);
    expect(h.shown).toBe(false);
    expect(h.nextWake()).toBeUndefined();
  });

  test("new wake starting during dwell stays shown smoothly without flicker", () => {
    const h = new CloudWakeHysteresis(true, 1_000);
    h.advance(1_500);
    h.set(false, 1_520);
    expect(h.shown).toBe(true);
    expect(h.nextWake()).toBe(1_850);

    h.set(true, 1_600);
    expect(h.shown).toBe(true);
    expect(h.nextWake()).toBeUndefined();
  });

  test("isCloudWakeVisible honors wakeShownSinceMs dwell in stateless derivation", () => {
    expect(isCloudWakeVisible({ wakeStartedAtMs: null, wakeShownSinceMs: 1_500, nowMs: 1_700 })).toBe(true);
    expect(isCloudWakeVisible({ wakeStartedAtMs: null, wakeShownSinceMs: 1_500, nowMs: 1_849 })).toBe(true);
    expect(isCloudWakeVisible({ wakeStartedAtMs: null, wakeShownSinceMs: 1_500, nowMs: 1_850 })).toBe(false);
  });
});

describe("sameCloudHatRow referential stability", () => {
  test("returns true for identical snapshots and false when any field differs", () => {
    expect(sameCloudHatRow(null, null)).toBe(true);
    expect(sameCloudHatRow(null, undefined)).toBe(false);

    const base = deriveCloudHatRow(
      makeSnapshot({
        transportMode: "captive_portal",
        pendingOutboxCount: 1,
        captivePortalBanner: {
          visible: true,
          message: "Waiting for Wi-Fi sign-in…",
          detail: "Still signed in",
          portalUrl: "https://wifi.hotel.test/signin",
          portalHost: "wifi.hotel.test",
          loggedOut: false,
        },
      }),
    )!;
    const clone: CloudHatRowModel = { ...base };
    expect(sameCloudHatRow(base, clone)).toBe(true);
    expect(sameCloudHatRow(base, null)).toBe(false);

    const diffs: Partial<CloudHatRowModel>[] = [
      { kind: "offline" },
      { label: "Other" },
      { detail: "Other" },
      { tone: "error" },
      { dismissible: true },
      { pendingOutboxCount: 2 },
      { portalUrl: "https://other.test/signin" },
      { portalHost: "other.test" },
      { loggedOut: true },
      { actionKind: "reload" },
      { actionLabel: "Reattach" },
    ];
    for (const patch of diffs) {
      expect(sameCloudHatRow(base, { ...base, ...patch })).toBe(false);
    }
  });
});

describe("security: captive-portal URL sanitization & secret non-leakage", () => {
  test("blocks javascript:, data:, vbscript:, file:, userinfo, control chars, whitespace, relative, and oversized URLs", () => {
    const hostile = [
      "javascript:alert(1)",
      "JAVASCRIPT:alert(document.cookie)",
      "data:text/html,<script>alert(1)</script>",
      "vbscript:msgbox(1)",
      "file:///etc/passwd",
      "https://user:pass@wifi.hotel.test/login",
      "https://user@wifi.hotel.test/login",
      "https://cmux.ai@evil.test/login",
      "https://wifi.hotel.test/login\r\nSet-Cookie: a=b",
      "https://wifi.hotel.test/login\nLocation: evil",
      "https://wifi.hotel.test/login\u0000evil",
      "https://wifi.hotel.test/login\u007fevil",
      "https://wifi.hotel.test/login with spaces",
      "/relative/login",
      "//evil.test/login",
      "",
      "   ",
      `https://wifi.hotel.test/${"a".repeat(2050)}`,
    ];

    for (const url of hostile) {
      expect(sanitizeCloudPortalUrl(url)).toBeNull();
      const row = deriveCloudHatRow(
        makeSnapshot({
          transportMode: "captive_portal",
          captivePortalBanner: {
            visible: true,
            message: "Waiting for Wi-Fi sign-in…",
            detail: "Still signed in",
            portalUrl: url,
            portalHost: "spoofed.host.test",
            loggedOut: false,
          },
        }),
      );
      expect(row?.portalUrl).toBeNull();
      expect(row?.portalHost).toBeNull();
    }
  });

  test("permits valid http/https captive-portal URLs and extracts clean hostname", () => {
    expect(sanitizeCloudPortalUrl("https://wifi.hotel.example/portal?ap=1")).toEqual({
      url: "https://wifi.hotel.example/portal?ap=1",
      host: "wifi.hotel.example",
    });
    expect(sanitizeCloudPortalUrl("  http://captive.airport.test/signin  ")).toEqual({
      url: "http://captive.airport.test/signin",
      host: "captive.airport.test",
    });
  });

  test("never renders raw tokens or secrets embedded in raw adapter strings", () => {
    const row = deriveCloudHatRow(
      makeSnapshot({
        transportMode: "captive_portal",
        captivePortalBanner: {
          visible: true,
          message: "Authorization: Bearer cmux_secret_token_999",
          detail: "x-api-key=sk-live-secret-12345",
          portalUrl: "https://wifi.hotel.test/signin",
          portalHost: "wifi.hotel.test",
          loggedOut: false,
        },
        statusBanner: {
          kind: "captive_portal",
          severity: "warning",
          title: "Bearer cmux_secret_token_999",
          detail: "cookie=session_secret_abc",
          pendingOutboxCount: 0,
          portalUrl: "https://wifi.hotel.test/signin",
          portalHost: "wifi.hotel.test",
          loggedOut: false,
          canRetry: true,
        },
      }),
    )!;
    expect(row.label).not.toContain("cmux_secret_token_999");
    expect(row.detail).not.toContain("sk-live-secret-12345");
    expect(row.detail).not.toContain("session_secret_abc");
  });
});

describe("Cloud Home existing composer-hat parity", () => {
  test("runningTray process terminal opens on Cloud Homes while inline local process/tail stays gated", () => {
    const cloudHome = { host: "home-prod-1", hostKind: "cloud" };
    const localMac = { hostKind: "local" };
    const remotePeer = { peer: "workstation-2", host: "workstation-2", hostKind: "cloud" };

    expect(opensProcessTerminal(localMac)).toBe(true);
    expect(opensProcessTerminal(cloudHome)).toBe(true);
    expect(opensProcessTerminal(remotePeer)).toBe(false);

    expect(chatProcessesHere(localMac)).toBe(true);
    expect(chatProcessesHere(cloudHome)).toBe(false);
  });

  test("childAsks surfaces direct Cloud Home sub-session asks identically to local chats", () => {
    const asks = [
      {
        sessionId: "cloud-child-1",
        at: 100,
        permission: {
          permissionId: "perm-1",
          title: "Run migration?",
          pending: true,
          options: [],
        },
      },
    ];
    const sessions = [
      { sessionId: "cloud-root", name: "Main" },
      { sessionId: "cloud-child-1", startedBy: "cloud-root", shortName: "tests", harness: "claude" },
    ];
    const result = childAsks(asks, sessions, "cloud-root");
    expect(result).toHaveLength(1);
    expect(result[0]?.name).toBe("tests");
    expect(result[0]?.direct).toBe(true);
  });
});
