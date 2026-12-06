// Lawrence 2026-12-05: "condition on your history of decisions: if you wrote a prompt and manually
// changed it to Claude because you like Claude for these types of prompt, or to ChatGPT/Codex,
// predict that." The New Tab page learns each prompt's agent (harnessRouting.ts) and preselects the
// agent it predicts, with the reason on hover. Local only, bounded.
import { describe, expect, test } from "bun:test";
import {
  EMPTY_ROUTING,
  learnHarness,
  MAX_WEIGHTS,
  MIN_PICKS,
  predictHarness,
  readRouting,
  type RoutingModel,
  routingFeatures,
  writeRouting,
} from "../src/agent-session/acpmux/newtab/harnessRouting";

const AGENTS = ["claude", "codex"];
const NOW = new Date(2026, 11, 5, 14).getTime();
const at = (cwd?: string, last = "claude") => ({ ...(cwd ? { cwd } : {}), last, now: NOW });

/// The person's habit: Swift and build fixes go to Codex, writing and design to Claude, whatever the last pick.
const HABIT: [prompt: string, harness: string][] = [
  ["fix the swift build on the fleet", "codex"],
  ["fix flaky test in CmuxNextAgentPaneTests", "codex"],
  ["fix the cargo clippy warnings", "codex"],
  ["write release notes for the new tab", "claude"],
  ["write a short tweet about cmux", "claude"],
  ["design two variants of the sidebar", "claude"],
  ["fix the failing rust test in acpmux", "codex"],
  ["write the PR description for #75005", "claude"],
];

function trained(rounds = 3, last = (index: number) => (index % 2 ? "claude" : "codex")): RoutingModel {
  let model = EMPTY_ROUTING;
  let step = 0;
  for (let round = 0; round < rounds; round += 1)
    for (const [prompt, harness] of HABIT)
      model = learnHarness(model, prompt, harness, AGENTS, at(undefined, last(step++)));
  return model;
}

describe("routingFeatures", () => {
  test("first words by place and as a set, length band, link, folder, hour band, last pick", () => {
    expect(routingFeatures("Fix https://github.com/manaflow-ai/cmux/pull/1 now", at("/Users/me/fun/cmux/"))).toEqual([
      "bias",
      "w0:fix",
      "w:fix",
      "w1:https://github.com/manaflow-ai/cmux/pull/1",
      "w:https://github.com/manaflow-ai/cmux/pull/1",
      "w2:now",
      "w:now",
      "len:m",
      "url",
      "pr",
      "cwd:cmux",
      "h:3",
      "last:claude",
    ]);
  });
});

describe("predictHarness: the agent the page preselects", () => {
  const model = trained();
  const table: [prompt: string, last: string, expected: string | undefined][] = [
    ["fix the swift compile error", "claude", "codex"],
    ["write a blog post about the release", "codex", "claude"],
    ["fix the swift compile error", "codex", undefined],
    ["write a blog post about the release", "claude", undefined],
    ["", "claude", undefined],
  ];
  for (const [prompt, last, expected] of table) {
    test(`${JSON.stringify(prompt)} after ${last} → ${expected ?? "keep the last pick"}`, () => {
      expect(predictHarness(model, prompt, AGENTS, at(undefined, last))?.harness).toBe(expected);
    });
  }

  test("the reason names the word that led", () => {
    expect(predictHarness(model, "fix the swift compile error", AGENTS, at())?.reason).toEqual({
      kind: "word",
      word: "fix",
    });
  });

  test("a word that is not the first reads as prompts like this, never as how the prompt starts", () => {
    let model = EMPTY_ROUTING;
    for (let index = 0; index < 20; index += 1) {
      model = learnHarness(model, `please review item ${index}`, "codex", AGENTS, at(undefined, "claude"));
      model = learnHarness(model, `please write item ${index}`, "claude", AGENTS, at(undefined, "codex"));
    }
    const predicted = predictHarness(model, "please review the diff", AGENTS, at(undefined, "claude"));
    expect(predicted?.harness).toBe("codex");
    expect(predicted?.reason).toEqual({ kind: "habit" });
  });

  test("a folder's habit: prompts in one folder go to one agent", () => {
    let folders = EMPTY_ROUTING;
    for (let index = 0; index < 30; index += 1) {
      folders = learnHarness(
        folders,
        `update the thing ${index}`,
        "codex",
        AGENTS,
        at("/Users/me/fun/cmux-tui", "claude"),
      );
      folders = learnHarness(
        folders,
        `update the thing ${index}`,
        "claude",
        AGENTS,
        at("/Users/me/fun/site", "claude"),
      );
    }
    const predicted = predictHarness(folders, "update the readme", AGENTS, at("/Users/me/fun/cmux-tui", "claude"));
    expect(predicted?.harness).toBe("codex");
    expect(predicted?.reason).toEqual({ kind: "folder", folder: "cmux-tui" });
  });

  test("no prediction before MIN_PICKS picks, or with one agent installed", () => {
    let early = EMPTY_ROUTING;
    for (const [prompt, harness] of HABIT.slice(0, MIN_PICKS - 5))
      early = learnHarness(early, prompt, harness, AGENTS, at());
    expect(predictHarness(early, "fix the swift build", AGENTS, at())).toBe(undefined);
    expect(predictHarness(model, "fix the swift build", ["claude"], at())).toBe(undefined);
  });

  test("an agent no longer installed, or never picked, is never predicted", () => {
    expect(predictHarness(model, "fix the swift compile error", ["claude", "gemini"], at())).toBe(undefined);
    expect(predictHarness(model, "fix the swift compile error", ["claude", "codex", "gemini"], at())?.harness).toBe(
      "codex",
    );
  });
});

describe("learnHarness and the store", () => {
  test("learning is pure and counts picks", () => {
    const before = trained(1);
    const after = learnHarness(before, "fix it", "codex", AGENTS, at());
    expect(after.picks).toBe(before.picks + 1);
    expect(before).toEqual(trained(1));
  });

  test("weights stay bounded", () => {
    let model = EMPTY_ROUTING;
    for (let index = 0; index < 900; index += 1)
      model = learnHarness(
        model,
        `word${index} other${index} third${index}`,
        index % 2 ? "claude" : "codex",
        AGENTS,
        at(`/f/${index}`),
      );
    const count = Object.values(model.weights).reduce((sum, row) => sum + Object.keys(row).length, 0);
    expect(count).toBeLessThanOrEqual(MAX_WEIGHTS);
  });

  test("round trip through localStorage; another build's value reads as empty", () => {
    const items = new Map<string, string>();
    const store = {
      getItem: (key: string) => items.get(key) ?? null,
      setItem: (key: string, value: string) => void items.set(key, value),
    };
    const model = trained(1);
    writeRouting(model, store);
    expect(readRouting(store)).toEqual(model);
    items.set("cmux.agentPane.harnessRouting", JSON.stringify({ version: 9 }));
    expect(readRouting(store)).toEqual(EMPTY_ROUTING);
    items.set("cmux.agentPane.harnessRouting", "{not json");
    expect(readRouting(store)).toEqual(EMPTY_ROUTING);
  });
});

describe("keystroke cost", () => {
  test("a prediction per key stays far under the 8 ms budget", () => {
    const model = trained(20);
    const times: number[] = [];
    for (let index = 0; index < 400; index += 1) {
      const start = performance.now();
      predictHarness(model, `fix the swift build number ${index}`, AGENTS, at("/Users/me/fun/cmux"));
      times.push(performance.now() - start);
    }
    times.sort((a, b) => a - b);
    expect(times[Math.floor(times.length * 0.95)]!).toBeLessThan(1);
  });
});
