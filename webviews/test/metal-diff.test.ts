// React's half of the Metal transcript's differential check (src/agent-session/acpmux/sim/metal/README.md), on
// Linux: every fixed chat and a run of seeded chats fold through the page's reducer and render through its row
// components without an error, the same way twice, and the dogfood-shaped chat draws React's rows in React's order
// (the Metal half is compared against these by AgentPaneMetalDiffTests on a Mac), and a running turn draws its
// "Working for" header with only the live call under it. The page arm's own half (test/support/metalDiffPage.ts) runs the
// stretched chats through the page's row source; what its list and its components disagree on is printed, the run is held
// to finishing every step.
import { beforeAll, describe, expect, test } from "bun:test";
import type { Entry } from "../src/agent-session/acpmux/sim/metal/compare";
import { fixtures } from "../src/agent-session/acpmux/sim/metal/fixtures";
import { installDom, reactRun } from "../src/agent-session/acpmux/sim/metal/react";
import { generate, pageActions, records, STRETCH } from "../src/agent-session/acpmux/sim/metal/streams";
import { pageRun } from "./support/metalDiffPage";

beforeAll(installDom);

const brief = (entries: readonly Entry[]) =>
  entries.map((entry) => `${entry.k}${entry.open ? "+" : ""}${entry.failed ? "!" : ""}:${entry.text.slice(0, 40)}`);

describe("Metal transcript differential check, React's half", () => {
  test("every fixed chat renders, the same twice", async () => {
    for (const fixture of fixtures()) {
      const first = await reactRun(fixture.records, fixture.sessionId, fixture.family);
      expect({ name: fixture.name, errors: first.errors }).toEqual({ name: fixture.name, errors: [] });
      expect(first.steps.length).toBe(fixture.records.length);
      const again = await reactRun(fixture.records, fixture.sessionId, fixture.family);
      expect(again.steps.map(brief)).toEqual(first.steps.map(brief));
    }
  }, 600_000);

  test("seeded chats render at every step", async () => {
    for (let seed = 0; seed < 24; seed += 1) {
      const chat = generate(seed);
      const list = records(chat);
      const run = await reactRun(list, list[0]?.sessionId ?? "", chat.family);
      expect({ seed, errors: run.errors }).toEqual({ seed, errors: [] });
      expect(run.steps.at(-1)!.some((entry) => entry.k === "prompt" || entry.k === "received")).toBe(true);
    }
  }, 600_000);

  test("the dogfood-shaped chat: the reply, its footer, the person's message, then the reply's last words", async () => {
    const fixture = fixtures().find((each) => each.name === "steered-heredoc-cancelled")!;
    const run = await reactRun(fixture.records, fixture.sessionId, fixture.family);
    const last = run.steps.at(-1)!;
    const steer = last.findIndex(
      (entry) => entry.k === "prompt" && entry.text === "also flag every jar older than five years",
    );
    expect(steer, brief(last).join("\n")).toBeGreaterThan(0);
    expect(last[steer - 1]!.k, brief(last).join("\n")).toBe("footer");
    expect(
      last.slice(0, steer).some((entry) => entry.k === "reply" && entry.text.includes("brassicas")),
      brief(last).join("\n"),
    ).toBe(true);
    const after = last.slice(steer + 1);
    // The words after the read start with a space in the records; React's paragraph drops it.
    const rest = after.find((entry) => entry.k === "reply" && entry.text.includes("since the move"));
    expect(rest, brief(last).join("\n")).toMatchObject({ lead: false });
    // The five calls in one closed group under the stopped turn's open fold.
    expect(
      after.find((entry) => entry.k === "group"),
      brief(last).join("\n"),
    ).toMatchObject({ text: "Ran # commands (# failed)", open: false });
    // When the fifth call starts, the four before it have ended: the "Working for" header, and at most the call
    // that runs; the finished ones are folded under the header.
    const starts = fixture.records.flatMap((record, index) => (record.kind === "tool_call" ? [index] : []));
    const fifth = run.steps[starts[4]!]!;
    expect(
      fifth.some((entry) => entry.k === "working"),
      brief(fifth).join(" | "),
    ).toBe(true);
    expect(fifth.filter((entry) => entry.k === "tool").length, brief(fifth).join(" | ")).toBeLessThanOrEqual(1);
    console.log(brief(last).join("\n"));
  }, 120_000);

  test("the stretched chats: late and broken equations, a prompt's code and table, a look change, a lost list", async () => {
    let actions = 0;
    let equations = 0;
    for (let seed = STRETCH; seed < STRETCH + 12; seed += 1) {
      const chat = generate(seed);
      const list = records(chat);
      const page = pageActions(chat);
      actions += page.length;
      equations += chat.turns
        .flatMap((turn) => turn.steps)
        .filter((step) => step.k === "say" && step.text.includes("$")).length;
      const run = await pageRun(list, list[0]?.sessionId ?? "", chat.family, page, () => true);
      expect(run.steps.length).toBe(list.length);
      expect(run.steps.some((step) => step.posts.length > 0)).toBe(true);
      expect(run.faults.filter((fault) => fault.cls === "run error")).toEqual([]);
      for (const fault of run.faults)
        console.log(`stretch ${seed} step ${fault.step}: rows ${fault.cls}: ${fault.detail}`);
      const react = await reactRun(list, list[0]?.sessionId ?? "", chat.family);
      expect({ seed, errors: react.errors }).toEqual({ seed, errors: [] });
    }
    expect(actions).toBeGreaterThan(0);
    expect(equations).toBeGreaterThan(0);
  }, 600_000);
});
