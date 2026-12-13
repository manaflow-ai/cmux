// l10n-allow-file: recorded subagent and transcript fixtures.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { SubagentFold, SUBAGENTS } from "../src/agent-session/acpmux/subagents/subagentFold";
import { withSubagentLines, type DoneLineCache } from "../src/agent-session/acpmux/subagents/runningTray";
import { SUBAGENT_DONE, SUBAGENT_STARTED } from "../src/agent-session/acpmux/subagents/subagentRows";
import { SubagentStartedLine } from "../src/agent-session/acpmux/subagents/SubagentStartedLine";
import { SubagentHarnessContext, SubagentNavContext } from "../src/agent-session/acpmux/subagents/subagentGroupModel";
import { turnView, WORKED } from "../src/agent-session/acpmux/conversation/turns";
import { layoutConversation, type AcpmuxRow } from "../src/agent-session/acpmux/model";
import { TRANSCRIPT_LINE_ROW } from "../src/agent-session/acpmux/transcriptGrid";
import { configureSenderIconLook, SENDER_ICON_BADGE_KEY } from "../src/agent-session/acpmux/subagents/senderIconLook";

const row = (id: string, kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  at: 0,
  version: 1,
  ...fields,
});
const prompt = row("prompt", "user", { text: "Review the changes" });
const call = row("tool", "activity", {
  at: 500,
  items: [
    {
      kind: "tool",
      text: "Read source",
      tool: { id: "read", title: "Read source", kind: "read", status: "completed" },
    },
  ],
});
const answer = row("answer", "assistant", {
  at: 5_000,
  text: "Both reviewers finished.",
  assistantPhase: "final_answer",
});
const summary = row("summary", "turnSummary", { at: 6_000, status: "completed", durationMs: 6_000, toolCount: 1 });

function recorded(harness: string) {
  const fold = new SubagentFold();
  const groups = new Map<string, AcpmuxRow>();
  const events: { seq: number; at: number; msg: Record<string, unknown> }[] = [];
  const feed = (sessionUpdate: string, subagents: Record<string, unknown>[]) => {
    const seq = events.length + 1;
    const update = { sessionUpdate };
    const event = {
      seq,
      at: seq * 1_000,
      msg: { method: "session/update", params: { update, _meta: { acpmux: { subagents } } } },
    };
    events.push(event);
    fold.reduce(event, update);
    for (const group of fold.takeRows()) groups.set(group.id, group);
  };
  feed("subagent_spawned", [
    { id: "review-a", parent: null, name: "Review A", task: "Dummy task one", state: "running", harness },
    { id: "review-b", parent: null, name: "Review B", task: "Dummy task two", state: "running", harness },
  ]);
  return { fold, groups, events, feed };
}

for (const harness of ["claude-opus-5-5", "codex"])
  test(`${harness}: actual metadata groups keep one batched start and both finishes through live completion and replay`, () => {
    const record = recorded(harness);
    const cache: DoneLineCache = new Map();
    const live = withSubagentLines([prompt, call, ...record.groups.values()], cache);
    const started = live.find((entry) => entry.kind === SUBAGENT_STARTED)!;
    expect(started.subagents?.map((agent) => agent.id)).toEqual(["review-a", "review-b"]);
    expect(live.some((entry) => entry.kind === SUBAGENT_DONE)).toBe(false);
    expect(live).toContain(call);
    record.feed("subagent_state_update", [{ id: "review-a", state: "completed" }]);
    record.feed("subagent_state_update", [{ id: "review-b", state: "completed" }]);
    const raw = [prompt, call, ...record.groups.values(), answer, summary];
    const completed = withSubagentLines(raw, cache);
    // The start line keeps its id and place; it is a new row once every subagent ended, so its line
    // can say they finished beside the closed fold.
    expect(started.startedAllEnded).toBeUndefined();
    const ended = completed.find((entry) => entry.kind === SUBAGENT_STARTED)!;
    expect(ended.id).toBe(started.id);
    expect(ended.startedAllEnded).toBe(true);
    expect(completed.filter((entry) => entry.kind === SUBAGENT_DONE)).toHaveLength(2);
    expect(raw.some((entry) => entry.kind === SUBAGENTS)).toBe(true);
    const closed = turnView(completed, new Set(), { agentFamily: harness, now: 10_000 });
    const opened = turnView(completed, new Set([`${WORKED}-${prompt.id}`]), { agentFamily: harness, now: 10_000 });
    for (const view of [closed, opened]) {
      expect(view.filter((entry) => entry.kind === SUBAGENT_STARTED)).toHaveLength(1);
    }
    // Once every one ended the start line says they finished (Leo, 2026-11-25: "dot on left weird"),
    // open or closed alike: opening the fold never turns it back into "started working" or moves its
    // faces (Lucas, 2026-11-28). It draws as the same row in both.
    const closedLine = closed.find((entry) => entry.kind === SUBAGENT_STARTED)!;
    const openedLine = opened.find((entry) => entry.kind === SUBAGENT_STARTED)!;
    expect(closedLine.startedEndedLine).toBe(true);
    expect(openedLine.startedEndedLine).toBe(true);
    expect(openedLine.version).toBe(closedLine.version);
    // A finished subagent's end is the turn's work, like a tool call's end: it folds with the turn and
    // opens with it (steeredHarnessEvents.test.tsx).
    expect(closed.filter((entry) => entry.kind === SUBAGENT_DONE)).toHaveLength(0);
    expect(opened.filter((entry) => entry.kind === SUBAGENT_DONE)).toHaveLength(2);
    expect(closed.some((entry) => entry.id === call.id)).toBe(false);
    expect(opened.some((entry) => entry.id === call.id)).toBe(true);
    const replay = new SubagentFold();
    const replayGroups = new Map<string, AcpmuxRow>();
    for (const event of record.events) {
      const update = (event.msg.params as { update: Record<string, unknown> }).update;
      replay.reduce(event, update);
      replay.reduce(event, update);
      for (const group of replay.takeRows()) replayGroups.set(group.id, group);
    }
    const replayed = withSubagentLines([prompt, call, ...replayGroups.values(), answer, summary]);
    expect(replayed.map((entry) => entry.id)).toEqual(completed.map((entry) => entry.id));
    expect(withSubagentLines(replayed)).toBe(replayed);
    const geometry = layoutConversation(closed, 760);
    for (const entry of closed.filter((entry) => entry.kind === SUBAGENT_STARTED || entry.kind === SUBAGENT_DONE))
      expect(geometry.heights[closed.indexOf(entry)]).toBe(TRANSCRIPT_LINE_ROW);
  });

test("queued placeholders and missing identities do not announce work", () => {
  const record = recorded("claude");
  const group = [...record.groups.values()][0]!;
  const agents = group.subagents!;
  const pending = {
    ...group,
    subagents: [
      { ...agents[0]!, state: "queued" },
      { ...agents[1]!, id: "" },
    ],
  };
  expect(withSubagentLines([prompt, pending]).some((entry) => entry.kind === SUBAGENT_STARTED)).toBe(false);
});

test("an actual same-ID resume keeps the original start and replaces its current finish", () => {
  const record = recorded("claude");
  record.feed("subagent_state_update", [
    { id: "review-a", state: "completed" },
    { id: "review-b", state: "completed" },
  ]);
  const cache: DoneLineCache = new Map();
  const first = withSubagentLines([prompt, ...record.groups.values()], cache);
  const started = first.find((entry) => entry.kind === SUBAGENT_STARTED);
  record.feed("subagent_state_update", [{ id: "review-a", state: "running" }]);
  const running = withSubagentLines([prompt, ...record.groups.values()], cache);
  // One start line, the same one: it no longer says all of them ended.
  expect(started?.startedAllEnded).toBe(true);
  const resumedStart = running.find((entry) => entry.kind === SUBAGENT_STARTED);
  expect(resumedStart?.id).toBe(started?.id);
  expect(resumedStart?.startedAllEnded).toBeUndefined();
  expect(running.filter((entry) => entry.kind === SUBAGENT_DONE).map((entry) => entry.subagents?.[0]?.id)).toEqual([
    "review-b",
  ]);
  record.feed("subagent_state_update", [{ id: "review-a", state: "completed" }]);
  const resumed = withSubagentLines([prompt, ...record.groups.values()], cache);
  expect(resumed.filter((entry) => entry.kind === SUBAGENT_STARTED)).toHaveLength(1);
  expect(resumed.find((entry) => entry.id === `${SUBAGENT_DONE}:review-a`)?.at).toBe(4_000);
  expect(new Set(resumed.map((entry) => entry.id)).size).toBe(resumed.length);
});

test("the batched start names both agents with their own marks and no disclosure", () => {
  const record = recorded("claude-opus-5-5");
  const started = withSubagentLines([...record.groups.values()])[0]!;
  configureSenderIconLook({ [SENDER_ICON_BADGE_KEY]: "diamond" });
  const html = renderToStaticMarkup(
    <SubagentHarnessContext.Provider value="claude">
      <SubagentStartedLine row={started} />
    </SubagentHarnessContext.Provider>,
  );
  configureSenderIconLook({});
  expect(html).toContain("Dummy task one");
  expect(html).toContain("Dummy task two");
  expect(html).toContain("started working");
  expect(html.match(/data-agent-tone=/g)).toHaveLength(2);
  expect(html).not.toContain("cv-agent-activity__chevron");
});

test("a start line beside a closed fold whose subagents all ended says they finished", () => {
  const record = recorded("claude-opus-5-5");
  const started = withSubagentLines([...record.groups.values()])[0]!;
  const html = renderToStaticMarkup(
    <SubagentHarnessContext.Provider value="claude">
      <SubagentStartedLine row={{ ...started, startedEndedLine: true }} />
    </SubagentHarnessContext.Provider>,
  );
  expect(html).toContain("Dummy task one");
  expect(html).toContain("finished");
  expect(html).not.toContain("started working");
});

// Lucas, 2026-11-28: a click on a face of "5 subagents finished" should not take you anywhere. While
// they work each face opens its subagent; once they all finished the faces only name them.
test("a finished crowd's faces open nothing, a working crowd's faces open their subagent", () => {
  const agents = ["a", "b", "c", "d", "e"].map((id, index) => ({
    id: `chat/toolu_${id}`,
    parent: null,
    name: `Agent ${id}`,
    task: `Task ${id}`,
    state: "completed" as const,
    startedAt: index,
    endedAt: 9_000,
  }));
  const crowd = row(`${SUBAGENT_STARTED}:crowd`, SUBAGENT_STARTED, { subagents: agents, startedNamed: 5 });
  const draw = (fields: Partial<AcpmuxRow>) =>
    renderToStaticMarkup(
      <SubagentNavContext.Provider value={() => {}}>
        <SubagentStartedLine row={{ ...crowd, ...fields }} />
      </SubagentNavContext.Provider>,
    );
  const finished = draw({ startedEndedLine: true });
  expect(finished).toContain("data-ended");
  expect(finished.match(/<span class="cv-subagent-started__face"/g)).toHaveLength(5);
  expect(finished).not.toContain('<button type="button" class="cv-subagent-started__face"');
  const working = draw({});
  expect(working).not.toContain("data-ended");
  expect(working.match(/<button type="button" class="cv-subagent-started__face"/g)).toHaveLength(5);
});

test("late kind and prompt metadata update a cached start label", () => {
  const record = recorded("claude");
  record.feed("subagent_spawned", [
    { id: "chat/toolu_review", name: "chat/toolu_alias", parent: null, state: "running" },
  ]);
  const cache: DoneLineCache = new Map();
  const read = () =>
    withSubagentLines([...record.groups.values()], cache).find((entry) => entry.kind === SUBAGENT_STARTED)!;
  const first = read();
  record.feed("subagent_state_update", [{ id: "chat/toolu_review", kind: "Explore" }]);
  const second = read();
  expect(second).not.toBe(first);
  expect(renderToStaticMarkup(<SubagentStartedLine row={second} />)).toContain("Explore");
  record.feed("subagent_state_update", [{ id: "chat/toolu_review", prompt: "Inspect the source\nReport findings" }]);
  const third = read();
  expect(third).not.toBe(second);
  expect(renderToStaticMarkup(<SubagentStartedLine row={third} />)).toContain("Inspect the source");
});
