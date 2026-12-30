import { describe, expect, test } from "bun:test";
import { encodeBranchPath } from "../src/agent-session/acpmux/session-info/EnvironmentSection";

describe("Wave 169: 120Hz hot-path allocation cuts", () => {
  test("encodeBranchPath matches split/map/join encoding across single and multi-segment branches", () => {
    expect(encodeBranchPath("main")).toBe("main");
    expect(encodeBranchPath("feat/a#1/b c")).toBe("feat/a%231/b%20c");
    expect(encodeBranchPath("lane/webviews-perf-wave169")).toBe("lane/webviews-perf-wave169");
    expect(encodeBranchPath("trailing/")).toBe("trailing/");
  });
});
