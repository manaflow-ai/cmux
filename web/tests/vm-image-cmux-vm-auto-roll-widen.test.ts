import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import {
  AUTO_PREFIX,
  ROLLOUT_STEPS,
  approve,
  fallbackImage,
  locate,
  parseRolloutPct,
  replaceList,
  rolledImage,
  widen,
  withFallback,
  workerTakesRolloutPct,
  type BootImage,
} from "../../images/cmux-vm/auto-roll";

// RFD 0224 phase 4 (staged %): approve --rollout-pct stages a new first image for a share of teams, and widen steps
// that share 1 -> 10 -> 50 -> 100 (the field dropped at 100). The Worker side is workers/cmux-vm stagedOrder (#67095).
const wranglerPath = new URL("../../workers/cmux-vm/wrangler.jsonc", import.meta.url);
const checkedIn = readFileSync(wranglerPath, "utf8");
const handOnly = (text: string, env: "staging" | "production") =>
  replaceList(text, env, withFallback(locate(text, env).images.filter((i) => !i.id.startsWith(AUTO_PREFIX)), env, fallbackImage()));
const wrangler = handOnly(handOnly(checkedIn, "staging"), "production");
const candidate = { snapshot_id: `sh-${"a".repeat(32)}`, lock_sha256: "0".repeat(64), run: 1 };
const tui = "1234567890abcdef1234567890abcdef12345678";
const entry = (run: string): BootImage => rolledImage(candidate, `ci-${run}-1`, tui, run, "1");
const first = (text: string) => locate(text, "production").images[0]!;

describe("auto-roll approve --rollout-pct", () => {
  test("without it the bytes are what approve wrote before (no rolloutPct anywhere)", () => {
    const { text } = approve(wrangler, entry("500"));
    expect(text).toBe(approve(wrangler, entry("500"), [], undefined).text);
    expect(text.includes("rolloutPct")).toBe(false);
  });

  test("stages only production's new first entry; staging's copy and older entries carry no share", () => {
    const { text } = approve(wrangler, entry("501"), [], 1);
    expect(first(text).rolloutPct).toBe(1);
    expect(locate(text, "production").images.slice(1).some((i) => "rolloutPct" in i)).toBe(false);
    expect(locate(text, "staging").images.some((i) => "rolloutPct" in i)).toBe(false);
  });

  test("a newer roll drops the share from the entry it moves down", () => {
    const staged = approve(wrangler, entry("502"), [], 10).text;
    const next = approve(staged, entry("503")).text;
    expect(locate(next, "production").images.some((i) => "rolloutPct" in i)).toBe(false);
  });

  test("validates 0-100; 100 means every team (no field)", () => {
    expect(parseRolloutPct("")).toBeUndefined();
    expect(parseRolloutPct("0")).toBe(0);
    expect(parseRolloutPct("1")).toBe(1);
    expect(parseRolloutPct("100")).toBeUndefined();
    for (const bad of ["101", "-1", "1.5", "ten", " 1"]) expect(() => parseRolloutPct(bad)).toThrow(/integer 0-100/);
    expect(() => approve(wrangler, entry("504"), [], 100)).toThrow(/0-99/);
  });

  test("the Worker beside the checked-in wrangler takes rolloutPct; one with no Worker source does not", () => {
    expect(workerTakesRolloutPct(wranglerPath.pathname)).toBe(true);
    expect(workerTakesRolloutPct(path.join("/nonexistent", "wrangler.jsonc"))).toBe(false);
  });
});

describe("auto-roll widen", () => {
  test("steps 1 -> 10 -> 50 -> 100 and drops the field at 100; then nothing", () => {
    let text = approve(wrangler, entry("600"), [], 1).text;
    const seen: Array<number | null> = [first(text).rolloutPct ?? null];
    for (const _ of ROLLOUT_STEPS) {
      const w = widen(text);
      if (!w.widened) break;
      text = w.text;
      seen.push(first(text).rolloutPct ?? null);
    }
    expect(seen).toEqual([1, 10, 50, null]);
    expect(first(text).id).toBe(`${AUTO_PREFIX}12345678-600-1`);
    const done = widen(text);
    expect(done.widened).toBe(false);
    expect(done.text).toBe(text);
    expect(done.reason).toMatch(/already boots for every team/);
  });

  test("a share between steps goes to the next step (0 -> 1, 25 -> 50)", () => {
    expect(widen(approve(wrangler, entry("601"), [], 0).text).to).toBe(1);
    expect(widen(approve(wrangler, entry("602"), [], 25).text).to).toBe(50);
  });

  test("a hold changes nothing and names the reason", () => {
    const text = approve(wrangler, entry("603"), [], 10).text;
    const held = widen(text, "roll 603 is not green in production");
    expect(held.widened).toBe(false);
    expect(held.text).toBe(text);
    expect(held.reason).toBe("held at 10%: roll 603 is not green in production");
  });

  test("only production's list changes", () => {
    const text = approve(wrangler, entry("604"), [], 1).text;
    const w = widen(text);
    expect(locate(w.text, "staging").images).toEqual(locate(text, "staging").images);
    expect(locate(w.text, "production").images.slice(1)).toEqual(locate(text, "production").images.slice(1));
  });
});
