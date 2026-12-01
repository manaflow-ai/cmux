import { describe, expect, test } from "bun:test";
import table from "./generated/strings.json";
import { costLine, costTicks } from "./cost";
import type { CloudMachine } from "./ops";

const en = (table as Record<string, Record<string, string>>).en;
const t = (key: string) => en[key] ?? key;
const NOW = Date.UTC(2026, 9, 31, 12, 0);
const machine = (patch: Partial<CloudMachine>): CloudMachine => ({
  id: "vm_a1",
  team: "team_personal",
  creator: "user_dev1",
  name: null,
  size: {},
  status: "running",
  image: { id: "img_base1", daemon_version: null },
  host: null,
  classic: false,
  created_at: 0,
  last_active_at: null,
  idle_policy: { idle_seconds: 0 },
  error: null,
  revision: "1",
  ...patch,
});

describe("Cloud page cost line (the sidebar's wording)", () => {
  test("a running machine: rate, time running and the estimate for this run", () => {
    const m = machine({ hourly_rate_usd: 0.2645, running_since: NOW - (2 * 60 + 14) * 60_000 });
    expect(costLine(m, NOW, t, "en")).toBe("$0.26/h · Running 2h 14m · Est. $0.59 this run");
    expect(costTicks(m)).toBe(true);
  });

  test("days show as at most two units; under a minute reads as one", () => {
    const days = machine({ hourly_rate_usd: 0.1, running_since: NOW - (3 * 1440 + 4 * 60 + 5) * 60_000 });
    expect(costLine(days, NOW, t, "en")).toBe("$0.10/h · Running 3d 4h · Est. $7.61 this run");
    const fresh = machine({ hourly_rate_usd: 0.2645, running_since: NOW - 5_000 });
    expect(costLine(fresh, NOW, t, "en")).toBe("$0.26/h · Running 1m · Under $0.01 this run");
  });

  test("pause and resume reset the displayed running interval, never claim a lifetime total", () => {
    const first = machine({ hourly_rate_usd: 0.2645, running_since: NOW - 2 * 3_600_000 });
    expect(costLine(first, NOW, t, "en")).toBe("$0.26/h · Running 2h · Est. $0.53 this run");

    const paused = machine({ status: "paused", hourly_rate_usd: 0.2645, running_since: null });
    expect(costLine(paused, NOW, t, "en")).toBe("$0.26/h when running");

    const resumed = machine({ hourly_rate_usd: 0.2645, running_since: NOW - 5 * 60_000 });
    // The prior two-hour interval still exists in the billing world. This field is only the latest run.
    expect(costLine(resumed, NOW, t, "en")).toBe("$0.26/h · Running 5m · Est. $0.02 this run");
  });

  test("a paused machine shows only its rate when running, and does not tick", () => {
    const m = machine({ status: "paused", hourly_rate_usd: 0.1322, running_since: null });
    expect(costLine(m, NOW, t, "en")).toBe("$0.13/h when running");
    expect(costTicks(m)).toBe(false);
  });

  test("a paused machine with a paused rate also says what the pause costs a month", () => {
    const m = machine({
      status: "paused",
      hourly_rate_usd: 0.1322,
      paused_hourly_rate_usd: 0.001376,
      running_since: null,
    });
    expect(costLine(m, NOW, t, "en")).toBe("$0.13/h when running · About $1.00 a month while paused");
    expect(costTicks(m)).toBe(false);
    const tiny = machine({ status: "paused", hourly_rate_usd: 0.1322, paused_hourly_rate_usd: 0.00001 });
    expect(costLine(tiny, NOW, t, "en")).toBe("$0.13/h when running · Under $0.01 a month while paused");
    const free = machine({ status: "paused", paused_hourly_rate_usd: 0 });
    expect(costLine(free, NOW, t, "en")).toBe("Under $0.01 a month while paused");
  });

  test("the paused rate shows only on a paused machine, and only when it is a real number", () => {
    const running = machine({
      hourly_rate_usd: 0.2645,
      paused_hourly_rate_usd: 0.001376,
      running_since: NOW - 3_600_000,
    });
    expect(costLine(running, NOW, t, "en")).toBe("$0.26/h · Running 1h · Est. $0.26 this run");
    const pausing = machine({ status: "pausing", hourly_rate_usd: 0.1322, paused_hourly_rate_usd: 0.001376 });
    expect(costLine(pausing, NOW, t, "en")).toBe("$0.13/h when running");
    for (const rate of [null, "NaN", "Infinity", -1] as const) {
      const m = machine({ status: "paused", hourly_rate_usd: 0.1322, paused_hourly_rate_usd: rate });
      expect(costLine(m, NOW, t, "en")).toBe("$0.13/h when running");
    }
  });

  test("no rate: the running time alone; nothing at all while paused", () => {
    expect(costLine(machine({ running_since: NOW - 3_600_000 }), NOW, t, "en")).toBe("Running 1h");
    expect(costLine(machine({ status: "paused" }), NOW, t, "en")).toBeUndefined();
    expect(costLine(machine({}), NOW, t, "en")).toBeUndefined();
  });
});
