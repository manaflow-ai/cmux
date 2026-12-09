// l10n-allow-file: test commands, not shipped UI.
// The composer hat's one line (trayHeadKinds.ts `trayHeadLine`; Leo, 2026-11-25: "like claude code just
// has this and they tuck it at the very bottom of the transcript after the latest message").
import { expect, test } from "bun:test";
import { translate } from "../i18n";
import type { BackgroundCommand } from "../session-info/processes";
import { finishedTrayItems, trayItems } from "./runningTray";
import { trayHeadLine } from "./trayHeadKinds";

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

test("it says what runs in plain words, as Claude Code's line does", () => {
  const agents = Array.from({ length: 10 }, (_, index) => subagent(`a${index}`));
  const items = trayItems(agents as never, [command("1"), command("2")], [], true);
  expect(trayHeadLine(translate, { items, finished: [], waiting: none })).toBe(
    "10 subagents working, 2 background commands running",
  );
});

test("a part at 0 is left out, and one reads in the singular", () => {
  const items = trayItems([], [command("1")], [], true);
  expect(trayHeadLine(translate, { items, finished: [], waiting: none })).toBe("1 background command running");
  const agents = trayItems([subagent("a")] as never, [], [], true);
  expect(trayHeadLine(translate, { items: agents, finished: [], waiting: none })).toBe("1 subagent working");
});

test("nothing at all says nothing", () => {
  expect(trayHeadLine(translate, { items: [], finished: [], waiting: none })).toBe("");
});

test("with nothing running, a finished background command is the completion notice", () => {
  const finished = [command("1", "completed"), command("2", "completed")].map((ended) => ({
    kind: "command" as const,
    id: ended.id,
    command: ended,
  }));
  expect(trayHeadLine(translate, { items: [], finished, waiting: none })).toBe("2 background commands finished");
});

test("what ended is counted while something still runs, so the header agrees with its lines", () => {
  const items = trayItems([subagent("a")] as never, [], [], true);
  const finished = finishedTrayItems([subagent("b", "failed"), subagent("c", "completed")] as never, []);
  expect(trayHeadLine(translate, { items, finished, waiting: none })).toBe(
    "1 subagent working, 1 subagent finished, 1 failed",
  );
});

test("the reported hat: four commands running and a finished subagent's line read as five", () => {
  const items = trayItems([], [1, 2, 3, 4].map((n) => command(String(n), "running")) as never, [], true);
  const finished = finishedTrayItems([subagent("done", "completed")] as never, []);
  expect(trayHeadLine(translate, { items, finished, waiting: none })).toBe(
    "4 background commands running, 1 subagent finished",
  );
});

test("cancelled and disconnected subagents read as stopped, never finished", () => {
  const cancelled = finishedTrayItems(
    [subagent("a", "cancelled"), subagent("b", "cancelled"), subagent("c", "disconnected")] as never,
    [],
  );
  expect(trayHeadLine(translate, { items: [], finished: cancelled, waiting: none })).toBe("3 subagents stopped");

  const one = finishedTrayItems([subagent("a", "cancelled")] as never, []);
  expect(trayHeadLine(translate, { items: [], finished: one, waiting: none })).toBe("1 subagent stopped");
});

test("stopped background commands and mixed finished/stopped/failed subagents stay distinct", () => {
  const stoppedCommands = [command("1", "stopped"), command("2", "stopped")].map((ended) => ({
    kind: "command" as const,
    id: ended.id,
    command: ended,
  }));
  expect(trayHeadLine(translate, { items: [], finished: stoppedCommands, waiting: none })).toBe(
    "2 background commands stopped",
  );

  const items = trayItems([subagent("run")] as never, [], [], true);
  const finished = finishedTrayItems(
    [subagent("done", "completed"), subagent("stop", "cancelled"), subagent("fail", "failed")] as never,
    [],
  );
  expect(trayHeadLine(translate, { items, finished, waiting: none })).toBe(
    "1 subagent working, 1 subagent finished, 1 subagent stopped, 1 failed",
  );
});
