import { describe, expect, test } from "bun:test";
import { fitFrames, pickFrameTimes } from "../src/agent-session/acpmux/composer/videoFramePick";
import { HandoffClient } from "../src/agent-session/acpmux/handoff/client";
import { answerFor, outdatedHarnesses } from "../src/agent-session/acpmux/harnessUpdateList";
import { configuredCommandRules } from "../src/agent-session/acpmux/session-info/commandLabelSettings";
import { ChangelogStore } from "../src/pages/changelog/store";
import { capOffer, readDismissed, writeDismissed } from "../src/pages/cloud/retention";
import { groupBySite, tokens } from "../src/pages/passwords/model";
import { PasswordsStore } from "../src/pages/passwords/store";
import { HealthOrdering, overallOf, panelFacts, roleState } from "../src/pages/server-cards/server/model";
import {
  fixedPicture,
  isDynamicPicture,
  NO_MEMORY,
  rememberBackground,
  writesFor,
} from "../src/pages/settings/wallpaperSwitch";

describe("Wave 6Y runtime hot-path optimizations", () => {
  test("PasswordsStore and ChangelogStore 0/1/2+ subscriber fanout with unsubscribe safety", async () => {
    const pw = new PasswordsStore(null);
    const pwHits: string[] = [];
    let pwOff2: (() => void) | undefined;
    const pwOff1 = pw.subscribe(() => {
      pwHits.push("p1");
      pwOff2?.();
    });
    pwOff2 = pw.subscribe(() => pwHits.push("p2"));
    const pwOff3 = pw.subscribe(() => pwHits.push("p3"));
    pw.setText("github");
    expect(pwHits).toEqual(["p1", "p3"]);
    pw.setText("gitlab");
    expect(pwHits).toEqual(["p1", "p3", "p1", "p3"]);
    pwOff1();
    pwOff3();

    const clClient = {
      call: async (op: string) => {
        if (op === "cmux.changelog.list") {
          return {
            current: "b1",
            builds: [
              { build: "b1", shortVersion: "1.0.0", date: "2026-01-01" },
              { build: "b2", shortVersion: "1.2.0", date: "2026-01-02" },
              { build: "b3", shortVersion: "1.1.0", date: "2026-01-03" },
            ],
          };
        }
        return { build: "b2", shortVersion: "1.2.0", summary: "ok", sections: [] };
      },
      subscribe: async () => () => {},
    } as unknown as ConstructorParameters<typeof ChangelogStore>[0];

    const cl = new ChangelogStore(clClient);
    const clHits: string[] = [];
    const clOff1 = cl.subscribe(() => clHits.push("c1"));
    const clOff2 = cl.subscribe(() => clHits.push("c2"));
    await cl.start({ from: "1.0.0", to: "1.2.0" });
    expect(cl.getSnapshot().selected).toBe("b2");
    expect(cl.getSnapshot().inSpan).toEqual(["b2", "b3"]);
    expect(clHits.length).toBeGreaterThan(0);
    clOff1();
    clOff2();
  });

  test("videoFramePick fast paths for sorted frames, small counts, and budget fitting", () => {
    const even = pickFrameTimes(4000, [], 2);
    expect(even).toEqual([
      { atMs: 1000, scene: false },
      { atMs: 3000, scene: false },
    ]);
    const one = [{ atMs: 0, data: "abc" }];
    expect(fitFrames(one, 10)).toEqual(one);
    expect(fitFrames(one, 2)).toEqual([]);
    const sorted = [
      { atMs: 0, data: "aaaa" },
      { atMs: 1000, data: "bbbb" },
      { atMs: 2000, data: "cccc" },
    ];
    expect(fitFrames(sorted, 100)).toEqual(sorted);
    expect(fitFrames(sorted, 8).length).toBe(2);
  });

  test("wallpaperSwitch avoids Object.values/keys allocations and short-circuits unchanged memory", () => {
    const mem = { rotate: "daily", folder: "folder:/pics", off: "img1" };
    expect(rememberBackground(mem, "img1")).toBeNull();
    expect(rememberBackground(mem, "daily")).toBeNull();
    expect(rememberBackground(NO_MEMORY, "img2")).toEqual({ rotate: null, folder: null, off: "img2" });
    expect(
      isDynamicPicture("system:sonoma.heic", [{ id: "system:sonoma.heic", title: "Sonoma", dynamic: false }]),
    ).toBe(false);
    expect(isDynamicPicture("system:sonoma.heic", [])).toBe(true);
    expect(
      fixedPicture(
        {
          background: "schedule",
          light: null,
          dark: null,
          schedule: { sunrise: "picA", sunset: "picB" },
          dynamic: "appearance",
        },
        null,
      ),
    ).toBe("picA");
    const scheduleWrites = writesFor(
      "schedule",
      { background: "picA", light: null, dark: null, schedule: {}, dynamic: "appearance" },
      { choices: [], lastFixed: null },
    );
    expect(scheduleWrites[0]?.[0]).toBe("appearance.backgroundSchedule");
  });

  test("harnessUpdateList, commandLabelSettings, and HandoffClient fast paths", async () => {
    expect(outdatedHarnesses([], {})).toBe(outdatedHarnesses([], {}));
    const ans = await answerFor(Promise.resolve({ results: [{ id: "codex", ok: true }] }), "codex");
    expect(ans).toEqual({ id: "codex", ok: true });
    const miss = await answerFor(Promise.resolve({ results: [] }), "codex");
    expect(miss).toEqual({ ok: false });

    expect(configuredCommandRules([])).toBe(configuredCommandRules(null));
    const rules = configuredCommandRules([{ program: "deploy", label: "Deploying" }]);
    expect(rules.length).toBe(1);

    let changed = 0;
    const hc = new HandoffClient(
      async () => {
        throw new Error("boom");
      },
      () => {
        changed += 1;
      },
    );
    hc.select("s1");
    hc.state.ready = true;
    await expect(hc.prepare("claude")).rejects.toThrow("boom");
    expect(changed).toBeGreaterThan(0);
  });

  test("cloud/retention, server/model, and passwords/model fast paths", () => {
    const storeMap = new Map<string, string>();
    const fakeStorage = {
      getItem: (k: string) => storeMap.get(k) ?? null,
      setItem: (k: string, v: string) => {
        storeMap.set(k, v);
      },
    };
    const big = new Set<string>();
    for (let i = 0; i < 210; i += 1) big.add(`m:${i}`);
    writeDismissed(big, fakeStorage);
    const read = readDismissed(fakeStorage);
    expect(read.size).toBe(200);
    expect(read.has("m:0")).toBe(false);
    expect(read.has("m:209")).toBe(true);
    expect(capOffer(new Error("not page error"), [])).toBeUndefined();

    const s1 = overallOf({ connection: { state: "disconnected" }, snapshot: null } as unknown as Parameters<
      typeof overallOf
    >[0]);
    const s2 = overallOf({ connection: { state: "disconnected" }, snapshot: null } as unknown as Parameters<
      typeof overallOf
    >[0]);
    expect(s1).toBe(s2);
    expect(HealthOrdering.open([])).toEqual([]);
    expect(
      roleState(
        {
          roles: [{ role: "relay", state: "on" }],
          appServers: [],
          databases: [],
          alerts: [],
        } as unknown as Parameters<typeof roleState>[0],
        "relay",
      ),
    ).toBe("on");
    expect(
      panelFacts({
        roles: [],
        appServers: [],
        databases: [],
        alerts: [],
      } as unknown as Parameters<typeof panelFacts>[0]).worstIssue,
    ).toBeUndefined();

    expect(tokens("")).toBe(tokens("   "));
    expect(groupBySite([], "site")).toEqual([]);
  });
});
