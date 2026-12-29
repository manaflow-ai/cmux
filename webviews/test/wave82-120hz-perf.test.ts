import { describe, expect, test } from "bun:test";
import { mcpLabel, mcpTarget, type McpCall } from "../src/agent-session/acpmux/conversation/mcpCalls";
import { retainedFoldCover, type RetainedFoldPath } from "../src/agent-session/acpmux/conversation/retainedFoldCover";

const identityT = ((key: string, vars?: Record<string, string | number>) =>
  vars ? `${key}:${JSON.stringify(vars)}` : key) as unknown as Parameters<typeof mcpLabel>[0];

describe("Wave 82 — retainedFoldCover reusable typed Fenwick tree & single-pass grouping", () => {
  test("computes identical multi-delay clip paths with deduplicated descending bottoms", () => {
    const n1 = {} as HTMLElement;
    const n2 = {} as HTMLElement;
    const n3 = {} as HTMLElement;
    const p1: RetainedFoldPath = {
      node: n1,
      from: 0,
      to: 200,
      height: 60,
      delay: 0,
      ms: 200,
      easing: "ease-out",
      mode: "move",
      movable: true,
      snapshot: false,
      clip: [],
    };
    const p2: RetainedFoldPath = {
      node: n2,
      from: 100,
      to: 100,
      height: 50,
      delay: 0,
      ms: 200,
      easing: "ease-out",
      mode: "move",
      movable: false,
      snapshot: false,
      clip: [],
    };
    const p3: RetainedFoldPath = {
      node: n3,
      from: 240,
      to: 40,
      height: 60,
      delay: 40,
      ms: 260,
      easing: "ease-out",
      mode: "move",
      movable: true,
      snapshot: false,
      clip: [],
    };
    const out = retainedFoldCover([[p1], [p2], [p3]]);
    expect(out.size).toBeGreaterThan(0);
    const clip1 = out.get(n1);
    expect(clip1).toBeDefined();
    expect(clip1!.frames.length).toBe(34);
    expect(clip1!.frames[clip1!.frames.length - 1]).toEqual({
      offset: 1,
      clipPath: "inset(0px -4096px 0px -4096px)",
    });
  });
});

describe("Wave 82 — mcpCalls zero-Object.entries & early-exit target scan", () => {
  test("mcpTarget resolves id keys without Object.entries and mcpLabel handles matching vs mixed targets", () => {
    const names = new Map<string, string>([
      ["tab-1", "Docs"],
      ["tab-2", "Tests"],
    ]);
    const c1: McpCall = {
      server: "cmux",
      tool: "read_screen",
      args: { tab_id: "tab-1" },
    };
    const c2: McpCall = {
      server: "cmux",
      tool: "click",
      args: { tab_id: "tab-1" },
    };
    const c3: McpCall = {
      server: "cmux",
      tool: "click",
      args: { tab_id: "tab-2" },
    };
    expect(mcpTarget(c1, names)).toBe("Docs");
    const sameLabel = mcpLabel(identityT, [c1, c2], names, false);
    const mixedLabel = mcpLabel(identityT, [c1, c3], names, false);
    expect(sameLabel).toContain("Docs");
    expect(mixedLabel).not.toContain("Docs");
  });
});
