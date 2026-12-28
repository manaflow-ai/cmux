// l10n-allow-file: unit test fixtures for runtime perf wave #2bd.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import {
  cloudOptionsFace,
  cloudOptionsForSend,
  cloudSnapshotsFromReply,
} from "../src/agent-session/acpmux/cloudOptions/cloudOptionsModel";
import { leadersUncached } from "../src/agent-session/acpmux/leads";
import {
  nextScheduledChange,
  splitScheduled,
  useScheduledClock,
} from "../src/agent-session/acpmux/session-info/scheduled";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import { SETTLED_ROWS, settledShelf } from "../src/agent-session/acpmux/settledChats";
import { inviteStep, isAccount, type ShareView } from "../src/agent-session/acpmux/share/shareState";
import { steerItem } from "../src/agent-session/acpmux/steerQueue/model";
import type { SummaryWakeup } from "../src/agent-session/acpmux/summary/sessionSummary";
import { FleetView } from "../src/pages/chief-views/views/Fleet";
import { defaultMemory, memoryChoices, moveSelection, type MachineRow } from "../src/pages/cloud/model";
import type { CloudPlan } from "../src/pages/cloud/ops";
import type { GhosttyTheme } from "../src/theme/ghosttyTheme";
import { colorDistance, magnet, snapColors } from "../src/theme/tokenTuning";
import { parsePickerPlaces, standardPlaces } from "../src/viewer-empty/pickerModel";
import { teardownDom } from "./support/domTeardown";

const PAGE_HIDDEN_ATTR = "data-cmux-page-hidden";
const hex = (digits: string) => `#${digits}`;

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
    MutationObserver: dom.window.MutationObserver,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    Event: dom.window.Event,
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
  if (!activeDom) return;
  const { dom, scope, saved } = activeDom;
  activeDom = undefined;
  await teardownDom(saved, { window: dom.window, scope });
});

async function flushMutations() {
  await Promise.resolve();
  await Promise.resolve();
}

describe("tokenTuning precomputed OKLab snapColors and magnet", () => {
  test("ranks nearest distinct colors and applies directional magnet pull", () => {
    const theme: GhosttyTheme = {
      name: "base",
      background: hex("111111"),
      foreground: hex("eeeeee"),
      palette: [hex("222222"), hex("cc3333"), hex("33cc33"), hex("3333cc")],
    };
    const other: GhosttyTheme = {
      name: "other",
      background: hex("101010"),
      foreground: hex("ff4444"),
      palette: [hex("dd3333"), hex("00aa00")],
    };
    const target = hex("ca3030");
    const snaps = snapColors(theme, "foreground", target, [theme, other], 5);
    expect(snaps.length).toBeGreaterThan(0);
    expect(snaps[0]).toBe(hex("cc3333"));
    expect(snaps.includes(target)).toBe(false);
    expect(snaps.includes(hex("eeeeee"))).toBe(false);

    // Adjacent snap within radius pulls when moving toward it, leaves alone when moving away.
    const nearTarget = hex("cd3434");
    const fartherFromTarget = hex("e03434");
    expect(colorDistance(nearTarget, hex("cc3333"))).toBeLessThan(0.025);
    expect(magnet(nearTarget, [hex("cc3333")], fartherFromTarget, 0.025)).toBe(hex("cc3333"));
    expect(magnet(fartherFromTarget, [hex("cc3333")], nearTarget, 0.025)).toBe(fartherFromTarget);
  });
});

describe("scheduled useScheduledClock parked-tab hibernation and single-pass helpers", () => {
  test("pauses timer while parked and catches up immediately on reveal", async () => {
    activeDom = makeDom();
    const { dom } = activeDom;
    let fakeNow = 1000;
    const wakeup: SummaryWakeup = {
      id: "w1",
      kind: "wakeup",
      dueAt: 5000,
      startedAt: 1000,
    } as unknown as SummaryWakeup;
    const items = [wakeup];
    expect(nextScheduledChange(items, 1000)).toBe(5000);
    expect(splitScheduled(items, 1000).active.length).toBe(1);
    expect(splitScheduled(items, 6000).finished.length).toBe(1);

    // Park before mount: no timer fires while hidden.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "");
    await flushMutations();

    let observedNow = 0;
    function Probe() {
      observedNow = useScheduledClock(items, () => fakeNow);
      return null;
    }
    const container = dom.window.document.getElementById("root")!;
    const root = createRoot(container);
    await act(async () => {
      root.render(<Probe />);
    });
    expect(observedNow).toBe(1000);

    // Advance virtual clock past dueAt while parked, then reveal: catches up immediately.
    fakeNow = 5500;
    await act(async () => {
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMutations();
    });
    expect(observedNow).toBe(5500);

    await act(async () => {
      root.unmount();
    });
  });
});

describe("FleetView O(M+A) host indexing and precomputed load sorting", () => {
  test("sorts machines by loadPerCore desc and counts agents by short host name", async () => {
    activeDom = makeDom();
    const { dom } = activeDom;
    const container = dom.window.document.getElementById("root")!;
    const root = createRoot(container);
    const data = {
      agents: {
        status: "ready",
        reply: [
          { id: "a1", machine: "cmux02.internal" },
          { id: "a2", machine: "CMUX02" },
          { id: "a3", machineName: "cmux01.local", machine: "other" },
        ],
      },
      fleet: {
        status: "ready",
        reply: {
          updated: "2026-12-28T12:00:00Z",
          queued: 2,
          machines: [
            {
              host: "cmux01.example.com",
              ncpu: 8,
              load: 4,
              cpuPct: 50,
              memFreePct: 40,
              runnersBusy: 1,
              runnersOnline: 4,
            },
            {
              host: "cmux02.example.com",
              ncpu: 8,
              load: 12,
              cpuPct: 80,
              memFreePct: 20,
              runnersBusy: 3,
              runnersOnline: 4,
            },
          ],
        },
      },
    };
    const strings = {
      language: "en-US",
      t: (key: string) => key,
      format: (key: string, value: string) => `${key}:${value}`,
    };
    await act(async () => {
      root.render(
        <FleetView
          data={data as never}
          strings={strings as never}
          placement="pane"
          today={Date.now()}
          onOpenAgent={() => {}}
          onOpenURL={() => {}}
          onSetFleetURL={async () => true}
        />,
      );
    });
    const hostCells = Array.from(container.querySelectorAll("tbody th.cv-host")).map((el) => el.textContent);
    expect(hostCells).toEqual(["cmux02", "cmux01"]);
    const rows = Array.from(container.querySelectorAll("tbody tr"));
    expect(rows[0]?.querySelectorAll("td").item(4)?.textContent).toBe("2");
    expect(rows[1]?.querySelectorAll("td").item(4)?.textContent).toBe("1");
    await act(async () => {
      root.unmount();
    });
  });
});

describe("settledChats, steerQueue, cloudOptionsModel, shareState, leads, cloud/model, pickerModel", () => {
  test("settledShelf keeps exact top-20 newest with stable tie order", () => {
    const sessions: AcpmuxSessionEntry[] = Array.from({ length: 30 }, (_, i) => ({
      sessionId: `s-${i}`,
      settled: "merged",
      activityAt: i < 25 ? 1000 + (i % 5) * 10 : 5000 + i,
    })) as unknown as AcpmuxSessionEntry[];
    const shelf = settledShelf(sessions, "s-29");
    expect(shelf.total).toBe(29);
    expect(shelf.rows.length).toBe(SETTLED_ROWS);
    expect(shelf.rows.slice(0, 4).map((r) => r.sessionId)).toEqual(["s-28", "s-27", "s-26", "s-25"]);
    expect(shelf.rows.slice(4, 9).map((r) => r.sessionId)).toEqual(["s-4", "s-9", "s-14", "s-19", "s-24"]);
  });

  test("steerItem omits empty optional fields without spread churn", () => {
    const item = steerItem(
      {
        sessionId: "s1",
        displayTitle: "Build",
        hostKind: "cloud",
        host: "box-1",
        harness: "claude",
        doing: "Running tests",
        activityAt: 1234,
      } as unknown as AcpmuxSessionEntry,
      "running",
      undefined,
    );
    expect(item).toEqual({
      sessionId: "s1",
      title: "Build",
      reason: "running",
      running: true,
      line: "Running tests",
      host: "box-1",
      harness: "claude",
      at: 1234,
    });
  });

  test("cloudOptionsModel face, snapshots, and send options work in single passes", () => {
    const teams = [
      { id: "t1", name: "Active Team", active: true },
      { id: "t2", name: "Other Team", active: false },
    ] as never;
    expect(cloudOptionsFace({ team: "t2", size: "lg", snapshot: "snap-1" }, teams, "Base")).toBe(
      "Other Team · L · Base",
    );
    const snaps = cloudSnapshotsFromReply({
      snapshots: [
        { id: "old", name: "Old", created_at: "2026-01-01T00:00:00Z" },
        { id: "new", name: "  New  ", createdAt: "2026-06-01T00:00:00Z" },
        { id: "" },
      ],
    });
    expect(snaps.map((s) => s.id)).toEqual(["new", "old"]);
    expect(snaps[0]?.name).toBe("New");
    const sent = cloudOptionsForSend({ team: "t2", size: "md" }, { state: "active", maxSize: "lg" } as never, teams);
    expect(sent).toEqual({ team: "t2", size: "md" });
  });

  test("shareState, leadsUncached, cloud/model, and pickerModel preserve exact semantics", () => {
    expect(isAccount("@alice_1")).toBe(true);
    expect(isAccount("ada@example.com")).toBe(true);
    expect(isAccount("not an account")).toBe(false);
    const view: ShareView = {
      people: [{ account: "ada@example.com", role: "view", joined: false }],
      general: "restricted",
      links: [],
      inviteUrl: null,
      guestsNow: 0,
      requests: [],
    };
    expect(inviteStep(view, " ADA@EXAMPLE.COM ", "view")).toEqual({ kind: "already", account: "ada@example.com" });
    expect(inviteStep(view, "ada@example.com", "talk")).toEqual({ kind: "role", account: "ada@example.com" });

    const leadRows = leadersUncached([
      { sessionId: "lead-b", name: "Beta", status: "running" },
      { sessionId: "lead-a", name: "Alpha", status: "running" },
      { sessionId: "w1", tags: { "lane.reportsTo": "lead-b" }, status: "running" },
      { sessionId: "w2", tags: { "lane.reportsTo": "lead-a" }, status: "running" },
      { sessionId: "closed", tags: { "lane.reportsTo": "lead-a" }, status: "closed" },
    ]);
    expect(leadRows.map((l) => l.entry.sessionId)).toEqual(["lead-a", "lead-b"]);

    const plan = {
      limits: { memory_options_mb: [8192, 4096, 16384], locked_memory_options_mb: [4096, 32768] },
    } as unknown as CloudPlan;
    expect(defaultMemory(plan)).toBe(8192);
    expect(memoryChoices(plan)).toEqual([
      { mb: 4096, allowed: false },
      { mb: 8192, allowed: true },
      { mb: 16384, allowed: true },
      { mb: 32768, allowed: false },
    ]);
    const machineRows: MachineRow[] = [
      { id: "p1", title: "Creating", status: "provisioning" },
      { id: "m1", title: "M1", status: "running", machine: {} as never },
      { id: "m2", title: "M2", status: "paused", machine: {} as never },
    ];
    expect(moveSelection(machineRows, undefined, 1)).toBe("m1");
    expect(moveSelection(machineRows, undefined, -1)).toBe("m2");
    expect(moveSelection(machineRows, "m1", 1)).toBe("m2");
    expect(moveSelection(machineRows, "m2", -1)).toBe("m1");
    expect(moveSelection(machineRows, "m1", -1)).toBe("m1");
    expect(moveSelection(machineRows, "m2", 1)).toBe("m2");

    expect(
      parsePickerPlaces({
        locations: [
          { kind: "home", path: "/Users/leo///" },
          { kind: "home", path: "/Users/leo" },
        ],
      }),
    ).toEqual([{ kind: "home", path: "/Users/leo" }]);
    expect(standardPlaces("/Users/leo///")[0]).toEqual({ kind: "home", path: "/Users/leo" });
  });
});
