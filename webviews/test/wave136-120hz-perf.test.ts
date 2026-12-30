import { describe, expect, test } from "bun:test";
import {
  cloudMachineForRegistry,
  cloudMachineRows,
  cloudMachineSize,
  cloudTeamsFromReply,
  setCloudMachinesForTest,
  withCloudMachines,
} from "../src/agent-session/acpmux/cloudMachines";
import { mcpLabel, mcpNames, mcpPlainName, mcpTarget } from "../src/agent-session/acpmux/conversation/mcpCalls";
import { reconcileNativeWorkflowPhases } from "../src/agent-session/acpmux/session-info/native/tasks";
import { letGoHeldWorked } from "../src/agent-session/acpmux/pane/useTurnActions";
import type { AcpmuxActivity } from "../src/agent-session/acpmux/model";
import type { WorkflowSummary } from "../src/agent-session/acpmux/summary/workflow";

describe("Wave 136 120Hz perf optimizations", () => {
  test("cloudMachines size, rows, merge, teams, and registry lookup avoid intermediate arrays", () => {
    expect(cloudMachineSize(null)).toBeUndefined();
    expect(cloudMachineSize({})).toBeUndefined();
    expect(cloudMachineSize({ cpu: 0, memoryMb: -1, diskMb: 2.5 })).toBeUndefined();
    expect(cloudMachineSize({ cpu: 4, memoryMb: 8192 })).toEqual({ cpu: 4, memoryMb: 8192 });

    const machines = [
      { id: "m1", name: "Alpha", stage: "ready", cloudRegistryId: "reg-1" },
      { id: "m2", name: "Beta", stage: "paused", cloudRegistryId: "reg-2" },
      { id: "m3", name: "Gamma", stage: "ready", cloudRegistryId: "reg-2" },
    ];
    const rows = cloudMachineRows(machines, [{ id: "alpha", label: "Alpha" }]);
    expect(rows.map((r) => r.id)).toEqual(["cloud-machine:m2", "cloud-machine:m3"]);

    const merged = withCloudMachines(
      [
        { id: "local", label: "Local", kind: "local" as const },
        { id: "old-beta", label: "Beta", kind: "cloud" as const },
      ],
      machines,
      [],
      "local",
    );
    expect(merged.map((m) => m.id)).toEqual(["local", "cloud-machine:m1", "cloud-machine:m2", "cloud-machine:m3"]);

    const teams = cloudTeamsFromReply({ id: "t2" }, [
      { id: "t1", name: " Personal ", personal: true },
      { id: "t2", name: "Acme", personal: false },
      { id: "", name: "Ignored" },
    ]);
    expect(teams).toEqual([
      { id: "t1", name: "Personal", personal: true, active: false },
      { id: "t2", name: "Acme", personal: false, active: true },
    ]);

    setCloudMachinesForTest(machines);
    expect(cloudMachineForRegistry("reg-1")?.id).toBe("m1");
    expect(cloudMachineForRegistry("reg-2")).toBeUndefined();
    expect(cloudMachineForRegistry("missing")).toBeUndefined();
    setCloudMachinesForTest([]);
  });

  test("mcpCalls mcpNames stability, mcpTarget, mcpPlainName, and mcpLabel uniform target work without allocations", () => {
    const items: AcpmuxActivity[] = [
      {
        kind: "tool",
        text: "",
        tool: {
          id: "t1",
          kind: "other",
          title: "mcp__linear__get_issue",
          status: "completed",
          output: JSON.stringify({ id: "ISS-1", title: "Fix scroll jank" }),
        },
      },
    ];
    const first = mcpNames(items);
    const second = mcpNames(items);
    expect(first).toBe(second);
    expect(first.get("ISS-1")).toBe("Fix scroll jank");

    const callA = { server: "linear", tool: "get_issue", args: { issueId: "ISS-1" } };
    const callB = { server: "linear", tool: "get_issue", args: { issueId: "ISS-2" } };
    expect(mcpTarget(callA, first)).toBe("Fix scroll jank");
    expect(mcpPlainName(callA)).toBe("linear · get issue");

    const t = ((key: string, vars?: Record<string, unknown>) => `${key}:${JSON.stringify(vars ?? {})}`) as Parameters<
      typeof mcpLabel
    >[0];
    expect(mcpLabel(t, [callA, callA], first)).toContain("Fix scroll jank");
    expect(mcpLabel(t, [callA, callB], first)).not.toContain("Fix scroll jank");
  });

  test("reconcileNativeWorkflowPhases preserves reference identity when unchanged", () => {
    const workflows: WorkflowSummary[] = [
      {
        id: "wf1",
        title: "Verify",
        state: "running",
        phases: [{ id: "p1", name: "Build", agentIds: ["ag1"] }],
        agents: [{ id: "ag1", name: "Builder", phaseId: "p1", state: "running" }],
      } as unknown as WorkflowSummary,
    ];
    const first = reconcileNativeWorkflowPhases(workflows, {});
    expect(first["wf1/p1"]).toEqual({ started: true, open: true });
    const second = reconcileNativeWorkflowPhases(workflows, first);
    expect(second).toBe(first);
    const empty = reconcileNativeWorkflowPhases([], first);
    expect(empty).not.toBe(first);
    expect(Object.keys(empty)).toEqual([]);
  });

  test("letGoHeldWorked removes held key and records letGo cleanly", () => {
    const held: { session: string; keys: ReadonlySet<string>; letGo?: ReadonlySet<string> } = {
      session: "s1",
      keys: new Set(["k1", "k2"]),
    };
    expect(letGoHeldWorked(held, "missing")).toBeUndefined();
    const next = letGoHeldWorked(held, "k1");
    expect(next).toBeDefined();
    expect(next!.keys.has("k1")).toBe(false);
    expect(next!.keys.has("k2")).toBe(true);
    expect(next!.letGo?.has("k1")).toBe(true);
  });
});
