import { describe, expect, test } from "bun:test";
import { processesOf } from "../src/agent-session/acpmux/session-info/processes";
import { conversation } from "../src/pages/home-channels/daemonHome";

describe("wave 197 120Hz perf parity", () => {
  test("daemonHome conversation classifies direct, chief, and group without intermediate filter array", () => {
    const direct = conversation(
      {
        id: "c1",
        participants: [
          { id: "me", kind: "human", name: "You" },
          { id: "u2", kind: "human", name: "Alice" },
        ],
      },
      "me",
    );
    expect(direct.kind).toBe("direct");

    const chief = conversation(
      {
        id: "c2",
        participants: [
          { id: "me", kind: "human", name: "You" },
          { id: "ch1", kind: "agent", name: "Chief", agent_class: "mux" },
        ],
      },
      "me",
    );
    expect(chief.kind).toBe("chief");

    const group = conversation(
      {
        id: "c3",
        participants: [
          { id: "me", kind: "human", name: "You" },
          { id: "u2", kind: "human", name: "Alice" },
          { id: "u3", kind: "human", name: "Bob" },
        ],
      },
      "me",
    );
    expect(group.kind).toBe("group");
  });

  test("processesOf skips invalid entries and parses valid process records", () => {
    expect(processesOf(undefined, "s1")).toEqual([]);
    expect(processesOf({ processes: [] }, "s1")).toEqual([]);
    const parsed = processesOf(
      {
        processes: [
          null,
          { id: "p1", sessionId: "s1", command: "bun test", state: "running", startedAt: 1000 },
          { id: "p2", sessionId: "other", command: "ignored", state: "running", startedAt: 1001 },
        ],
      },
      "s1",
    );
    expect(parsed.length).toBe(1);
    expect(parsed[0]?.id).toBe("p1");
  });
});
