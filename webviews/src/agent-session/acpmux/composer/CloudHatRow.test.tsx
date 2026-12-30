// l10n-allow-file: React render and hook tests for CloudHatRow and useCloudHatRow.
import { afterEach, describe, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { CloudHatRow } from "./CloudHatRow";
import {
  CLOUD_WAKE_MIN_DWELL_MS,
  CLOUD_WAKE_SHOW_DELAY_MS,
  deriveCloudHatRow,
  useCloudHatRow,
  type CloudHatRowModel,
  type CloudV3WebviewSnapshot,
  type CloudV3WebviewSnapshotSource,
} from "./cloudHatModel";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function renderNode(node: ReactNode) {
  dom?.window.close();
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"]) {
    if (!saved.has(key)) saved.set(key, scope[key]);
  }
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const container = dom.window.document.getElementById("root")!;
  await act(async () => {
    root = createRoot(container);
    root.render(node);
  });
  return { container, rerender: (next: ReactNode) => act(async () => root!.render(next)) };
}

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

class FakeAdapter implements CloudV3WebviewSnapshotSource {
  private snapshot: CloudV3WebviewSnapshot | null;
  private readonly listeners = new Set<() => void>();

  constructor(initial: CloudV3WebviewSnapshot | null) {
    this.snapshot = initial;
  }

  readonly subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  readonly getSnapshot = (): CloudV3WebviewSnapshot | null => this.snapshot;

  emit(next: CloudV3WebviewSnapshot | null): void {
    this.snapshot = next;
    for (const listener of Array.from(this.listeners)) {
      listener();
    }
  }
}

interface DeterministicTimers {
  nowMs: number;
  readonly timers: Map<number, { dueAt: number; fn: () => void }>;
  setCount: number;
  advanceTo: (targetMs: number) => Promise<void>;
  restore: () => void;
}

function installDeterministicTimers(initialNowMs: number): DeterministicTimers {
  let nextTimerId = 1;
  const timers = new Map<number, { dueAt: number; fn: () => void }>();
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;

  const harness: DeterministicTimers = {
    nowMs: initialNowMs,
    timers,
    setCount: 0,
    async advanceTo(targetMs: number) {
      harness.nowMs = targetMs;
      await act(async () => {
        for (const [id, entry] of Array.from(timers.entries())) {
          if (entry.dueAt <= harness.nowMs) {
            timers.delete(id);
            entry.fn();
          }
        }
      });
    },
    restore() {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
    },
  };

  globalThis.setTimeout = ((fn: () => void, ms = 0) => {
    harness.setCount += 1;
    const id = nextTimerId++;
    timers.set(id, { dueAt: harness.nowMs + ms, fn });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as typeof setTimeout;

  globalThis.clearTimeout = ((id: ReturnType<typeof setTimeout>) => {
    timers.delete(id as unknown as number);
  }) as typeof clearTimeout;

  return harness;
}

describe("CloudHatRow React component", () => {
  test("renders nothing when healthy on WSS or transparent SSE fallback", async () => {
    const { container, rerender } = await renderNode(<CloudHatRow row={deriveCloudHatRow(makeSnapshot())} />);
    expect(container.innerHTML).toBe("");

    await rerender(<CloudHatRow row={deriveCloudHatRow(makeSnapshot({ transportMode: "sse_fallback" }))} />);
    expect(container.innerHTML).toBe("");
  });

  test("renders captive_portal with accessible status semantics, safe external link, and Retry button", async () => {
    let retried = 0;
    const opened: string[] = [];
    const row = deriveCloudHatRow(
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
    );

    const { container } = await renderNode(
      <CloudHatRow row={row} onRetry={() => (retried += 1)} onOpenPortalUrl={(url) => opened.push(url)} />,
    );

    const section = container.querySelector<HTMLElement>(".acpmux-cloud-hat")!;
    expect(section).not.toBeNull();
    expect(section.getAttribute("role")).toBe("status");
    expect(section.getAttribute("aria-live")).toBe("polite");
    expect(section.getAttribute("data-kind")).toBe("captive_portal");
    expect(section.getAttribute("data-tone")).toBe("warning");
    expect(section.getAttribute("data-logged-out")).toBe("false");
    expect(section.textContent).toContain("Waiting for Wi-Fi sign-in…");
    expect(section.textContent).toContain("Still signed in · 1 message queued — will send after sign-in");

    const link = container.querySelector<HTMLAnchorElement>(".acpmux-cloud-hat__link")!;
    expect(link).not.toBeNull();
    expect(link.getAttribute("href")).toBe("https://wifi.hotel.test/signin");
    expect(link.getAttribute("rel")).toBe("noopener noreferrer");
    expect(link.getAttribute("target")).toBe("_blank");
    expect(link.textContent).toBe("Sign in (wifi.hotel.test)");

    await act(async () => {
      link.click();
    });
    expect(opened).toEqual(["https://wifi.hotel.test/signin"]);

    const button = container.querySelector<HTMLButtonElement>(".acpmux-cloud-hat__action")!;
    expect(button.textContent).toBe("Retry");
    await act(async () => {
      button.click();
    });
    expect(retried).toBe(1);
  });

  test("defense-in-depth: refuses to render javascript: portalUrl even if passed directly in row prop", async () => {
    const forgedRow: CloudHatRowModel = {
      kind: "captive_portal",
      label: "Waiting for Wi-Fi sign-in…",
      detail: "Still signed in",
      tone: "warning",
      dismissible: false,
      pendingOutboxCount: 0,
      portalUrl: "javascript:alert(1)",
      portalHost: "evil.test",
      loggedOut: false,
      actionKind: "retry",
      actionLabel: "Retry",
    };

    const { container } = await renderNode(<CloudHatRow row={forgedRow} />);
    expect(container.querySelector("a")).toBeNull();
  });

  test("renders session_superseded with Reattach button wired to onReload", async () => {
    let reloads = 0;
    const row = deriveCloudHatRow(makeSnapshot({ fencingEpochStale: true }));
    const { container } = await renderNode(<CloudHatRow row={row} onReload={() => (reloads += 1)} />);

    const section = container.querySelector<HTMLElement>(".acpmux-cloud-hat")!;
    expect(section.getAttribute("data-kind")).toBe("session_superseded");
    expect(section.getAttribute("data-tone")).toBe("error");

    const button = container.querySelector<HTMLButtonElement>(".acpmux-cloud-hat__action")!;
    expect(button.textContent).toBe("Reattach");
    await act(async () => {
      button.click();
    });
    expect(reloads).toBe(1);
  });

  test("offline and reconnecting render calm auto-retrying rows with no vacuous Retry button", async () => {
    const offline = deriveCloudHatRow(
      makeSnapshot({ transportMode: "offline", isOnline: false, pendingOutboxCount: 2 }),
    );
    const { container, rerender } = await renderNode(<CloudHatRow row={offline} onRetry={() => undefined} />);
    expect(container.textContent).toContain("Offline");
    expect(container.querySelector("button")).toBeNull();

    const reconnecting = deriveCloudHatRow(makeSnapshot({ transportMode: "reconnecting" }));
    await rerender(<CloudHatRow row={reconnecting} onRetry={() => undefined} />);
    expect(container.textContent).toContain("Reconnecting to Cloud…");
    expect(container.querySelector("button")).toBeNull();
  });
});

describe("useCloudHatRow React hook", () => {
  test("triggers zero re-renders on healthy streaming updates (WSS or SSE fallback) and updates on transitions", async () => {
    const adapter = new FakeAdapter(makeSnapshot());
    let renders = 0;

    function Harness() {
      renders += 1;
      const row = useCloudHatRow(adapter);
      return <CloudHatRow row={row} />;
    }

    const { container } = await renderNode(<Harness />);
    expect(renders).toBe(1);
    expect(container.innerHTML).toBe("");

    // Emit fresh healthy snapshot objects (simulating lastSeenSeq streaming ticks + transparent SSE fallback).
    await act(async () => {
      adapter.emit(makeSnapshot());
      adapter.emit(makeSnapshot({ transportMode: "sse_fallback" }));
      adapter.emit(makeSnapshot());
    });
    expect(renders).toBe(1);

    // Transition to offline with 2 queued messages.
    await act(async () => {
      adapter.emit(makeSnapshot({ transportMode: "offline", isOnline: false, pendingOutboxCount: 2 }));
    });
    expect(renders).toBe(2);
    expect(container.textContent).toContain("Offline");
    expect(container.textContent).toContain("2 messages queued — will send automatically when back online");

    // Emit identical offline snapshot -> zero additional renders.
    await act(async () => {
      adapter.emit(makeSnapshot({ transportMode: "offline", isOnline: false, pendingOutboxCount: 2 }));
    });
    expect(renders).toBe(2);

    // Recover back to healthy WSS -> disappears cleanly.
    await act(async () => {
      adapter.emit(makeSnapshot());
    });
    expect(renders).toBe(3);
    expect(container.innerHTML).toBe("");
  });

  test("applies 500 ms slow-wake delay and 350 ms minimum dwell deterministically with zero timers at rest", async () => {
    const adapter = new FakeAdapter(makeSnapshot());
    const clock = installDeterministicTimers(1_000);

    try {
      function Harness({ wakeStartedAtMs }: { readonly wakeStartedAtMs: number | null }) {
        const row = useCloudHatRow(adapter, {
          wakeStartedAtMs,
          now: () => clock.nowMs,
        });
        return <CloudHatRow row={row} />;
      }

      const { container, rerender } = await renderNode(<Harness wakeStartedAtMs={null} />);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(0);

      // Start wake at 1_000 ms: invisible before 500 ms threshold, exactly one timer armed.
      await rerender(<Harness wakeStartedAtMs={1_000} />);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(1);

      // Inline `now` closure re-render must NOT churn/re-arm the timer.
      const countAfterStart = clock.setCount;
      await rerender(<Harness wakeStartedAtMs={1_000} />);
      expect(clock.setCount).toBe(countAfterStart);

      // At 1_200 ms (200 ms UFFD wake window): still invisible.
      await clock.advanceTo(1_200);
      expect(container.innerHTML).toBe("");

      // At 1_500 ms (500 ms slow-wake threshold): visible.
      await clock.advanceTo(1_000 + CLOUD_WAKE_SHOW_DELAY_MS);
      expect(container.textContent).toContain("Waking Cloud…");
      expect(clock.timers.size).toBe(0);

      // Wake finishes 20 ms later at 1_520 ms: dwell holds row visible until 1_850 ms.
      clock.nowMs = 1_520;
      await rerender(<Harness wakeStartedAtMs={null} />);
      expect(container.textContent).toContain("Waking Cloud…");
      expect(clock.timers.size).toBe(1);

      await clock.advanceTo(1_000 + CLOUD_WAKE_SHOW_DELAY_MS + CLOUD_WAKE_MIN_DWELL_MS - 1);
      expect(container.textContent).toContain("Waking Cloud…");

      // At 1_850 ms (350 ms dwell complete): hides cleanly with zero timers left.
      await clock.advanceTo(1_000 + CLOUD_WAKE_SHOW_DELAY_MS + CLOUD_WAKE_MIN_DWELL_MS);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(0);
    } finally {
      clock.restore();
    }
  });

  test("non-finite wakeStartedAtMs (NaN, +Infinity, -Infinity) never schedule a timer or show waking", async () => {
    const adapter = new FakeAdapter(makeSnapshot());
    const clock = installDeterministicTimers(1_000);

    try {
      function Harness({ wakeStartedAtMs }: { readonly wakeStartedAtMs: number | null }) {
        const row = useCloudHatRow(adapter, {
          wakeStartedAtMs,
          now: () => clock.nowMs,
        });
        return <CloudHatRow row={row} />;
      }

      const { container, rerender } = await renderNode(<Harness wakeStartedAtMs={Number.NaN} />);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(0);
      expect(clock.setCount).toBe(0);

      await rerender(<Harness wakeStartedAtMs={Number.POSITIVE_INFINITY} />);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(0);
      expect(clock.setCount).toBe(0);

      await rerender(<Harness wakeStartedAtMs={Number.NEGATIVE_INFINITY} />);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(0);
      expect(clock.setCount).toBe(0);
    } finally {
      clock.restore();
    }
  });

  test("late mount past showAt still gets full 350 ms min dwell instead of a 1-frame flash", async () => {
    const adapter = new FakeAdapter(makeSnapshot());
    // Wake started at 1_000 (showAt = 1_500), component mounts late at 1_900.
    const clock = installDeterministicTimers(1_900);

    try {
      function Harness({ wakeStartedAtMs }: { readonly wakeStartedAtMs: number | null }) {
        const row = useCloudHatRow(adapter, {
          wakeStartedAtMs,
          now: () => clock.nowMs,
        });
        return <CloudHatRow row={row} />;
      }

      const { container, rerender } = await renderNode(<Harness wakeStartedAtMs={1_000} />);
      expect(container.textContent).toContain("Waking Cloud…");

      // Wake ends 20 ms after mount at 1_920 -> full 350 ms dwell from 1_900 holds until 2_250.
      clock.nowMs = 1_920;
      await rerender(<Harness wakeStartedAtMs={null} />);
      expect(container.textContent).toContain("Waking Cloud…");
      expect(clock.timers.size).toBe(1);

      await clock.advanceTo(1_900 + CLOUD_WAKE_MIN_DWELL_MS - 1);
      expect(container.textContent).toContain("Waking Cloud…");

      await clock.advanceTo(1_900 + CLOUD_WAKE_MIN_DWELL_MS);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(0);
    } finally {
      clock.restore();
    }
  });

  test("stale dwell after hidden-tab hibernation does not make a new fast <500 ms wake flash immediately", async () => {
    const adapter = new FakeAdapter(makeSnapshot());
    const clock = installDeterministicTimers(1_000);

    try {
      function Harness({ wakeStartedAtMs }: { readonly wakeStartedAtMs: number | null }) {
        const row = useCloudHatRow(adapter, {
          wakeStartedAtMs,
          now: () => clock.nowMs,
        });
        return <CloudHatRow row={row} />;
      }

      // Wake #1 starts at 1_000 and becomes visible at 1_500 (dwell expires at 1_850).
      const { container, rerender } = await renderNode(<Harness wakeStartedAtMs={1_000} />);
      await clock.advanceTo(1_500);
      expect(container.textContent).toContain("Waking Cloud…");

      // Simulate hidden-tab hibernation: Wake #1 ended while hidden, time jumped past 1_850 to 2_500,
      // and a brand-new Wake #2 starts at 2_500 (0 ms elapsed).
      clock.nowMs = 2_500;
      await rerender(<Harness wakeStartedAtMs={2_500} />);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(1);

      // Wake #2 completes quickly at 2_700 (200 ms < 500 ms) -> never shown!
      clock.nowMs = 2_700;
      await rerender(<Harness wakeStartedAtMs={null} />);
      expect(container.innerHTML).toBe("");
      expect(clock.timers.size).toBe(0);
    } finally {
      clock.restore();
    }
  });
});
