import { describe, expect, test } from "bun:test";
import { idleProbe, postsBetween, pushKey } from "../src/agent-session/acpmux/idleProbe";

describe("Wave 143 120Hz perf optimizations", () => {
  test("idleProbe postsBetween computes positive deltas via direct property iteration", () => {
    const before = { "session/update": 4, "pane/focus": 2 };
    const after = { "session/update": 7, "pane/focus": 2, "pane/resize": 3 };
    const delta = postsBetween(before, after);
    expect([...delta.entries()]).toEqual([
      ["session/update", { count: 3, sample: "" }],
      ["pane/resize", { count: 3, sample: "" }],
    ]);
  });

  test("idleProbe pushKey classifies session updates, methods, replies, and malformed frames", () => {
    expect(pushKey(JSON.stringify({ method: "session/update", params: { update: { sessionUpdate: "chunk" } } }))).toBe(
      "session/update chunk",
    );
    expect(pushKey(JSON.stringify({ method: "pane/focus" }))).toBe("pane/focus");
    expect(pushKey(JSON.stringify({ id: 1, result: true }))).toBe("reply");
    expect(pushKey("not-json")).toBe("?");
  });

  test("idleProbe caps materialized animations at 20 while counting all running animations and skipping extra getKeyframes calls", async () => {
    let keyframeReads = 0;
    const fakeAnimations: unknown[] = [];
    for (let i = 0; i < 28; i += 1) {
      const paused = i === 2 || i === 10 || i === 24;
      fakeAnimations.push({
        playState: paused ? "paused" : "running",
        animationName: `anim-${i}`,
        effect: {
          target: null,
          getKeyframes: () => {
            keyframeReads += 1;
            return [{ opacity: "0", offset: 0, easing: "linear", transform: "scale(1)" }];
          },
        },
      });
    }

    const scope = globalThis as Record<string, unknown>;
    const saved = (["window", "document", "MutationObserver", "PerformanceObserver"] as const).map(
      (k) => [k, k in scope, scope[k]] as const,
    );
    try {
      const fakeWindow = {
        requestAnimationFrame: () => 0,
        setTimeout: (fn: () => void) => {
          queueMicrotask(fn);
          return 0;
        },
        setInterval: () => 0,
      };
      const fakeDocument = {
        documentElement: {},
        visibilityState: "visible",
        hasFocus: () => true,
        getAnimations: () => fakeAnimations,
      };
      class FakeMutationObserver {
        observe() {}
        disconnect() {}
      }
      scope.window = fakeWindow;
      scope.document = fakeDocument;
      scope.MutationObserver = FakeMutationObserver;
      scope.PerformanceObserver = undefined;

      const report = (await idleProbe({ ms: 100 })) as {
        animations: { name: string; properties: string[] }[];
        animation_count: number;
      };

      expect(report.animation_count).toBe(25);
      expect(report.animations.length).toBe(20);
      expect(keyframeReads).toBe(20);
      expect(report.animations[0]?.properties).toEqual(["opacity", "transform"]);
      expect(report.animations[0]?.name).toBe("anim-0");
      expect(report.animations[19]?.name).toBe("anim-21");
    } finally {
      for (const [key, existed, value] of saved) {
        if (existed) scope[key] = value;
        else delete scope[key];
      }
    }
  });
});
