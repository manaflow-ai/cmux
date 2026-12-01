// RFD 0224 phase 4 (staged %): a VM_BOOT_IMAGES entry's rolloutPct puts it first for only that share of teams.
import { describe, expect, it } from "vitest";
import { parseVmImages, rolloutBucket, stagedOrder } from "../../src/upstream/live-images.ts";

const entry = (id: string, extra: Record<string, unknown> = {}) =>
  ({ id, revision: "r1", displayName: id, snapshotId: `snap-${id}`, services: ["cloud-driver"], ...extra });
const parse = (entries: unknown[]) => {
  const parsed = parseVmImages(JSON.stringify(entries));
  expect(parsed.ok).toBe(true);
  return parsed.images;
};
const teams = Array.from({ length: 1000 }, (_, i) => `team_${i.toString(36)}`);
const firstFor = (images: ReturnType<typeof parse>, team: string) => stagedOrder(images, team)[0]?.id;

describe("staged boot image", () => {
  it("keeps the configured order when no entry records a rolloutPct", () => {
    const images = parse([entry("new"), entry("old")]);
    expect(images[0]).not.toHaveProperty("rolloutPct");
    for (const team of teams.slice(0, 50)) expect(stagedOrder(images, team)).toBe(images);
  });

  it("puts the previous image first for every team at 0%", () => {
    const images = parse([entry("new", { rolloutPct: 0 }), entry("old")]);
    expect(teams.every((team) => firstFor(images, team) === "old")).toBe(true);
    // The staged image stays listed, second, so an explicit pick of it still works.
    expect(stagedOrder(images, teams[0]!).map((image) => image.id)).toEqual(["old", "new"]);
  });

  it("treats 100 as fully rolled", () => {
    const images = parse([entry("new", { rolloutPct: 100 }), entry("old")]);
    expect(images[0]).not.toHaveProperty("rolloutPct");
    expect(teams.every((team) => firstFor(images, team) === "new")).toBe(true);
  });

  it("puts the staged image first for about its share of teams", () => {
    for (const pct of [1, 10, 50]) {
      const images = parse([entry("new", { rolloutPct: pct }), entry("old")]);
      const share = teams.filter((team) => firstFor(images, team) === "new").length / teams.length * 100;
      expect(Math.abs(share - pct)).toBeLessThanOrEqual(3);
    }
  });

  it("keeps a team in the same bucket, and a wider share keeps every team it had", () => {
    for (const team of teams.slice(0, 50)) expect(rolloutBucket(team)).toBe(rolloutBucket(team));
    const at = (pct: number) => new Set(teams.filter((team) => firstFor(parse([entry("new", { rolloutPct: pct }), entry("old")]), team) === "new"));
    const ten = at(10);
    const fifty = at(50);
    expect([...ten].every((team) => fifty.has(team))).toBe(true);
  });

  it("drops a malformed rolloutPct, leaving the image first for every team, and keeps the other images enabled", () => {
    for (const bad of [-1, 101, 12.5, "10", null, true]) {
      const images = parse([entry("new", { rolloutPct: bad }), entry("old")]);
      expect(images).toHaveLength(2);
      expect(images[0]).not.toHaveProperty("rolloutPct");
      expect(teams.slice(0, 50).every((team) => firstFor(images, team) === "new")).toBe(true);
    }
  });

  it("keeps a lone staged image first: there is no previous image to boot instead", () => {
    const images = parse([entry("new", { rolloutPct: 0 })]);
    expect(firstFor(images, teams[0]!)).toBe("new");
  });
});
