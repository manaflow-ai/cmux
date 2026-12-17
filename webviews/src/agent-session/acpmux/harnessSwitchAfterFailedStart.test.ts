// A pick after a failed start moves the switch to the pick (Leo Int 2026-12-08: Claude, then Codex, whose
// start the pane refused, then Antigravity's Gemini 4 Neon). Leo: "often we're not reflecting the state? ...
// i only expect changes to be atomic."
import { expect, test } from "bun:test";
import { HarnessSwitch, applySwitch, type SwitchPort } from "./harnessSwitch";
import type { AcpmuxSnapshot } from "./model";

function snap(sessionId: string | undefined, harness = "claude"): AcpmuxSnapshot {
  return {
    rows: [],
    catalog: [
      { id: "claude", name: "Claude Code", models: [] },
      { id: "codex", name: "Codex", models: [] },
      { id: "antigravity", name: "Antigravity", models: [] },
    ],
    sessions: [],
    queue: [],
    isWorking: false,
    ...(sessionId ? { sessionId, summary: { sessionId, harness, turnCount: 0 } } : {}),
  } as unknown as AcpmuxSnapshot;
}

test("a pick after a refused start draws the pick, then runs it", async () => {
  let shown: string | undefined = "a";
  let shownHarness = "claude";
  const port: SwitchPort = {
    turnRunning: () => false,
    shown: () => (shown ? { sessionId: shown, harness: "claude", empty: true } : undefined),
    create: async (harness: string) => {
      if (harness === "codex")
        throw Object.assign(new Error("This folder is outside the folders this pane may use"), {
          code: -32000,
          data: { code: "transport.path_outside_roots" },
        });
      return "g1";
    },
    leave: () => {
      shown = undefined;
    },
    open: async (sessionId) => {
      shown = sessionId;
      shownHarness = "antigravity";
      return sessionId;
    },
    attached: async () => true,
    send: async () => undefined,
    setModel: async () => undefined,
    setMode: async () => undefined,
    setConfig: async () => undefined,
    discard: () => undefined,
    prewarm: () => undefined,
    prewarmSupported: () => false,
  } as SwitchPort;
  const store = new HarnessSwitch({ now: () => 0, schedule: () => () => undefined });
  store.connect(port);
  const draw = () => {
    const raw = snap(shown, shownHarness);
    store.reconcile(raw);
    const s = applySwitch(raw, store.view(), raw.catalog);
    return s;
  };
  await store.switchTo("codex", "/outside", { model: "gpt-6-2-sol" }).catch(() => undefined);
  // fixed-wait: lets the fake port deliver the store's queued replies (a macrotask), there is no event to await
  await new Promise((r) => setTimeout(r, 10));
  const failed = draw();
  expect([failed.summary?.harness, failed.switching?.phase]).toEqual(["codex", "failed"]);
  const p = store.switchTo("antigravity", undefined, { model: "gemini-4-neon" });
  const starting = draw();
  expect([starting.summary?.harness, starting.summary?.model, starting.switching?.phase]).toEqual([
    "antigravity",
    "gemini-4-neon",
    "starting",
  ]);
  await p.catch(() => undefined);
  // fixed-wait: lets the fake port deliver the store's queued replies (a macrotask), there is no event to await
  await new Promise((r) => setTimeout(r, 10));
  const s = draw();
  expect(s.summary?.harness).toBe("antigravity");
  expect(s.summary?.model).toBe("gemini-4-neon");
});
