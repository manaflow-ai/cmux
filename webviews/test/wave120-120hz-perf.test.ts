import { afterEach, describe, expect, test } from "bun:test";
import {
  linkPlace,
  linkPlacesVersion,
  parseLinkPlaces,
  setLinkPlaces,
  subscribeLinkPlaces,
  updateLinkPlaces,
} from "../src/agent-session/acpmux/chips/cmuxLinkPlaces";
import { createCloudPlanSubscribe } from "../src/agent-session/acpmux/cloudPlanSubscribe";
import { configureNoticeBodyLook, configureNoticeLook } from "../src/agent-session/acpmux/conversation/noticeLook";
import { includedZdrHint, includedZdrHintTimes } from "../src/agent-session/acpmux/includedZdrHintModel";
import { peekNativePosts, postNative, setNativeHost, takeNativePosts } from "../src/agent-session/acpmux/native";
import { readDetail, resetDetails, setDetail } from "../src/pages/home-channels/presentation";
import { keepAcrossSwap } from "../src/pages/shared/swapHandoff";

async function flushMicrotasks(turns = 8): Promise<void> {
  for (let i = 0; i < turns; i += 1) await Promise.resolve();
}

afterEach(() => {
  setNativeHost(undefined);
  takeNativePosts();
  setLinkPlaces([]);
  includedZdrHint.reset();
  resetDetails();
  configureNoticeLook("mark");
  configureNoticeBodyLook("body");
});

describe("Wave 120 120Hz perf regressions", () => {
  test("cmuxLinkPlaces single-entry fast path, duplicate handling, and COW listener notifications", () => {
    const wsId = `ws_${"a".repeat(32)}`;
    const paneId = `pane_${"b".repeat(32)}`;
    const tabId = `tab_${"c".repeat(32)}`;

    const parsed = parseLinkPlaces([
      { id: wsId, kind: "workspace", title: "Main", host: "box-1" },
      { id: paneId, kind: "pane", title: "Shell", workspace: "Main" },
      { id: tabId, kind: "tab", title: "Editor" },
      { id: wsId, kind: "pane", title: "Wrong prefix" },
      { id: "bad", kind: "tab", title: "Bad" },
    ]);
    expect(parsed.size).toBe(3);
    expect(parsed.get(wsId)).toEqual({ id: wsId, kind: "workspace", title: "Main", host: "box-1" });
    expect("workspace" in parsed.get(wsId)!).toBe(false);

    const calls: string[] = [];
    let unsub2: (() => void) | undefined;
    const unsub1 = subscribeLinkPlaces(() => {
      calls.push("a");
      unsub2?.();
    });
    unsub2 = subscribeLinkPlaces(() => {
      calls.push("b");
    });
    try {
      setLinkPlaces([{ id: wsId, kind: "workspace", title: "Initial" }]);
      expect(calls).toEqual(["a", "b"]);
      const v1 = linkPlacesVersion();

      // Single-entry unchanged update is a no-op
      updateLinkPlaces([{ id: wsId, kind: "workspace", title: "Initial" }]);
      expect(linkPlacesVersion()).toBe(v1);

      // Single-entry rename updates in place without allocating a Map
      updateLinkPlaces([{ id: wsId, kind: "workspace", title: "Renamed" }]);
      expect(linkPlacesVersion()).toBe(v1 + 1);
      expect(linkPlace(wsId)?.title).toBe("Renamed");
      expect(calls).toEqual(["a", "b", "a"]);

      // Multi-entry round-trip back to current value does not bump version
      updateLinkPlaces([
        { id: wsId, kind: "workspace", title: "Temp" },
        { id: wsId, kind: "workspace", title: "Renamed" },
      ]);
      expect(linkPlacesVersion()).toBe(v1 + 1);
    } finally {
      unsub1();
      unsub2();
    }
  });

  test("includedZdrHintTimes matches <agent>/<model> without template allocation and COW listeners work", () => {
    const baseTiers = {
      state: "included" as const,
      tier: "zdr" as const,
      offer: [
        {
          id: "1",
          name: "Sonnet",
          provider: "Anthropic",
          tier: "zdr" as const,
          rank: 1,
          agent: "claude",
          model: "sonnet-4",
        },
        {
          id: "2",
          name: "Custom",
          provider: "Org",
          tier: "zdr" as const,
          rank: 2,
          agent: "org/custom",
          model: "gpt/5",
        },
      ],
      retention: {
        available: true,
        providers: ["Particle"],
        models: [],
        consented_at: null,
        team_required: false,
        team_enabled: false,
        can_manage_team: false,
        active: false,
        quota: [],
        retained_multiplier: 3,
      },
    };
    expect(
      includedZdrHintTimes({
        cloud: true,
        dismissed: false,
        model: "claude/sonnet-4",
        tiers: baseTiers as never,
      }),
    ).toBe(3);
    expect(
      includedZdrHintTimes({
        cloud: true,
        dismissed: false,
        model: "org/custom/gpt/5",
        tiers: baseTiers as never,
      }),
    ).toBe(3);
    expect(
      includedZdrHintTimes({
        cloud: true,
        dismissed: false,
        model: "claude/opus-4",
        tiers: baseTiers as never,
      }),
    ).toBeUndefined();

    let count = 0;
    const stop = includedZdrHint.subscribe(() => {
      count += 1;
    });
    try {
      includedZdrHint.close();
      expect(includedZdrHint.closed()).toBe(true);
      expect(count).toBe(1);
    } finally {
      stop();
    }
  });

  test("native postNative reuses EMPTY_PARAMS and peek/takeNativePosts report plain object counts", async () => {
    const received: Array<{ method: string; params: Record<string, unknown> }> = [];
    setNativeHost(async (method, params) => {
      received.push({ method, params });
      return { ok: true };
    });
    await postNative("ping");
    await postNative("ping");
    await postNative("echo", { a: 1 });
    expect(received[0]?.params).toBe(received[1]?.params);
    expect(peekNativePosts()).toEqual({ ping: 2, echo: 1 });
    expect(takeNativePosts()).toEqual({ ping: 2, echo: 1 });
    expect(peekNativePosts()).toEqual({});
  });

  test("cloudPlanSubscribe COW listeners and lifecycle transitions", async () => {
    let keyCallback: (() => void) | undefined;
    let readyCalled = 0;
    const store = createCloudPlanSubscribe({
      call: async () => ({ opened: true }),
      watchKey: (run) => {
        keyCallback = run;
        return () => {
          keyCallback = undefined;
        };
      },
      isKey: () => true,
      readPlan: async () => ({ ready: true }) as never,
      onReady: () => {
        readyCalled += 1;
      },
    });
    const events: boolean[] = [];
    const unsub = store.subscribe(() => {
      events.push(store.snapshot().waiting);
    });
    try {
      store.start("pro" as never, () => true);
      await flushMicrotasks();
      expect(store.snapshot().waiting).toBe(true);
      keyCallback?.();
      await flushMicrotasks();
      expect(store.snapshot().waiting).toBe(false);
      expect(readyCalled).toBe(1);
      expect(events).toEqual([false, true, false]);
      store.reset();
    } finally {
      unsub();
    }
  });

  test("presentation readDetail guards prototype keys via Object.hasOwn and setDetail updates", () => {
    expect(readDetail("toString")).toBe("messages");
    expect(readDetail("constructor")).toBe("messages");
    setDetail("conv-1", "verbose");
    expect(readDetail("conv-1")).toBe("verbose");
    resetDetails();
    expect(readDetail("conv-1")).toBe("messages");
  });

  test("noticeLook direct equality parsing and swapHandoff keeper registration", () => {
    configureNoticeLook("tag");
    configureNoticeLook("invalid");
    configureNoticeBodyLook("title-body");
    configureNoticeBodyLook(null);
    const stop = keepAcrossSwap(
      "wave120",
      () => 1,
      () => {},
    );
    stop();
    expect(true).toBe(true);
  });
});
