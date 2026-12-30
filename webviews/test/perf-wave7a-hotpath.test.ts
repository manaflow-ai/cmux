import { describe, expect, test } from "bun:test";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { arrangeMenuRows } from "../src/ui/menuArrange";
import { countsOf, readChangeCounts } from "../src/agent-session/acpmux/session-info/changeCounts";
import { hostPrefs, IconPickerOps } from "../src/pages/icon-picker/host";
import {
  actionableFacts,
  memoryCardState,
  memoryOfferFromRecord,
  memoryRequestFailed,
  memoryRequestStarted,
  settleMemoryOffer,
} from "../src/agent-session/acpmux/conversation/memoryInbox";
import {
  computeModel,
  holdModel,
  isEmpty,
  proposalSentence,
  sortedMembers,
} from "../src/pages/settings/computeAllotment";
import type { AllotmentView, MemberUse } from "../src/pages/settings/ops";
import { alignPaths, droppedPaths, intakeFiles } from "../src/agent-session/acpmux/composer/intakeFiles";
import { ChiefViewsStore } from "../src/pages/chief-views/store";
import type { PageClient } from "../src/pages/shared/pageClient";
import { harnessRows } from "../src/agent-session/acpmux/harnesses/harnessRows";
import {
  configureRunElsewhere,
  resetHostRelays,
  RunElsewhereStore,
} from "../src/agent-session/acpmux/conversation/runElsewhereModel";
import { MessageGroupHover } from "../src/agent-session/acpmux/conversation/MessageGroupHover";
import { GroupHoverLookContext } from "../src/agent-session/acpmux/conversation/messageGroupHoverModel";
import type { IncomingMessage } from "../src/agent-session/acpmux/conversation/incomingMessage";
import { createJumpDockRide } from "../src/agent-session/acpmux/list/jumpDockMotion";
import { MOTION_EASE_OUT, MOTION_MS } from "../src/motion/scale.generated";

describe("Wave 7A runtime hot-path optimizations", () => {
  test("arrangeMenuRows single-pass grouping, destructive hoisting, and iconSlot", () => {
    expect(arrangeMenuRows([])).toEqual([]);
    const arranged = arrangeMenuRows([
      { id: "a", icon: "i1" },
      { id: "d1", destructive: true, separatorBefore: true, icon: "id1" },
      { id: "b", icon: "i2" },
      { id: "c", separatorBefore: true, icon: "i3" },
      { id: "e" },
      { id: "d2", destructive: true, icon: "id2" },
    ]);
    expect(arranged.map((r) => [r.item.id, r.separatorBefore, r.iconSlot])).toEqual([
      ["a", false, true],
      ["b", true, true],
      ["c", true, false],
      ["e", false, false],
      ["d1", true, true],
      ["d2", false, true],
    ]);
    const onlyDestructive = arrangeMenuRows([{ id: "x", destructive: true }]);
    expect(onlyDestructive).toEqual([
      { item: { id: "x", destructive: true }, separatorBefore: false, iconSlot: false },
    ]);
  });

  test("countsOf and readChangeCounts handle fallback and rejected reads", async () => {
    expect(countsOf(null)).toBeUndefined();
    expect(countsOf({ additions: 0, deletions: 0 })).toBeUndefined();
    expect(countsOf({ additions: 3, deletions: 1 })).toEqual({ additions: 3, deletions: 1 });
    expect(countsOf({ additions: 3, deletions: 1, files: ["a.ts", "b.ts"] })).toEqual({
      additions: 3,
      deletions: 1,
      files: 2,
    });
    const scopes: string[] = [];
    const counts = await readChangeCounts(async (scope) => {
      scopes.push(scope);
      if (scope === "uncommitted") throw new Error("boom");
      return { additions: 5, deletions: 2, total_files: 1 };
    });
    expect(scopes).toEqual(["uncommitted", "branch"]);
    expect(counts).toEqual({ additions: 5, deletions: 2, files: 1 });
  });

  test("hostPrefs swallows errors cleanly with hoisted handlers", async () => {
    const calls: string[] = [];
    const client = {
      call: async (op: string) => {
        calls.push(op);
        throw new Error("offline");
      },
      subscribe: async () => () => {},
    } as unknown as PageClient;
    const prefs = hostPrefs(client);
    const loaded = await prefs.load();
    expect(loaded).toEqual({ tone: 0, recents: [] });
    prefs.save(loaded);
    await Promise.resolve();
    expect(calls).toEqual([IconPickerOps.prefsLoad, IconPickerOps.prefsSave]);
  });

  test("memoryInbox single-fact fast paths and dedup", () => {
    const offer = memoryOfferFromRecord({
      offerId: "o1",
      file: "CLAUDE.md",
      facts: ["  use bun ", "use bun", "keep <= 400L", "no fixed waits", "overflow"],
      heading: "Rules",
      created: true,
    });
    expect(offer?.facts).toEqual(["use bun", "keep <= 400L", "no fixed waits"]);
    const busy = memoryRequestStarted(offer!, ["use bun"]);
    expect(busy.busy).toEqual(["use bun"]);
    const busyCard = memoryCardState(busy);
    expect(busyCard.facts.map((f) => f.state)).toEqual(["busy", "pending", "pending"]);
    expect(actionableFacts(busyCard)).toEqual(["keep <= 400L", "no fixed waits"]);

    const failed = memoryRequestFailed(busy, ["use bun"], "disk full");
    expect(failed.busy).toBeUndefined();
    expect(failed.error).toBe("disk full");

    const settled = settleMemoryOffer(failed, { offerId: "o1", accepted: ["use bun"], dismissed: ["keep <= 400L"] });
    const card = memoryCardState(settled);
    expect(card.accepted).toBe(1);
    expect(card.created).toBe(false);
    expect(card.heading).toBeNull();
    expect(card.facts.map((f) => f.state)).toEqual(["accepted", "dismissed", "pending"]);
    expect(card.settled).toBe(false);
  });

  test("computeAllotment indexed loops and sortedMembers fast path", () => {
    const single: MemberUse = {
      member: "u1",
      tier: "standard",
      month_micros: 10_000_000,
      usd14_micros: 5_000_000,
      active_days14: 4,
      over_share14: 0,
      share_micros: 25_000_000,
      rank: 0,
      plan_limit_ms14: 0,
      spare_micros: 0,
    };
    const sortedSingle = sortedMembers([single]);
    expect(sortedSingle).toEqual([single]);
    expect(sortedMembers([])).toEqual([]);

    const view: AllotmentView = {
      as_of: 1_700_000_000,
      hard_cap_micros: 100_000_000,
      allotment: {
        commit_micros: 25_000_000,
        mode: "ask",
        person_hold_seconds: 900,
        auto_max_micros: null,
        tiers: {},
        snoozed_until: null,
        changed_at: 0,
        changed_by: "",
      },
      names: { u1: "Alice" },
      decision: {
        position: "up",
        allot_micros: 50_000_000,
        to_commit_micros: 50_000_000,
        forecast_micros: 60_000_000,
        members: [single],
        reasons: [{ kind: "over", member: "u1", count: 2 }],
        order: ["u1"],
        apply: false,
      },
    };
    expect(isEmpty(view)).toBe(false);
    const hold = holdModel(view);
    expect(hold.seconds).toBe(900);
    expect(hold.options.filter((o) => o.selected).map((o) => o.label)).toEqual(["15 min"]);
    expect(proposalSentence(view, "en-US")).toContain("Alice passed the allotment 2 times");
    const model = computeModel(view, "en-US");
    expect(model.options.length).toBe(3);
    expect(model.reasons.length).toBe(1);
    expect(model.reasons[0]!.accept).toBe("up");
  });

  test("intakeFiles and droppedPaths fast paths", async () => {
    const f1 = new File(["hello"], "a.txt", { type: "text/plain" });
    const f2 = new File(["world"], "b.txt", { type: "text/plain" });
    const aligned = alignPaths([f1, f2], [{ path: "/tmp/b.txt", folder: false }]);
    expect(aligned).toEqual([undefined, { path: "/tmp/b.txt", folder: false }]);

    const res = await intakeFiles([f1, f2], {
      allowImages: true,
      localPaths: async () => [
        { path: "/tmp/a.txt", folder: false },
        { path: "/tmp/b.txt", folder: false },
      ],
    });
    expect(res.attachments.length).toBe(2);

    const dropped = await droppedPaths("drop", [f1], async (_method, params) => {
      expect(params.names).toEqual(["a.txt"]);
      return { items: [{ path: "/tmp/a.txt", folder: false }], dropId: "d1" };
    });
    expect(dropped?.[0]?.path).toBe("/tmp/a.txt");
  });

  test("ChiefViewsStore snapshot fanout and need/refresh short-circuit", async () => {
    const ops: string[] = [];
    const client = {
      call: async (op: string) => {
        ops.push(op);
        if (op.endsWith("agents")) return { agents: [] };
        return {};
      },
      subscribe: async () => () => {},
    } as unknown as PageClient;
    const store = new ChiefViewsStore(client, [{ id: "home", defaultOn: true }], { persist: false });
    let countA = 0;
    let countB = 0;
    const unsubA = store.subscribe(() => {
      countA += 1;
      unsubB();
    });
    const unsubB = store.subscribe(() => {
      countB += 1;
    });
    await store.start();
    expect(countA).toBeGreaterThanOrEqual(1);
    expect(countB).toBe(0);
    store.need(["fleet"]);
    expect(store.getSnapshot().fleet.status).toBe("loading");
    store.refresh(["fleet"]);
    unsubA();
  });

  test("harnessRows avoids empty catalog allocation and checks CHIEF_ROUTES Set", () => {
    const rows = harnessRows(
      {
        provisional: false,
        harnesses: [
          {
            id: "claude",
            name: "Claude Code",
            brand: "claude",
            acpmuxHarness: "claude",
            installed: true,
            pickable: true,
            models: [],
          },
          {
            id: "chief",
            name: "Chief",
            brand: "chief",
            acpmuxHarness: "chief",
            family: "chief",
            installed: true,
            pickable: true,
            models: [],
          },
        ],
      },
      [{ id: "claude-cr", name: "Claude CR", models: [] }],
      {
        claude: { id: "claude", auth: "signedOut", verdict: "installed-signed-out" },
        chief: { id: "chief", auth: "signedIn", verdict: "ready" },
      },
    );
    expect(rows.find((r) => r.harness === "chief")?.status).toBe("ready");
  });

  test("RunElsewhereStore multi-listener snapshot and NONE reuse", () => {
    resetHostRelays();
    const store = new RunElsewhereStore();
    let seen1 = 0;
    let seen2 = 0;
    const u1 = store.subscribe("t1", () => {
      seen1 += 1;
      u2();
    });
    const u2 = store.subscribe("t1", () => {
      seen2 += 1;
    });
    store.set("t1", { phase: "loading" });
    expect(seen1).toBe(1);
    expect(seen2).toBe(0);
    u1();

    let relayHits = 0;
    const ur = store.subscribeRelays(() => {
      relayHits += 1;
    });
    store.hostRefused();
    store.hostRefused();
    expect(relayHits).toBe(1);
    expect(store.relays()).toBe(false);
    ur();
    configureRunElsewhere(true);
    configureRunElsewhere(false);
    resetHostRelays();
  });

  test("MessageGroupHover names look deduplicates in O(N) and caps at GROUP_HOVER_MAX", () => {
    const messages: IncomingMessage[] = [];
    for (let i = 0; i < 8; i += 1) {
      messages.push({
        name: `agent-${i % 6}`,
        text: `hello ${i}`,
        raw: `hello ${i}`,
        msgId: `m${i}`,
        sessionId: "s1",
      });
    }
    const dom = new JSDOM("<!doctype html><html><body></body></html>");
    const scope = globalThis as Record<string, unknown>;
    const prevWindow = scope.window;
    const prevDocument = scope.document;
    const prevHTMLElement = scope.HTMLElement;
    const prevActEnv = scope.IS_REACT_ACT_ENVIRONMENT;
    scope.window = dom.window;
    scope.document = dom.window.document;
    scope.HTMLElement = dom.window.HTMLElement;
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    try {
      const host = dom.window.document.createElement("div");
      dom.window.document.body.appendChild(host);
      const root = createRoot(host);
      act(() => {
        root.render(
          createElement(
            GroupHoverLookContext.Provider,
            { value: "names" },
            createElement(MessageGroupHover, { list: { messages, total: 8 } }),
          ),
        );
      });
      const text = host.textContent ?? "";
      expect(text).toContain("agent-0");
      expect(text).toContain("agent-4");
      expect(text).not.toContain("agent-5");
      expect(text).toContain("1");
      act(() => {
        root.unmount();
      });
      host.remove();
    } finally {
      dom.window.close();
      if (prevWindow === undefined) delete scope.window;
      else scope.window = prevWindow;
      if (prevDocument === undefined) delete scope.document;
      else scope.document = prevDocument;
      if (prevHTMLElement === undefined) delete scope.HTMLElement;
      else scope.HTMLElement = prevHTMLElement;
      if (prevActEnv === undefined) delete scope.IS_REACT_ACT_ENVIRONMENT;
      else scope.IS_REACT_ACT_ENVIRONMENT = prevActEnv;
    }
  });

  test("createJumpDockRide single-button cancel and settleDeferred fast path", () => {
    let cancelCount = 0;
    const fakeAnim = {
      startTime: 0,
      playState: "running",
      addEventListener: () => {},
      cancel: () => {
        cancelCount += 1;
      },
    } as unknown as Animation;
    const button = {
      isConnected: true,
      getBoundingClientRect: () => ({ top: 100 }),
      animate: () => fakeAnim,
    } as unknown as HTMLElement;
    const fakeStage = {
      querySelectorAll: () => [button],
    } as unknown as HTMLElement;
    const fakeView = { parentElement: fakeStage } as unknown as HTMLElement;
    const ride = createJumpDockRide(() => fakeView);
    ride.rideDeferred({ duration: MOTION_MS.quick, easing: MOTION_EASE_OUT, animation: fakeAnim } as never, 24);
    let measured = false;
    ride.settleDeferred(
      () => {
        measured = true;
      },
      undefined,
      false,
    );
    expect(measured).toBe(true);
    expect(cancelCount).toBe(1);
    ride.cancel();
    expect(cancelCount).toBe(1);
  });
});
