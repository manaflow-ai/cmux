// l10n-allow-file: test fixture tasks and commands, not shipped UI.
// The composer hat's "N subagents working" words go to the subagents (Leo, 2026-12-14: "still cant see
// subagent transcripts"): one opens it, several show the list (crownModel.ts `subagentWordsClick`).
import { expect, test } from "bun:test";
import { translate } from "../i18n";
import type { BackgroundCommand } from "../session-info/processes";
import { crownBadgeAgents, crownGroups, subagentWordsClick } from "./crownModel";
import { finishedTrayItems, trayItems, type TrayItem } from "./runningTray";
import type { TrayCard } from "./trayAttention";
import { trayHeadLine, trayHeadLineSplit } from "./trayHeadKinds";

const command = (id: string, state: BackgroundCommand["state"] = "running"): BackgroundCommand => ({
  id,
  command: `sleep ${id}`,
  state,
  processId: `proc-${id}`,
  startedAt: 1_794_000_000_000,
});
const subagent = (id: string, state = "running") => ({
  id,
  parent: null,
  name: id,
  state,
  startedAt: 1_794_000_000_000,
  ...(state === "running" ? {} : { endedAt: 1_794_000_100_000 }),
});
const none = new Set<string>();
const ids = (items: readonly TrayItem[]) => items.map((item) => item.id);

test("one running subagent: its words open it", () => {
  const items = trayItems([subagent("a")] as never, [command("1")], [], true);
  const split = trayHeadLineSplit(translate, { items, finished: [], waiting: none });
  expect(split).toMatchObject({ before: "", words: "1 subagent working", after: ", 1 background command running" });
  const click = subagentWordsClick(split.agents);
  expect(click.kind).toBe("open");
  expect(click.kind === "open" && click.item.kind === "agent" && click.item.agent.id).toBe("a");
});

test("several running subagents: their words show the list, never one of them", () => {
  const items = trayItems([subagent("a"), subagent("b"), subagent("c")] as never, [command("1")], [], true);
  const split = trayHeadLineSplit(translate, { items, finished: [], waiting: none });
  expect(split.words).toBe("3 subagents working");
  expect(ids(split.agents).sort()).toEqual(["a", "b", "c"]);
  expect(subagentWordsClick(split.agents)).toEqual({ kind: "list" });
});

test("the cut words rejoin to the line exactly, whatever comes before them", () => {
  const cases = [
    { items: trayItems([subagent("a"), subagent("b")] as never, [command("1"), command("2")], [], true), finished: [] },
    {
      items: trayItems([], [command("1")], [], true),
      finished: finishedTrayItems([subagent("done", "completed")] as never, []),
    },
    { items: [], finished: finishedTrayItems([subagent("x", "cancelled")] as never, []) },
  ];
  for (const { items, finished } of cases) {
    const split = trayHeadLineSplit(translate, { items, finished, waiting: none });
    expect(split.before + split.words + split.after).toBe(trayHeadLine(translate, { items, finished, waiting: none }));
    expect(split.words).not.toBe("");
  }
  // Commands first, the finished subagent's words after them, still its own target.
  const split = trayHeadLineSplit(translate, {
    items: trayItems([], [command("1")], [], true),
    finished: finishedTrayItems([subagent("done", "completed")] as never, []),
    waiting: none,
  });
  expect(split).toMatchObject({ before: "1 background command running, ", words: "1 subagent finished", after: "" });
  expect(subagentWordsClick(split.agents).kind).toBe("open");
});

test("running subagents' words come before what ended", () => {
  const items = trayItems([subagent("run")] as never, [], [], true);
  const finished = finishedTrayItems([subagent("d1", "completed"), subagent("d2", "completed")] as never, []);
  const split = trayHeadLineSplit(translate, { items, finished, waiting: none });
  expect(split.words).toBe("1 subagent working");
  expect(ids(split.agents)).toEqual(["run"]);
});

test("only commands: no subagent words, the whole line is the commands' (they keep expanding the list)", () => {
  const items = trayItems([], [command("1"), command("2")], [], true);
  const split = trayHeadLineSplit(translate, { items, finished: [], waiting: none });
  expect(split).toEqual({ before: "2 background commands running", words: "", after: "", agents: [] });
  expect(subagentWordsClick(split.agents)).toEqual({ kind: "list" });
});

test("a command or silent turn is never opened as a subagent", () => {
  const [commandItem] = trayItems([], [command("1")], [], true);
  expect(subagentWordsClick([commandItem!])).toEqual({ kind: "list" });
  expect(subagentWordsClick([])).toEqual({ kind: "list" });
});

test("the subagents' badge counts the running ones, else every listed one", () => {
  const card = (item: TrayItem, finished: boolean): TrayCard => ({ item, finished });
  const [run] = trayItems([subagent("run")] as never, [], [], true);
  const [done] = finishedTrayItems([subagent("done", "completed")] as never, []);
  const mixed = crownGroups([card(run!, false), card(done!, true)]);
  expect(ids(crownBadgeAgents(mixed))).toEqual(["run"]);
  expect(subagentWordsClick(crownBadgeAgents(mixed)).kind).toBe("open");
  const ended = crownGroups([
    card(done!, true),
    card(finishedTrayItems([subagent("d2", "completed")] as never, [])[0]!, true),
  ]);
  expect(ids(crownBadgeAgents(ended)).sort()).toEqual(["d2", "done"]);
});
