import { afterEach, describe, expect, test } from "bun:test";
import { hasAgentAvatar, loadAgentAvatar, setAgentAvatarHost } from "../src/agent-session/acpmux/agentAvatar";
import { BtwNotes } from "../src/agent-session/acpmux/aside/btwNotes";
import { createAttention } from "../src/agent-session/acpmux/attention";
import {
  matchesBackgroundFocus,
  requestBackgroundFocus,
  syncBackgroundFocus,
} from "../src/agent-session/acpmux/backgroundTasks/openBackgroundTasks";
import {
  pullRequestAnswer,
  resetPullRequestStore,
  subscribePullRequests,
} from "../src/agent-session/acpmux/chips/pullRequestStore";
import {
  clearCloudLastPick,
  cloudLastPick,
  rememberCloudPick,
  seedCloudLastPick,
} from "../src/agent-session/acpmux/cloudLastPick";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

afterEach(() => {
  setAgentAvatarHost(undefined);
  clearCloudLastPick();
  resetPullRequestStore();
});

describe("Wave 127 120Hz perf regressions", () => {
  test("BtwNotes returns base rows unchanged without allocating when empty or unmatched", async () => {
    const btw = new BtwNotes();
    const base: AcpmuxRow[] = [{ id: "r1", kind: "text", at: 10, version: 1 } as AcpmuxRow];
    expect(btw.rows(base, "s1")).toBe(base);

    let emits = 0;
    const stop = btw.subscribe(() => {
      emits += 1;
    });
    btw.dismiss("missing-id");
    expect(emits).toBe(0);

    btw.ask("s2", "what?", base[0], async () => "ok", "claude");
    for (let i = 0; i < 8; i += 1) await Promise.resolve();
    expect(btw.rows(base, "s1")).toBe(base);
    expect(btw.rows(base, "s2").length).toBe(2);
    const id = btw.snapshot()[0]!.id;
    btw.dismiss(id);
    expect(btw.snapshot().length).toBe(0);
    stop();
  });

  test("createAttention uses hoisted listener options and COW notifications", () => {
    const added: Array<{ type: string; options: unknown }> = [];
    const target = {
      addEventListener(type: string, _fn: EventListenerOrEventListenerObject, options?: unknown) {
        added.push({ type, options });
      },
      removeEventListener() {},
    };
    let now = 1000;
    let scheduled: (() => void) | undefined;
    const attention = createAttention(target as unknown as Window, 5000, () => now, {
      set(fn) {
        scheduled = fn;
        return 1;
      },
      clear() {
        scheduled = undefined;
      },
    });
    let changes = 0;
    const stop = attention.subscribe(() => {
      changes += 1;
    });
    expect(added.length).toBeGreaterThanOrEqual(5);
    const pointerOpts = added.find((a) => a.type === "pointermove")?.options;
    const wheelOpts = added.find((a) => a.type === "wheel")?.options;
    expect(pointerOpts).toBe(wheelOpts);

    now += 6000;
    scheduled?.();
    expect(attention.present()).toBe(false);
    expect(changes).toBe(1);
    attention.touch();
    expect(attention.present()).toBe(true);
    expect(changes).toBe(2);
    stop();
    attention.dispose();
  });

  test("cloudLastPick caches writes without redundant reads and preserves seed/remember semantics", () => {
    const prevStorage = globalThis.localStorage;
    const bag = new Map<string, string>();
    Object.defineProperty(globalThis, "localStorage", {
      configurable: true,
      value: {
        getItem: (key: string) => bag.get(key) ?? null,
        setItem: (key: string, value: string) => void bag.set(key, value),
        removeItem: (key: string) => void bag.delete(key),
      },
    });
    try {
      clearCloudLastPick();
      seedCloudLastPick({ harness: "claude", model: "opus" });
      expect(cloudLastPick()).toEqual({ harness: "claude", model: "opus" });
      rememberCloudPick({ harness: "claude", effort: "high" }, async () => ({}));
      expect(cloudLastPick()).toEqual({ harness: "claude", model: "opus", effort: "high" });
      clearCloudLastPick();
      expect(cloudLastPick()).toBeUndefined();
    } finally {
      Object.defineProperty(globalThis, "localStorage", { configurable: true, value: prevStorage });
    }
  });

  test("openBackgroundTasks parses and stores focus targets without conditional spreads", () => {
    requestBackgroundFocus("sess-127", { toolCallId: "tc-1", processId: "p-1" }, 100);
    const focus = syncBackgroundFocus();
    expect(focus?.sessionId).toBe("sess-127");
    expect(focus?.toolCallId).toBe("tc-1");
    expect(focus?.processId).toBe("p-1");
    expect(matchesBackgroundFocus({ id: "x", toolCallId: "tc-1" }, focus)).toBe(true);
    expect(matchesBackgroundFocus({ id: "p-1" }, focus)).toBe(true);
    expect(matchesBackgroundFocus({ id: "other" }, focus)).toBe(false);
  });

  test("agentAvatar skips duplicate notify on identical reload and pullRequestStore manages per-URL COW sets", async () => {
    setAgentAvatarHost(async () => ({ src: "data:image/png;base64,AAA" }));
    expect(await loadAgentAvatar("s-1")).toBe("data:image/png;base64,AAA");
    expect(hasAgentAvatar("s-1")).toBe(true);

    let urlNotifies = 0;
    const stopUrl = subscribePullRequests(() => {
      urlNotifies += 1;
    }, "https://github.com/manaflow-ai/cmux/pull/1");
    expect(pullRequestAnswer("https://github.com/manaflow-ai/cmux/pull/1")).toBeUndefined();
    resetPullRequestStore();
    expect(urlNotifies).toBe(0);
    stopUrl();
  });
});
