import { afterEach, describe, expect, test } from "bun:test";
import { cmuxLinkInfo, setPageChats, subscribeCmuxLinks } from "../src/agent-session/acpmux/chips/cmuxLinkResolve";
import { resetLinkStore, seedLinkStore } from "../src/agent-session/acpmux/chips/linkStore";
import {
  clearCloudAgentPick,
  cloudAgentPick,
  cloudPickShown,
  dropCloudAgentPickForAdoption,
  forgetCloudAgentPicksForTests,
  holdCloudAgentEffort,
  holdCloudAgentPick,
  localPickForCloud,
  resolveCloudPick,
} from "../src/agent-session/acpmux/cloudAgentPick";
import {
  addCloudPreviewPort,
  cloudPreviewPorts,
  resetCloudPreviewPorts,
  setCloudPreviewContext,
  subscribeCloudPreviewPorts,
} from "../src/agent-session/acpmux/cloudPreviewPorts";
import {
  setReadAloudState,
  spokenLanguage,
  spokenText,
  stopReadingAloud,
} from "../src/agent-session/acpmux/conversation/readAloud";

afterEach(() => {
  forgetCloudAgentPicksForTests();
  resetLinkStore();
  resetCloudPreviewPorts();
  setPageChats(undefined);
  setReadAloudState(null);
});

describe("Wave 128 120Hz perf regressions", () => {
  test("cloudAgentPick resolves harness/model/effort without spread churn or redundant clears", () => {
    clearCloudAgentPick();
    holdCloudAgentPick({ harness: "claude", model: "opus", effort: "high", handed: true }, { remember: false });
    expect(cloudAgentPick()).toEqual({ harness: "claude", model: "opus", effort: "high", handed: true });
    dropCloudAgentPickForAdoption();
    expect(cloudAgentPick()).toEqual({ harness: "claude", model: "opus", effort: "high" });
    holdCloudAgentEffort("claude", "max");
    expect(cloudAgentPick()).toEqual({ harness: "claude", model: "opus", effort: "max" });

    const local = localPickForCloud({
      summary: { harness: "claude", model: "sonnet" },
      catalog: [{ id: "claude", family: "anthropic" }],
    });
    expect(local).toEqual({ harness: "claude", model: "sonnet", family: "anthropic" });

    const resolved = resolveCloudPick(
      local,
      [
        {
          id: "claude",
          defaultModel: "opus",
          models: [{ id: "opus", defaultEffort: "medium" }],
        },
      ],
      { harness: "claude" },
    );
    expect(resolved).toEqual({ harness: "claude", model: "opus", effort: "medium" });
    expect(cloudPickShown(local, undefined, { harness: "claude", model: "opus" })).toEqual({
      harness: "claude",
      model: "opus",
    });
  });

  test("cloudPreviewPorts notifies per-view subscribers via COW snapshots", () => {
    let calls = 0;
    let stop2: (() => void) | undefined;
    const stop1 = subscribeCloudPreviewPorts(() => {
      calls += 1;
      stop2?.();
    }, "v1");
    stop2 = subscribeCloudPreviewPorts(() => {
      calls += 1;
    }, "v1");
    setCloudPreviewContext({ machineID: "m1", sessionId: "s1", turnId: "t1", active: true }, "v1");
    expect(
      addCloudPreviewPort({ port: 3000, process: "vite", machineID: "m1", sessionId: "s1", turnId: "t1" }, "v1"),
    ).toBe(true);
    expect(cloudPreviewPorts("v1")).toEqual([{ port: 3000, process: "vite" }]);
    expect(calls).toBeGreaterThanOrEqual(2);
    stop1();
  });

  test("cmuxLinkResolve, linkStore, and readAloud preserve exact behavior", () => {
    const info = cmuxLinkInfo({ kind: "agent", id: "s1", harness: "claude" } as never, undefined, {
      sessionId: "s1",
      name: "Worker",
      host: "peer",
    });
    expect(info).toEqual({ kind: "chat", title: "Worker", sessionId: "s1", host: "peer", harness: "claude" });

    const unsub = subscribeCmuxLinks(() => {});
    setPageChats(undefined);
    unsub();

    seedLinkStore({ sites: { "https://example.com": { title: "Example" } } });
    expect(spokenText("**Hello** [world](https://example.com)")).toBe("Hello world");
    expect(spokenLanguage("Hello world", "en-US")).toBe("en-US");
    const prevWindow = globalThis.window;
    let stopCalls = 0;
    Object.defineProperty(globalThis, "window", {
      configurable: true,
      value: {
        addEventListener() {},
        removeEventListener() {},
        cmuxAcpmuxActions: {
          "readAloud.stop": async () => {
            stopCalls += 1;
          },
        },
      },
    });
    try {
      setReadAloudState({ id: "msg-1" });
      stopReadingAloud();
      expect(stopCalls).toBe(1);
    } finally {
      Object.defineProperty(globalThis, "window", { configurable: true, value: prevWindow });
    }
  });
});
