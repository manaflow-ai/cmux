import { describe, expect, test } from "bun:test";
import { argumentWords } from "../src/pages/settings/components/AgentHarnesses";
import { sectionCards } from "../src/pages/settings/sectionQueries";

describe("Wave 142 120Hz perf optimizations", () => {
  test("argumentWords splits plain words, quoted phrases, and empty quoted strings accurately", () => {
    expect(argumentWords("")).toEqual([]);
    expect(argumentWords("   ")).toEqual([]);
    expect(argumentWords('--model "claude 4" --flag \'single quoted\' ""')).toEqual([
      "--model",
      "claude 4",
      "--flag",
      "single quoted",
      "",
    ]);
    expect(argumentWords("alpha\tbeta\ngamma")).toEqual(["alpha", "beta", "gamma"]);
  });

  test("sectionCards returns unique lazy cards for appearance and cloud sections", () => {
    const appearance = sectionCards("appearance");
    expect(appearance.length).toBeGreaterThan(0);
    expect(new Set(appearance).size).toBe(appearance.length);

    const cloud = sectionCards("cloud");
    expect(new Set(cloud).size).toBe(cloud.length);
  });
});
