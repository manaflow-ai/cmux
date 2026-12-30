// l10n-allow-file: unit test fixtures for runtime perf wave #2be.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { approvedPlanClosed, rememberApprovedPlanClosed } from "../src/agent-session/acpmux/approvedPlan";
import { applyRowPatch, ChatDeltas } from "../src/agent-session/acpmux/chatDeltas";
import { blockWrapOf, fileBlockKind, setBlockWrap } from "../src/agent-session/acpmux/conversation/blockWrap";
import { recapDismissed, rememberRecapDismissed } from "../src/agent-session/acpmux/conversation/recapDismissed";
import { isTakenOver, managedBy, managerDrivingUntil, takeOverManaged } from "../src/agent-session/acpmux/managedBy";
import {
  newChatModeFor,
  rememberNewChatMode,
  resetNewChatModesForTests,
  seedNewChatModes,
} from "../src/agent-session/acpmux/newChatMode";
import { GuestPrompts } from "../src/agent-session/guest/guestPrompts";
import { ChiefViewsStore, defaultLayout, LAYOUT_KEY } from "../src/pages/chief-views/store";
import { IncludedModelsView } from "../src/pages/settings/components/IncludedModelsSection";
import {
  getAccountEmails,
  getAccountLabels,
  rememberAccountEmails,
  setAccountLabel,
} from "../src/pages/shared/accountLabels";
import { teardownDom } from "./support/domTeardown";

function makeDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
    virtualConsole: new VirtualConsole(),
  });
  const scope = globalThis as Record<string, unknown>;
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    Event: dom.window.Event,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved: Array<[string, boolean, unknown]> = [];
  for (const key of Object.keys(replacements)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = replacements[key];
  }
  return { dom, scope, saved };
}

let activeDom: ReturnType<typeof makeDom> | undefined;

afterEach(async () => {
  resetNewChatModesForTests();
  if (!activeDom) return;
  const { dom, scope, saved } = activeDom;
  activeDom = undefined;
  await teardownDom(saved, { window: dom.window, scope });
});

describe("chatDeltas hot-path patch and chunk decoding", () => {
  test("applyRowPatch merges nested fields, removes nulls, and splices cleanly", () => {
    expect(applyRowPatch([1, 2, 3, 4], { $splice: [1, 2, [9, 10]] })).toEqual([2, 3, 9, 10]);
    expect(applyRowPatch({ a: 1, b: 2 }, { b: null, c: 3 })).toEqual({ a: 1, c: 3 });
  });

  test("strips template prev once and emits removed fields as explicit null on session_patch", () => {
    const deltas = new ChatDeltas();
    const first = deltas.decode({
      method: "_acpmux/event",
      params: {
        chunkRef: 7,
        sessionId: "s1",
        seq: 1,
        at: 100,
        prev: 0,
        msg: { params: { update: { content: { text: "hel" } } } },
      },
    }) as { params: Record<string, unknown> };
    expect(first.params.prev).toBe(0);

    const chunk = deltas.decode({
      method: "_acpmux/chunk",
      params: { ref: 7, seq: 2, dt: 5, text: "lo" },
    }) as unknown as {
      params: { seq: number; at: number; prev?: number; msg: { params: { update: { content: { text: string } } } } };
    };
    expect(chunk.params.seq).toBe(2);
    expect(chunk.params.at).toBe(105);
    expect("prev" in chunk.params).toBe(false);
    expect(chunk.params.msg.params.update.content.text).toBe("lo");

    deltas.decode({
      method: "_acpmux/session_changed",
      params: { sessionId: "s1", rowSeq: 1, session: { sessionId: "s1", watching: true, name: "A" } },
    });
    const patched = deltas.decode({
      method: "_acpmux/session_patch",
      params: { sessionId: "s1", baseRowSeq: 1, rowSeq: 2, patch: { watching: null, name: "B" } },
    }) as unknown as { params: { session: Record<string, unknown> } };
    expect(patched.params.session).toEqual({ sessionId: "s1", watching: null, name: "B" });
  });
});

describe("GuestPrompts batched snapshot and no-op retry", () => {
  test("snapshot applies multiple states with a single storage write and single listener notify", () => {
    const map = new Map<string, string>();
    let writes = 0;
    const storage: Storage = {
      get length() {
        return map.size;
      },
      clear: () => map.clear(),
      key: (i) => [...map.keys()][i] ?? null,
      getItem: (k) => map.get(k) ?? null,
      setItem: (k, v) => {
        writes += 1;
        map.set(k, v);
      },
      removeItem: (k) => map.delete(k),
    };
    let seq = 1;
    const prompts = new GuestPrompts("sh1", storage, (bytes) => {
      bytes.fill(seq++);
      return bytes;
    });
    const p1 = prompts.add("one");
    const p2 = prompts.add("two");
    const p3 = prompts.add("three");
    writes = 0;
    let notifications = 0;
    prompts.subscribe(() => {
      notifications += 1;
    });

    prompts.snapshot([
      { client_id: p1.clientId, state: "held" },
      { client_id: p2.clientId, state: "approved" },
      { client_id: p3.clientId, state: "refused", reason: "full" },
    ]);
    expect(writes).toBe(1);
    expect(notifications).toBe(1);
    expect(prompts.held()).toEqual([p1.clientId]);

    // Retrying a non-refused prompt is a complete no-op.
    prompts.retry(p2.clientId);
    expect(writes).toBe(1);
    expect(notifications).toBe(1);
  });
});

describe("IncludedModelsView, newChatMode, ChiefViewsStore, blockWrap, managedBy, accountLabels, dismissal caches", () => {
  test("IncludedModelsView aggregates providers with O(1) retained Set lookup", async () => {
    activeDom = makeDom();
    const { dom } = activeDom;
    const container = dom.window.document.getElementById("root")!;
    const root = createRoot(container);
    await act(async () => {
      root.render(
        <IncludedModelsView
          tiers={
            {
              tier: "zdr",
              offer: [
                { provider: "Beta", model: "m-b", rank: 2, tier: "zdr" },
                { provider: "Alpha", model: "m-a1", rank: 1, tier: "zdr" },
                { provider: "alpha", model: "m-a2", rank: 3, tier: "zdr" },
              ],
              retention: {
                available: true,
                active: true,
                free: false,
                providers: ["Alpha"],
                models: [{ id: "m-a2", name: "A2" }],
                team_required: false,
                team_enabled: true,
                can_manage_team: false,
              },
            } as never
          }
          onZdr={() => {}}
          onTeam={() => {}}
        />,
      );
    });
    const rows = Array.from(container.querySelectorAll("[data-included-model]"));
    expect(rows.map((el) => el.getAttribute("data-included-model"))).toEqual(["alpha", "beta"]);
    expect(rows[0]?.querySelector("[data-included-model-tier]")?.getAttribute("data-included-model-tier")).toBe(
      "retained",
    );
    expect(rows[1]?.querySelector("[data-included-model-tier]")?.getAttribute("data-included-model-tier")).toBe("zdr");
    await act(async () => {
      root.unmount();
    });
  });

  test("newChatMode, ChiefViewsStore, blockWrap, managedBy, accountLabels, and dismissal caches preserve semantics", () => {
    activeDom = makeDom();
    const { dom } = activeDom;

    rememberNewChatMode("local", "claude", "auto");
    seedNewChatModes({ local: { claude: "ask", codex: "full" }, cloud: { claude: "bypass" } });
    expect(newChatModeFor("local", "claude")).toBe("auto");
    expect(newChatModeFor("local", "codex")).toBe("full");
    expect(newChatModeFor("cloud", "claude")).toBe("bypass");

    const views = [
      { id: "agents", defaultOn: true },
      { id: "fleet", defaultOn: false },
      { id: "landing", defaultOn: true },
    ];
    expect(defaultLayout(views)).toEqual({ enabled: ["agents", "landing"], main: "agents" });
    dom.window.localStorage.setItem(
      LAYOUT_KEY,
      JSON.stringify({
        enabled: ["landing", "fleet", "unknown"],
        main: "fleet",
        side: { id: "landing", placement: "split" },
      }),
    );
    const store = new ChiefViewsStore(null, views);
    expect(store.getSnapshot().layout).toEqual({
      enabled: ["fleet", "landing"],
      main: "fleet",
      side: { id: "landing", placement: "split" },
    });

    expect(fileBlockKind("docs/README.md")).toBe("prose");
    expect(fileBlockKind("src/index.ts")).toBe("code");
    setBlockWrap("code", true);
    expect(blockWrapOf("code")).toBe(true);

    const mgr = managedBy("child", [
      { sessionId: "parent", displayTitle: "Boss", name: "BossFull", shortName: "BossShort" },
      { sessionId: "child", startedBy: "parent" },
    ]);
    expect(mgr).toEqual({ kind: "agent", name: "Boss", sessionId: "parent", signs: ["BossFull", "BossShort"] });
    const until = managerDrivingUntil(mgr, [
      { kind: "user", at: 100 },
      {
        kind: "user",
        at: 200,
        incoming: { kind: "message", message: { fromPerson: false, name: "BossShort" } as never },
      },
    ]);
    expect(until).toBe(200 + 10 * 60_000);
    takeOverManaged("child", dom.window.localStorage);
    takeOverManaged("child", dom.window.localStorage);
    expect(isTakenOver("child", dom.window.localStorage)).toBe(true);

    setAccountLabel("acc-1", "Work");
    const snap1 = getAccountLabels();
    setAccountLabel("acc-1", "Work");
    expect(getAccountLabels()).toBe(snap1);
    rememberAccountEmails({ "acc-1": "a@example.com" });
    const emailSnap1 = getAccountEmails();
    rememberAccountEmails({ "acc-1": "a@example.com" });
    expect(getAccountEmails()).toBe(emailSnap1);

    rememberRecapDismissed("chat:1");
    rememberRecapDismissed("chat:1");
    expect(recapDismissed("chat:1")).toBe(true);
    rememberApprovedPlanClosed("chat:p1");
    rememberApprovedPlanClosed("chat:p1");
    expect(approvedPlanClosed("chat:p1")).toBe(true);
  });
});
