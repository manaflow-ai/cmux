// l10n-allow-file: test fixture prompts, call titles and thoughts, not shipped UI.
// Leo, 2026-12-07: "thinking processes/the calls in teh gui chat disappear quite often as an agent e.g. clude is
// working. why? do i have a pr for that".
//
// A pane that watched a turn draw its thought and calls must keep drawing them till the turn ends. The work a pane
// holds as read (`readAtOpen`, direct.ts `noteReadWork`, turns.ts `withoutReadWork`) is for a chat opened mid-turn:
// the rows that came in a barrage at the open fold under "Working for". It was swept again whenever the pane read the
// turn as starting afresh: acpmux listing the chat idle for a moment (the turn reopened from its summary), or a
// socket drop whose reattach read the turn again. Each re-sweep marked every row the pane had already drawn live as
// read, so the thought and calls vanished mid-turn and came back only when it ended.
import { afterEach, expect, test } from "bun:test";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { FakeDaemon, VirtualClock, connectClient } from "../bench/stateGrowth";

const CHAT = "chat-live-work";
let clock: VirtualClock | undefined;

afterEach(() => {
  clock?.uninstall();
  clock = undefined;
  globalThis.cmuxExperiments = undefined;
});

async function liveTurn() {
  clock = new VirtualClock().install();
  // Each call draws on its own line while the turn runs (live-turn-work `open`), so the view names what draws.
  globalThis.cmuxExperiments = { "live-turn-work": "open" };
  const daemon = new FakeDaemon();
  let seq = 0;
  const at = () => clock!.now;
  const record = (kind: string, dir: string, msg: Record<string, unknown>): EventRecord => ({
    sessionId: CHAT,
    seq: ++seq,
    at: at(),
    dir,
    kind,
    msg,
  });
  const update = (u: Record<string, unknown>) => ({ method: "session/update", params: { sessionId: CHAT, update: u } });
  const thought = (text: string) =>
    record(
      "agent_thought_chunk",
      "in",
      update({ sessionUpdate: "agent_thought_chunk", content: { type: "text", text } }),
    );
  const call = (id: string, title: string) =>
    record(
      "tool_call",
      "in",
      update({
        sessionUpdate: "tool_call",
        toolCallId: id,
        title,
        kind: "execute",
        status: "completed",
        rawInput: { command: title },
      }),
    );
  const say = (text: string) =>
    record(
      "agent_message_chunk",
      "in",
      update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } }),
    );
  const summary = (extra: Record<string, unknown>) => ({
    sessionId: CHAT,
    cwd: "/home/dev/x",
    title: "x",
    harness: "claude",
    status: "idle",
    updatedAt: at(),
    activityAt: at(),
    createdAt: at(),
    turnCount: 1,
    ...extra,
  });
  // An ended turn first: the chat is open and attached, idle, when the next prompt goes in.
  daemon.add(summary({ turn: null }), [
    record("user_message", "mux", { text: "First", turnId: "t1" }),
    record("turn_started", "mux", { turnId: "t1" }),
    say("Done."),
    record("turn_result", "mux", { turnId: "t1", status: "completed" }),
  ]);
  const { client, rows } = await connectClient(daemon, CHAT, clock);
  const startedAt = at();
  const running = () => summary({ status: "running", turn: { turnId: "t2", startedAt } });
  daemon.push([
    record("user_message", "mux", { text: "Second", turnId: "t2" }),
    record("turn_started", "mux", { turnId: "t2" }),
  ]);
  daemon.changed(running());
  await clock.advance(50);
  daemon.push([thought("weighing-the-lanes"), call("c1", "probe-one"), call("c2", "probe-two")]);
  await clock.advance(50);
  const drawn = () => {
    const view = turnView(rows() as AcpmuxRow[], new Set(), { working: true, now: clock!.now });
    return JSON.stringify(view);
  };
  const expectWorkDrawn = (...titles: string[]) => {
    const text = drawn();
    for (const title of titles) expect(text).toContain(title);
  };
  return { client, daemon, clock, record, call, say, running, summary, drawn, expectWorkDrawn };
}

test("a watched turn keeps its thought and calls in sight", async () => {
  const run = await liveTurn();
  run.expectWorkDrawn("weighing-the-lanes", "probe-one", "probe-two");
  run.client.close();
});

test("acpmux listing the chat idle for a moment mid-turn keeps the drawn thought and calls in sight", async () => {
  const run = await liveTurn();
  run.expectWorkDrawn("weighing-the-lanes", "probe-one", "probe-two");
  // The summary says idle with no turn, then running the same turn again: the pane closes the turn and reopens it.
  run.daemon.changed(run.summary({ turn: null }));
  await run.clock.advance(50);
  run.daemon.changed(run.running());
  await run.clock.advance(50);
  run.daemon.push([run.call("c3", "probe-three")]);
  await run.clock.advance(50);
  run.expectWorkDrawn("weighing-the-lanes", "probe-one", "probe-two", "probe-three");
  run.client.close();
});

test("a call drawn while acpmux lists the chat idle mid-turn stays in sight when the turn runs again", async () => {
  const run = await liveTurn();
  run.daemon.changed(run.summary({ turn: null }));
  await run.clock.advance(50);
  // Drawn while the pane reads the turn as ended: the pane shows it in full. The message first, so the call opens a
  // work row of its own, one the pane never drew while it read the turn as running.
  run.daemon.push([run.say("Checking the lanes."), run.call("c3", "probe-during-idle")]);
  await run.clock.advance(50);
  run.expectWorkDrawn("probe-during-idle");
  run.daemon.changed(run.running());
  await run.clock.advance(50);
  run.daemon.push([run.call("c4", "probe-after")]);
  await run.clock.advance(50);
  run.expectWorkDrawn("weighing-the-lanes", "probe-one", "probe-two", "probe-during-idle", "probe-after");
  run.client.close();
});

test("a socket drop and reattach mid-turn keeps the drawn thought and calls in sight", async () => {
  const run = await liveTurn();
  run.expectWorkDrawn("weighing-the-lanes", "probe-one", "probe-two");
  run.daemon.drop();
  // A call the dropped connection never saw: the reattach reads it.
  run.daemon.push([run.call("c3", "probe-three")], false);
  await run.clock.advance(30_000);
  run.daemon.push([run.call("c4", "probe-four")]);
  await run.clock.advance(100);
  run.expectWorkDrawn("weighing-the-lanes", "probe-one", "probe-two", "probe-four");
  run.client.close();
});
