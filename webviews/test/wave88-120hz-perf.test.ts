import { describe, expect, test } from "bun:test";

describe("Wave 88 — single-pass 3-bucket readyFirst partitioning", () => {
  test("preserves relative order across ready, dialing, and greyed buckets", () => {
    type Item = { id: string; ready: boolean; pickable: boolean };
    const items: Item[] = [
      { id: "g1", ready: false, pickable: false },
      { id: "d1", ready: false, pickable: true },
      { id: "r1", ready: true, pickable: true },
      { id: "g2", ready: false, pickable: false },
      { id: "r2", ready: true, pickable: true },
      { id: "d2", ready: false, pickable: true },
    ];
    const ready: Item[] = [];
    const dialing: Item[] = [];
    const greyed: Item[] = [];
    for (let i = 0; i < items.length; i += 1) {
      const env = items[i]!;
      if (env.ready) ready.push(env);
      else if (env.pickable) dialing.push(env);
      else greyed.push(env);
    }
    const singlePass = [...ready, ...dialing, ...greyed];
    const reference = [
      ...items.filter((e) => e.ready),
      ...items.filter((e) => !e.ready && e.pickable),
      ...items.filter((e) => !e.pickable),
    ];
    expect(singlePass).toEqual(reference);
    expect(singlePass.map((e) => e.id)).toEqual(["r1", "r2", "d1", "d2", "g1", "g2"]);
  });
});
