import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { setChipHost } from "../src/agent-session/acpmux/chips/host";
import {
  MAX_WEB_GRANTED_MEDIA,
  forgetWebGranted,
  loadPlayableMedia,
  resetWebGrantedForTest,
  touchWebGranted,
  webGranted,
} from "../src/agent-session/acpmux/chips/replyMediaModel";
import {
  MAX_PLAN_SCOPE_SESSIONS,
  approvePlan,
  currentPlanScopeDrift,
  dismissPlanScopeDrift,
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
  offerWorktree,
  offerWorktreeStats,
  releaseOfferWorktree,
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
  resetWebGrantedForTest();
  resetPlanScopeDriftForTest();
  resetScrollAnchorWritesForTest();
  resetOfferWorktreeForTest();
  resetIconMaskCacheForTest();
  resetAgentBrandMaskCacheForTest();
  setNativeHost(undefined);
});

describe("webviews module map LRU bounds (wave 9)", () => {
  test("replyMediaModel bounds auto-loaded grants via O(1) LRU, refreshes recency on touch, and never evicts click-loaded grants", async () => {
    let calls = 0;
    setChipHost((_method, params) => {
      calls += 1;
      const src = String((params as { src?: string }).src ?? "");
      return Promise.resolve({ src: `cmux-page://cmux.agent/__media/${encodeURIComponent(src)}` });
    });

    // Click-loaded media (auto = false) must never be evicted by subsequent auto-loads.
    const clicked = "https://example.com/clicked.mp4";
    const clickedUrl = await loadPlayableMedia(clicked, false);
    expect(clickedUrl).toContain("__media/");

    // Auto-loaded media (auto = true) is bounded by MAX_WEB_GRANTED_MEDIA and respects touchWebGranted.
    const hotAuto = "https://example.com/hot-auto.mp4";
    const hotAutoUrl = await loadPlayableMedia(hotAuto, true);
    for (let i = 0; i < MAX_WEB_GRANTED_MEDIA + 30; i += 1) {
      if (i === MAX_WEB_GRANTED_MEDIA - 5) {
        touchWebGranted(hotAuto);
      }
      await loadPlayableMedia(`https://example.com/v-${i}.mp4`, true);
    }

    // 1 click-loaded grant + at most MAX_WEB_GRANTED_MEDIA auto-loaded grants
    expect(webGranted.size).toBe(MAX_WEB_GRANTED_MEDIA + 1);
    expect(webGranted.get(clicked)).toBe(clickedUrl);
    const before = calls;
    expect(await loadPlayableMedia(hotAuto, true)).toBe(hotAutoUrl);
    expect(calls).toBe(before);

    forgetWebGranted(clicked);
    expect(webGranted.has(clicked)).toBe(false);
  });

  test("planScopeDriftStore bounds settled sessions in O(1) without rescanning or evicting active drift banners", () => {
    // Plant 150 active unresolved drift banners (exceeds MAX_PLAN_SCOPE_SESSIONS) to prove O(1) settled-only eviction.
    for (let i = 0; i < MAX_PLAN_SCOPE_SESSIONS + 86; i += 1) {
      const id = `active-drift-${i}`;
      approvePlan(id, "Edit `src/auth/login.ts` only.");
      const drift = observePlanEdit(id, ["billing/charge.ts"]);
      expect(drift?.area).toBe("billing/");
    }

    for (let i = 0; i < MAX_PLAN_SCOPE_SESSIONS + 30; i += 1) {
      approvePlan(`settled-${i}`, "Edit `src/a.ts`.");
      rememberPlanEdit(`pending-${i}`, ["src/other.ts"]);
    }

    const stats = planScopeDriftStats();
    expect(stats.settledStates).toBe(MAX_PLAN_SCOPE_SESSIONS);
    expect(stats.pendingEdits).toBe(MAX_PLAN_SCOPE_SESSIONS);
    expect(currentPlanScopeDrift("active-drift-0")?.area).toBe("billing/");

    // Dismissing an active drift moves it into the settled LRU and immediately caps settledStates.
    dismissPlanScopeDrift("active-drift-0");
    expect(planScopeDriftStats().settledStates).toBe(MAX_PLAN_SCOPE_SESSIONS);
  });

  test("scrollAnchorHost bounds settled writes in O(1) while preserving in-flight and failed writes", async () => {
    const releasePending: Array<() => void> = [];
    setNativeHost((_method, params) => {
      const sessionId = String((params as { sessionId?: string }).sessionId ?? "");
      if (sessionId.startsWith("in-flight-")) {
        return new Promise<void>((resolve) => {
          releasePending.push(resolve);
        });
      }
      if (sessionId.startsWith("failed-")) {
        return Promise.reject(new Error("offline"));
      }
      return Promise.resolve();
    });

    // Plant >MAX_SCROLL_ANCHOR_WRITES protected writes so settled eviction stays O(1) via settledAnchorWrites.
    for (let i = 0; i < 80; i += 1) {
      postScrollAnchor(`in-flight-${i}`, { rowId: "r1", offset: i });
      postScrollAnchor(`failed-${i}`, { rowId: "r2", offset: i });
    }

    for (let i = 0; i < MAX_SCROLL_ANCHOR_WRITES + 40; i += 1) {
      postScrollAnchor(`settled-${i}`, { rowId: `r-${i}`, offset: i });
    }
    await Promise.resolve();
    await Promise.resolve();

    const stats = scrollAnchorWritesStats();
    expect(stats.settled).toBe(MAX_SCROLL_ANCHOR_WRITES);
    expect(stats.entries).toBe(160 + MAX_SCROLL_ANCHOR_WRITES);

    // Releasing in-flight writes settles them cleanly into the bounded settled LRU.
    for (const release of releasePending) release();
    await Promise.resolve();
    await Promise.resolve();
    expect(scrollAnchorWritesStats().settled).toBe(MAX_SCROLL_ANCHOR_WRITES);
    expect(scrollAnchorWritesStats().entries).toBe(80 + MAX_SCROLL_ANCHOR_WRITES);
  });

  test("offerWorktree preserves failed offers for retries and releases entries once accepted or dismissed", async () => {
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

    // A failed offer keeps its worktree even after >64 subsequent offers are started and released.
    const failedPath = await offerWorktree(callNative, mkOffer("failed-offer"));
    for (let i = 0; i < 80; i += 1) {
      const id = `started-${i}`;
      await offerWorktree(callNative, mkOffer(id));
      releaseOfferWorktree(id);
    }

    expect(offerWorktreeStats().entries).toBe(1);
    const before = calls;
    expect(await offerWorktree(callNative, mkOffer("failed-offer"))).toBe(failedPath);
    expect(calls).toBe(before);

    releaseOfferWorktree("failed-offer");
    expect(offerWorktreeStats().entries).toBe(0);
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
