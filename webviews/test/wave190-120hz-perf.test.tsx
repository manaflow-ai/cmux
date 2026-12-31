import { describe, expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { ComposerQueue } from "../src/agent-session/acpmux/ComposerQueue";
import { SubagentTray } from "../src/agent-session/acpmux/subagents/SubagentTray";

describe("wave 190 120Hz perf parity", () => {
  test("ComposerQueue renders steering and queued items cleanly", () => {
    const html = renderToStaticMarkup(
      <ComposerQueue
        t={((key: string) => key) as unknown as Parameters<typeof ComposerQueue>[0]["t"]}
        queue={
          [
            { id: "q1", prompt: "First prompt", text: "First prompt", next: true },
            { id: "q2", prompt: "Second prompt", text: "Second prompt" },
          ] as unknown as Parameters<typeof ComposerQueue>[0]["queue"]
        }
      />,
    );
    expect(html).toContain("First prompt");
    expect(html).toContain("Second prompt");
  });

  test("SubagentTray renders empty and populated trays cleanly", () => {
    const empty = renderToStaticMarkup(
      <SubagentTray items={[]} finished={[]} working={false} waiting={new Set()} onOpen={() => {}} />,
    );
    expect(empty).toBe("");

    const active = renderToStaticMarkup(
      <SubagentTray
        items={
          [
            { kind: "agent", agent: { id: "a1", name: "Researcher", harness: "claude", working: true } },
          ] as unknown as Parameters<typeof SubagentTray>[0]["items"]
        }
        finished={
          [{ kind: "command", command: { id: "c1", title: "bun test", status: "completed" } }] as unknown as Parameters<
            typeof SubagentTray
          >[0]["finished"]
        }
        working
        waiting={new Set()}
        onOpen={() => {}}
      />,
    );
    expect(active.length).toBeGreaterThan(0);
  });
});
