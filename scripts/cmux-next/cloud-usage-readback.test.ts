import { expect, test } from "bun:test";
import { outsideMeter, redactUsd } from "./cloud-usage-readback.ts";

const meter = (v: number) => ({ period: "2026-11", vcpu_seconds: v, memory_gib_seconds: 2 * v, stored_gib_seconds: 4 * v });

test("a CLI total between the meter's two readings matches", () => {
  expect(outsideMeter(meter(100), meter(105), meter(110))).toEqual([]);
});

test("a CLI total outside the meter's readings, or another period, is named", () => {
  expect(outsideMeter(meter(100), { ...meter(105), vcpu_seconds: 99 }, meter(110))).toEqual(["vcpu_seconds: cli 99, meter 100..110"]);
  expect(outsideMeter(meter(100), { ...meter(100), period: "2026-10" }, meter(100))).toEqual(["period: cli 2026-10, meter 2026-11"]);
  expect(outsideMeter(meter(100), {}, meter(100))).toHaveLength(4);
});

test("every dollar amount is redacted, nothing else", () => {
  expect(redactUsd({ usd: { compute: 1, total: "1.25" }, credit_usd: null, plan: { included_usd: 5, used: 3 }, meters: [{ total_usd: 1 }], vcpu_seconds: 7 })).toEqual({
    usd: { compute: "$…", total: "$…" },
    credit_usd: null,
    plan: { included_usd: "$…", used: 3 },
    meters: [{ total_usd: "$…" }],
    vcpu_seconds: 7,
  });
});
