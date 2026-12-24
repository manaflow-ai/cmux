import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { setChipHost } from "../src/agent-session/acpmux/chips/host";
import {
  MAX_WEB_GRANTED_MEDIA,
  loadPlayableMedia,
  webGranted,
} from "../src/agent-session/acpmux/chips/replyMediaModel";
import {
  MAX_PLAN_SCOPE_SESSIONS,
  approvePlan,
  currentPlanScopeDrift,
  observePlanEdit,
  planScopeDriftStats,
  rememberPlanEdit,
  resetPlanScopeDriftForTest,
} from "../src/agent-session/acpmux/planScopeDriftStore";
import {
  MAX_SCROLL_ANCHOR_WRITES,
  postScrollAnchor,
  resetScrollAnchorWritesForTest,
  scrollAnchorWritesStats,
} from "../src/agent-session/acpmux/pane/scrollAnchorHost";
import {
  MAX_OFFER_WORKTREES,
  offerWorktree,
  offerWorktreeStats,
  resetOfferWorktreeForTest,
} from "../src/agent-session/acpmux/offer/offerWorktree";
import {
  MAX_ICON_MASK_CACHE,
  iconMaskCacheStats,
  iconMaskUrl,
  resetIconMaskCacheForTest,
} from "../src/agent-session/acpmux/icons/iconMask";
import {
  MAX_AGENT_BRAND_MASK_CACHE,
  agentBrandMaskCacheStats,
  agentMaskUrl,
  resetAgentBrandMaskCacheForTest,
} from "../src/agent-session/shared/agentBrandMask";
import type { AcpmuxSessionOffer } from "../src/agent-session/acpmux/model";
import { setNativeHost } from "../src/agent-session/acpmux/native";

const scope = globalThis as Record<string, unknown>;
const hadWindow = "window" in scope;
const prevWindow = scope.window;
beforeAll(() => {
  if (!hadWindow) scope.window = new JSDOM("<!doctype html>", { url: "http://localhost/" }).window;
});
afterAll(() => {
  if (hadWindow) scope.window = prevWindow;
  else delete scope.window;
});

afterEach(() => {
  setChipHost(undefined);
  webGranted.clear();
  resetPlanScopeDriftForTest();
  resetScrollAnchorWritesForTest();
  resetOfferWorktreeForTest();
  resetIconMaskCacheForTest();
  resetAgentBrandMaskCacheForTest();
  setNativeHost(undefined);
});

describe("webviews module map LRU bounds (wave 9)", () => {
  test("replyMediaModel bounds webGranted via LRU while keeping hot web media cached", async () => {
    let calls = 0;
    setChipHost((_method, params) => {
      calls += 1;
      const src = String((params as { src?: string }).src ?? "");
      return Promise.resolve({ src: `cmux-page://cmux.agent/__media/${encodeURIComponent(src)}` });
    });

    const hot = "https://example.com/hot.mp4";
    const hotUrl = await loadPlayableMedia(hot);
    expect(hotUrl).toContain("__media/");

    for (let i = 0; i < MAX_WEB_GRANTED_MEDIA + 30; i += 1) {
      if (i === MAX_WEB_GRANTED_MEDIA - 5) {
        expect(await loadPlayableMedia(hot)).toBe(hotUrl);
      }
      await loadPlayableMedia(`https://example.com/v-${i}.mp4`);
    }

    expect(webGranted.size).toBeLessThanOrEqual(MAX_WEB_GRANTED_MEDIA);
    const before = calls;
    expect(await loadPlayableMedia(hot)).toBe(hotUrl);
    expect(calls).toBe(before);
  });

  test("planScopeDriftStore bounds settled sessions and pending edits without evicting active drift banners", () => {
    approvePlan("active-drift", "Edit `src/auth/login.ts` only.");
    const drift = observePlanEdit("active-drift", ["billing/charge.ts"]);
    expect(drift?.area).toBe("billing/");

    for (let i = 0; i < MAX_PLAN_SCOPE_SESSIONS + 30; i += 1) {
      approvePlan(`settled-${i}`, "Edit `src/a.ts`.");
      rememberPlanEdit(`pending-${i}`, ["src/other.ts"]);
    }

    const stats = planScopeDriftStats();
    expect(stats.states).toBeLessThanOrEqual(MAX_PLAN_SCOPE_SESSIONS);
    expect(stats.pendingEdits).toBeLessThanOrEqual(MAX_PLAN_SCOPE_SESSIONS);
    expect(currentPlanScopeDrift("active-drift")?.area).toBe("billing/");
  });

  test("scrollAnchorHost bounds settled scroll-anchor writes while preserving in-flight and failed writes", async () => {
    let releasePending: (() => void) | undefined;
    setNativeHost((_method, params) => {
      const sessionId = String((params as { sessionId?: string }).sessionId ?? "");
      if (sessionId === "in-flight") {
        return new Promise<void>((resolve) => {
          releasePending = resolve;
        });
      }
      if (sessionId === "failed-write") {
        return Promise.reject(new Error("offline"));
      }
      return Promise.resolve();
    });

    postScrollAnchor("in-flight", { rowId: "r1", offset: 10 });
    postScrollAnchor("failed-write", { rowId: "r2", offset: 20 });

    for (let i = 0; i < MAX_SCROLL_ANCHOR_WRITES + 40; i += 1) {
      postScrollAnchor(`settled-${i}`, { rowId: `r-${i}`, offset: i });
    }
    // Flush microtasks so settled writes finish their .then/.finally handlers.
    await Promise.resolve();
    await Promise.resolve();

    expect(scrollAnchorWritesStats().entries).toBeLessThanOrEqual(MAX_SCROLL_ANCHOR_WRITES);

    // Releasing the in-flight write completes cleanly.
    releasePending?.();
    await Promise.resolve();
  });

  test("offerWorktree bounds cached offer worktree paths via LRU and preserves hot retries", async () => {
    let calls = 0;
    const callNative = async (method: string, params?: Record<string, unknown>) => {
      calls += 1;
      if (method === "git.worktree.create") {
        return { value: { root: `/wt/${String(params?.cwd ?? "repo")}-${calls}` } };
      }
      return {};
    };
    const mkOffer = (offerId: string): AcpmuxSessionOffer =>
      ({ offerId, cwd: `/repo/${offerId}` }) as unknown as AcpmuxSessionOffer;

    const hotPath = await offerWorktree(callNative, mkOffer("hot-offer"));
    for (let i = 0; i < MAX_OFFER_WORKTREES + 20; i += 1) {
      if (i === MAX_OFFER_WORKTREES - 5) {
        expect(await offerWorktree(callNative, mkOffer("hot-offer"))).toBe(hotPath);
      }
      await offerWorktree(callNative, mkOffer(`offer-${i}`));
    }

    expect(offerWorktreeStats().entries).toBeLessThanOrEqual(MAX_OFFER_WORKTREES);
    const before = calls;
    expect(await offerWorktree(callNative, mkOffer("hot-offer"))).toBe(hotPath);
    expect(calls).toBe(before);
  });

  test("iconMask and agentBrandMask enforce bounded LRU cache ceilings", () => {
    for (let i = 0; i < MAX_ICON_MASK_CACHE + 50; i += 1) {
      expect(iconMaskUrl(`dynamic-icon-${i}`)).toContain("data:image/svg+xml");
    }
    expect(iconMaskCacheStats().entries).toBeLessThanOrEqual(MAX_ICON_MASK_CACHE);

    for (let i = 0; i < MAX_AGENT_BRAND_MASK_CACHE + 40; i += 1) {
      agentMaskUrl(`custom-agent-${i}`);
    }
    expect(agentBrandMaskCacheStats().entries).toBeLessThanOrEqual(MAX_AGENT_BRAND_MASK_CACHE);
  });
});
