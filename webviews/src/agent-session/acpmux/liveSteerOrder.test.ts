// Leo, 2026-11-12: his steer into a turn a background-task notice started drew AFTER the agent's
// answer to it, with the later turns under it too. The replayed log draws it right; this drives the
// LIVE path: the pane sends the steer itself, and its echo, steer_read and the turn end arrive live.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import type { AcpmuxRow } from "./model";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = { window: scope.window, document: scope.document, had: "window" in scope };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  if (saved.had) Object.assign(scope, { window: saved.window, document: saved.document });
  else {
    delete scope.window;
    delete scope.document;
  }
});

type Daemon = {
  emit: (target: string, step: unknown, at?: number) => void;
  touch: (target: string, fields: Record<string, unknown>, moved?: boolean) => void;
};
type Hooks = { answer: (method: string, params: any) => Promise<unknown> };

const STEER = 'should this really be labelled as "cmux"?';
const NOTICE =
  "[notice from acpmux] Background command finished: post #41694 SHIP (exit 0)\nTask bg-7e: post\nLast 1 lines of its output:\nok\n(bg_output reads all of it.)";
const INBOX =
  "[inbox] New messages from other agents in 1 thread.\n- 1 new in #41780 from lane: Pushed. (thread from:lane/pr:41780)";
const ANSWER = "No, it shouldn't say cmux. The label should name the background task.";
const LATER = "Your top-four priority list got split.";
const person = { origin: { actor: "person", verified: true } };
const inboxMeta = (id: string) => ({
  provenance: {
    kind: "inbox_notice",
    noticeId: id,
    threads: [
      {
        threadId: "from:lane/pr:41780",
        label: "#41780",
        new: 1,
        from: ["lane"],
        promptIds: ["x"],
        blocker: false,
        preview: "Pushed.",
      },
    ],
  },
});

const settle = async (done: () => boolean) => {
  for (let turns = 0; !done(); turns += 1) {
    if (turns > 20_000) throw new Error(`never settled: ${done.toString()}`);
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
};

type Variant = {
  /// When the pane's session/prompt RPC answers: before the echo, after it, after steer_read, at turn end, never.
  answer: "beforeEcho" | "afterEcho" | "afterRead" | "afterEnd" | "never";
  /// The echo's promptId: the pane's, or none (an older acpmux, a capped record).
  echoPromptId?: boolean;
  /// steer_read before or after the first tool call after the echo.
  readFirst?: boolean;
  /// The turn ends before the echo arrives.
  endBeforeEcho?: boolean;
  /// acpmux logs a `queued` record for the steer.
  queued?: boolean;
  /// The RPC answers with stopReason "steered".
  steered?: boolean;
  /// No echo arrives live at all (the pane's stream lost it).
  noEcho?: boolean;
  /// acpmux logs the echo but this pane's stream drops it (a slow client): the turn's re-read finds it.
  dropEcho?: boolean;
  /// The steer carries an image, as Leo's did.
  image?: boolean;
  /// The pane sends it as a plain prompt (it did not see the turn running); acpmux makes it a steer.
  plain?: boolean;
  /// A rebuild (reconnect / lag resync) mid-turn, after the steer was sent.
  rebuildMidTurn?: "beforeEcho" | "afterEcho";
  /// acpmux holds the steer until its turn shows (`queued.steerOnStart`, hub/turns.rs
  /// `steer_on_start`), then lets it go (`dequeued`) and steers it in.
  startSteer?: boolean;
  refuseCorrection?: boolean;
  refuseAfterEcho?: boolean;
  resubmit?: boolean;
  observer?: boolean;
  unconfirmed?: boolean;
};

async function drive(v: Variant) {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { turnView, turnViewFrom } = await import("./conversation/turns");
  const folds = new Set<string>();
  let live: ReturnType<typeof turnViewFrom> | undefined;
  const rpc: { params?: any; resolve?: (value: unknown) => void } = {};
  let socket!: InstanceType<typeof MockAcpmuxSocket>;
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = (method, params) => {
        if (method !== "session/prompt") return answer(method, params);
        rpc.params = params;
        return new Promise((resolve) => (rpc.resolve = resolve));
      };
    }
  }
  let rows: readonly AcpmuxRow[] = [];
  let shown: any;
  /// Every snapshot after the send: did the steer show in the queue, did its bubble leave.
  const watch = { sent: false, queued: false, bubbleSeen: false, bubbleLeft: false };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      shown = snapshot;
      rows = snapshot.rows;
      if (watch.sent) {
        if ((snapshot.queue ?? []).some((entry: { id: string }) => entry.id === "s1")) watch.queued = true;
        const bubble = snapshot.rows.some((row) => row.kind === "user" && (row.text ?? "").includes(STEER));
        if (bubble) watch.bubbleSeen = true;
        else if (watch.bubbleSeen) watch.bubbleLeft = true;
      }
      // As App.tsx draws it: each snapshot's turns built on the last one's.
      live = turnViewFrom(
        snapshot.rows,
        folds as never,
        {
          working: snapshot.isWorking,
          clockOffset: snapshot.clockOffsetMs,
          turnStartedAtMs: snapshot.turnStartedAtMs,
          agentFamily: "claude",
          waitingSteers: snapshot.waitingSteers,
        } as never,
        live,
      );
    },
    undefined,
    () => (socket = new Held()) as unknown as WebSocket,
  );
  const id = mockHost.sessionId!;
  const daemon = socket as unknown as Daemon;
  await settle(() => shown?.summary !== undefined);
  const mux = (kind: string, msg: unknown) => daemon.emit(id, { mux: kind, msg });
  const update = (sessionUpdate: string, rest: unknown) =>
    daemon.emit(id, { update: { sessionUpdate, ...(rest as object) } });
  const say = (text: string, messageId: string) =>
    update("agent_message_chunk", { messageId, content: { type: "text", text } });
  const call = (toolCallId: string, title: string) => {
    update("tool_call", { toolCallId, title, kind: "execute", status: "in_progress" });
    update("tool_call_update", { toolCallId, status: "completed" });
  };
  const has = (text: string) => rows.some((row) => (row.text ?? "").includes(text));
  const answerRpc = () => rpc.resolve?.({ stopReason: v.steered ? "steered" : "end_turn" });

  // t1: a background task's notice opens the turn.
  mux("queued", { text: NOTICE, promptId: "bg-done-1", client: "acpmux" });
  mux("dequeued", { promptId: "bg-done-1" });
  daemon.touch(id, { status: "running", turn: { turnId: "t1" } });
  mux("user_message", { text: NOTICE, promptId: "bg-done-1", client: "acpmux", turnId: "t1" });
  mux("turn_started", { promptId: "bg-done-1", turnId: "t1" });
  call("c1", "gh pr view 41694");
  say("Checking the post. ", "m0");
  await settle(() => has("Checking the post."));

  // The person steers from the pane.
  const image = {
    id: "image-1",
    kind: "image" as const,
    name: "shot.png",
    mimeType: "image/png",
    size: 12,
    data: "aGVsbG8=",
  };
  watch.sent = true;
  const sent = v.observer
    ? Promise.resolve()
    : client.send(STEER, v.image ? [image] : [], "s1", undefined, undefined, !v.plain).catch(() => undefined);
  if (!v.observer) await settle(() => rpc.params !== undefined && (has(STEER) || (shown.queue ?? []).length > 0));
  if (v.startSteer) {
    const client_ = "cmux-react-agent-pane#01a1ce";
    mux("queued", { text: STEER, promptId: "s1", client: client_, turnId: "t1", steerOnStart: true, position: 1 });
    if (v.refuseCorrection) {
      mux("prompt_refused", {
        promptId: "s1",
        steerTurnId: "t1",
        errorCode: "correction_incomplete",
        error: "daemon diagnostic",
      });
      try {
        await settle(() => rows.some((row) => row.delivery?.state === "failed"));
        return { rows, drawn: turnView(rows, new Set(), { agentFamily: "claude" }), live: live!.rows, watch };
      } finally {
        client.close?.();
      }
    }
    mux("dequeued", { promptId: "s1", turnId: "t1" });
  }
  if (v.queued) mux("queued", { text: STEER, promptId: "s1", client: "cmux-react-agent-pane#01a1ce" });
  if (v.answer === "beforeEcho") answerRpc();
  const rebuild = () => (client as unknown as { rebuild(): void }).rebuild();
  if (v.rebuildMidTurn === "beforeEcho") rebuild();
  const echo = () =>
    (v.dropEcho ? (step: unknown) => (socket as any).record(id, step) : (step: unknown) => daemon.emit(id, step))({
      mux: "user_message",
      msg: {
        text: STEER,
        ...(v.echoPromptId === false ? {} : { promptId: "s1" }),
        steer: true,
        turnId: "t1",
        client: "cmux-react-agent-pane#01a1ce",
        _meta: person,
        ...(v.image ? { images: [{ id: "image-1", mimeType: "image/png", name: "shot.png" }] } : {}),
      },
    });
  const end1 = () => {
    mux("turn_end", { turnId: "t1", stopReason: "end_turn" });
    mux("turn_result", { status: "completed", promptId: "bg-done-1", turnId: "t1" });
  };
  if (!v.endBeforeEcho && !v.noEcho) echo();
  if (v.answer === "afterEcho") answerRpc();
  if (v.refuseAfterEcho) {
    mux("prompt_refused", {
      promptId: "s1",
      steerTurnId: "t1",
      errorCode: v.unconfirmed ? "correction_unconfirmed" : "correction_incomplete",
      error: "daemon diagnostic",
    });
    if (v.resubmit) {
      end1();
      mux("user_message", { promptId: "s1", turnId: "t3", text: "Use the revised instructions.", _meta: person });
      mux("turn_started", { promptId: "s1", turnId: "t3" });
      if (v.rebuildMidTurn === "afterEcho") {
        await settle(() => has("Use the revised instructions."));
        rebuild();
      }
    }
    say("Resumed original task.", "resumed");
    try {
      await settle(() => has("Resumed original task."));
      return { rows, drawn: turnView(rows, new Set(), { agentFamily: "claude" }), live: live!.rows, watch };
    } finally {
      client.close?.();
    }
  }
  if (v.rebuildMidTurn === "afterEcho") rebuild();
  if (v.readFirst) mux("steer_read", { promptId: "s1", turnId: "t1" });
  call("c2", "glaeda-gh status");
  if (!v.readFirst) mux("steer_read", { promptId: "s1", turnId: "t1" });
  if (v.answer === "afterRead") answerRpc();
  call("c3", "SendMessage");
  say(ANSWER, "m1");
  end1();
  if (v.endBeforeEcho) echo();
  if (v.answer === "afterEnd") answerRpc();

  // t2: an inbox notice opens the next turn, another arrives as a steer into it.
  mux("user_message", {
    text: INBOX,
    promptId: "inbox-1",
    client: "acpmux",
    turnId: "t2",
    _meta: inboxMeta("inbox-1"),
  });
  mux("turn_started", { promptId: "inbox-1", turnId: "t2" });
  call("c4", "SendMessage");
  say(LATER, "m2");
  mux("turn_end", { turnId: "t2" });
  mux("turn_result", { status: "completed", promptId: "inbox-1", turnId: "t2" });
  daemon.touch(id, { status: "idle", turn: undefined });
  await settle(() => has(LATER));
  // A dropped echo: the turn's re-read (checkFinishedTurn) brings it back.
  if (v.dropEcho) await settle(() => rows.some((row) => row.kind === "user" && row.promptId === "s1"));
  void sent;
  const drawn = turnView(rows, new Set(), { agentFamily: "claude" });
  client.close?.();
  return { rows, drawn, live: live!.rows, watch };
}

const where = (list: readonly AcpmuxRow[], text: string) =>
  list.findIndex((row) => JSON.stringify(row).includes(JSON.stringify(text).slice(1, -1)));

const variants: Record<string, Variant> = {
  "rpc answers before the echo": { answer: "beforeEcho" },
  "rpc answers after the echo": { answer: "afterEcho" },
  "rpc answers after steer_read": { answer: "afterRead" },
  "rpc answers at the turn end": { answer: "afterEnd" },
  "rpc answers steered after steer_read": { answer: "afterRead", steered: true },
  "rpc never answers": { answer: "never" },
  "echo without promptId": { answer: "afterRead", echoPromptId: false },
  "steer_read before the first tool call": { answer: "afterRead", readFirst: true },
  "queued record for the steer": { answer: "afterRead", queued: true },
  "turn ends before the echo": { answer: "afterEnd", endBeforeEcho: true },
  "no echo live": { answer: "afterRead", noEcho: true },
  "echo dropped live, the turn's re-read finds it": { answer: "afterRead", dropEcho: true },
  "echo dropped live, rpc never answers": { answer: "never", dropEcho: true },
  "with an image": { answer: "afterRead", image: true },
  "sent as a plain prompt, acpmux steers it": { answer: "afterRead", plain: true },
  "sent as a plain prompt, rpc answers at the end": { answer: "afterEnd", plain: true },
  "rebuild mid-turn before the echo": { answer: "afterRead", rebuildMidTurn: "beforeEcho" },
  "rebuild mid-turn after the echo": { answer: "afterRead", rebuildMidTurn: "afterEcho" },
  "acpmux held the steer until its turn showed": { answer: "afterRead", startSteer: true },
};

// Leo, 2026-11-24: "my message passes through the composer hat/composer area and it looks like it
// goes through the queue and THEN goes properly... whih is wrong. my mode is steer right now". A
// steer acpmux holds until its turn shows keeps its one bubble from the send on: never a queue row,
// never a bubble that leaves and comes back.
for (const answer of ["beforeEcho", "afterEcho", "afterRead", "afterEnd", "never"] as const)
  test(`a steer acpmux holds for its turn never passes through the queue: rpc ${answer}`, async () => {
    const { watch } = await drive({ answer, startSteer: true });
    expect(watch.bubbleSeen).toBe(true);
    expect(watch.queued).toBe(false);
    expect(watch.bubbleLeft).toBe(false);
  });

test("an incomplete correction leaves one failed bubble with resend advice in its sending pane", async () => {
  const { translate } = await import("./i18n");
  const { rows } = await drive({ answer: "never", startSteer: true, refuseCorrection: true });
  const corrections = rows.filter((row) => row.kind === "user" && row.text === STEER);
  expect(corrections).toHaveLength(1);
  const message = translate("queue.correctionIncomplete");
  expect(corrections[0]?.delivery?.error).toBe(message);
  expect(rows.some((row) => row.kind === "notice" && row.text === message)).toBe(false);
});

test("a correction refused after its echo still tells its sender to resend", async () => {
  const { translate } = await import("./i18n");
  const { rows } = await drive({ answer: "afterEcho", steered: true, refuseAfterEcho: true });
  const advice = translate("queue.correctionIncomplete");
  expect(rows.filter((row) => row.kind === "notice" && row.text === advice)).toHaveLength(1);
});

test("resubmitting the same ID after an incomplete steer displays the actual replacement", async () => {
  const { rows } = await drive({ answer: "afterEcho", steered: true, refuseAfterEcho: true, resubmit: true });
  const replacements = rows.filter((row) => row.kind === "user" && row.text === "Use the revised instructions.");
  expect(replacements).toHaveLength(1);
  expect(replacements[0]?.incoming?.kind).not.toBe("hidden");
});

test("a full rebuild keeps both sides of a refused and resubmitted correction", async () => {
  const { translate } = await import("./i18n");
  const { rows } = await drive({
    answer: "afterEcho",
    steered: true,
    refuseAfterEcho: true,
    resubmit: true,
    rebuildMidTurn: "afterEcho",
  });
  const advice = translate("queue.correctionIncomplete");
  expect(rows.filter((r) => r.text === advice)).toHaveLength(1);
  const before = where(rows, STEER);
  const notice = where(rows, advice);
  const after = where(rows, "Use the revised instructions.");
  expect(before).toBeGreaterThanOrEqual(0);
  expect(notice).toBeGreaterThan(before);
  expect(after).toBeGreaterThan(notice);
});

test("an observing pane rebuild keeps both sides of a refused and resubmitted correction", async () => {
  const { translate } = await import("./i18n");
  const { rows } = await drive({
    answer: "afterEcho",
    steered: true,
    refuseAfterEcho: true,
    observer: true,
    resubmit: true,
    rebuildMidTurn: "afterEcho",
  });
  const advice = translate("queue.correctionIncomplete");
  expect(rows.filter((r) => r.text === advice)).toHaveLength(1);
  const before = where(rows, STEER);
  const notice = where(rows, advice);
  const after = where(rows, "Use the revised instructions.");
  expect(before).toBeGreaterThanOrEqual(0);
  expect(notice).toBeGreaterThan(before);
  expect(after).toBeGreaterThan(notice);
});

test("an uncertain correction asks the person to check for effects before resending", async () => {
  const { translate } = await import("./i18n");
  const { rows } = await drive({ answer: "never", observer: true, refuseAfterEcho: true, unconfirmed: true });
  const advice = translate("queue.correctionUnconfirmed");
  expect(advice).not.toBe("queue.correctionUnconfirmed");
  expect(rows.filter((r) => r.text === advice)).toHaveLength(1);
  expect(rows.find((r) => r.text === STEER)?.steer).toBeUndefined();
});

for (const [name, variant] of Object.entries(variants))
  test(`a steer sent live into a notice-started turn draws above its answer: ${name}`, async () => {
    const { rows, drawn, live } = await drive(variant);
    const order = (list: readonly AcpmuxRow[]) => ({
      notice: where(list, "Background command finished"),
      steer: where(list, STEER),
      answer: where(list, ANSWER),
      inbox: where(list, "#41780"),
      later: where(list, LATER),
    });
    const r = order(rows);
    const d = order(drawn);
    const l = order(live);
    const dump = (list: readonly AcpmuxRow[]) =>
      list
        .map((row) => `${row.kind} ${row.id} ${JSON.stringify((row.text ?? "").slice(0, 40))} ${row.steer ?? ""}`)
        .join("\n");
    const ok = (o: typeof r) =>
      o.steer >= 0 && o.notice < o.steer && o.steer < o.answer && o.answer < o.later && o.steer < o.inbox;
    if (!ok(r) || !ok(d) || JSON.stringify(l) !== JSON.stringify(d))
      console.log(`--rows\n${dump(rows)}\n--drawn\n${dump(drawn)}\n--live\n${dump(live)}`);
    expect(r.steer).toBeGreaterThan(r.notice);
    expect(r.steer).toBeLessThan(r.answer);
    expect(r.steer).toBeLessThan(r.inbox);
    expect(d.steer).toBeGreaterThanOrEqual(0);
    expect(d.steer).toBeLessThan(d.later);
    expect(d.steer).toBeLessThan(d.inbox);
    // The pane's incremental view draws what a fresh one does.
    expect(l).toEqual(d);
  });

// The class: random combinations of when the pane's prompt call answers, whether the echo comes
// before or after the turn's end, where steer_read falls, a queued record, an image and a rebuild.
// The steer always draws inside its turn, above the answer and the next turn.
function pick(seed: number) {
  let state = seed >>> 0;
  return <T>(options: readonly T[]): T => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return options[state % options.length]!;
  };
}
const answers = ["beforeEcho", "afterEcho", "afterRead", "afterEnd", "never"] as const;
for (let seed = 1; seed <= 24; seed += 1) {
  const one = pick(seed);
  const endBeforeEcho = one([true, false]);
  const variant: Variant = {
    answer: one(answers),
    endBeforeEcho,
    readFirst: one([true, false]),
    queued: one([true, false]),
    image: one([true, false]),
    // A rebuild before an echo that comes after the turn's end is the other way a steer was placed last.
    rebuildMidTurn: one([undefined, "beforeEcho", ...(endBeforeEcho ? [] : (["afterEcho"] as const))]),
  };
  test(`a steer draws inside its turn for any live order (seed ${seed})`, async () => {
    const { rows, drawn, live } = await drive(variant);
    const steer = where(drawn, STEER);
    expect(where(rows, STEER), JSON.stringify(variant)).toBeLessThan(where(rows, ANSWER));
    expect(steer, JSON.stringify(variant)).toBeGreaterThanOrEqual(0);
    expect(steer, JSON.stringify(variant)).toBeLessThan(where(drawn, LATER));
    expect(steer, JSON.stringify(variant)).toBeLessThan(where(drawn, "#41780"));
    expect(where(live, STEER)).toBe(steer);
  });
}

test("clicking Steer on a previously-queued prompt places it below intervening assistant messages instead of teleporting back", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const { turnView, turnViewFrom } = await import("./conversation/turns");
  const folds = new Set<string>();
  let live: ReturnType<typeof turnViewFrom> | undefined;
  const rpc: { params?: any; resolve?: (value: unknown) => void } = {};
  let socket!: InstanceType<typeof MockAcpmuxSocket>;
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = (method, params) => {
        if (method !== "session/prompt") return answer(method, params);
        rpc.params = params;
        return new Promise((resolve) => (rpc.resolve = resolve));
      };
    }
  }
  let rows: readonly AcpmuxRow[] = [];
  let shown: any;
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      shown = snapshot;
      rows = snapshot.rows;
      live = turnViewFrom(
        snapshot.rows,
        folds as never,
        {
          working: snapshot.isWorking,
          clockOffset: snapshot.clockOffsetMs,
          turnStartedAtMs: snapshot.turnStartedAtMs,
          agentFamily: "antigravity",
          waitingSteers: snapshot.waitingSteers,
        } as never,
        live,
      );
    },
    undefined,
    () => (socket = new Held()) as unknown as WebSocket,
  );
  try {
    const id = mockHost.sessionId!;
    const daemon = socket as unknown as Daemon;
    await settle(() => shown?.summary !== undefined);
    const mux = (kind: string, msg: unknown) => daemon.emit(id, { mux: kind, msg });
    const update = (sessionUpdate: string, rest: unknown) =>
      daemon.emit(id, { update: { sessionUpdate, ...(rest as object) } });
    const say = (text: string, segment: string) =>
      daemon.emit(id, {
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
        _meta: { acpmux: { segment } },
      });
    const call = (toolCallId: string, title: string) => {
      update("tool_call", { toolCallId, title, kind: "execute", status: "in_progress" });
      update("tool_call_update", { toolCallId, status: "completed" });
    };
    const has = (text: string) => rows.some((row) => (row.text ?? "").includes(text));

    // Turn t1 begins and streams an initial reply.
    daemon.touch(id, { status: "running", turn: { turnId: "t1" } });
    mux("user_message", { text: "Run waves", promptId: "p-1", turnId: "t1", _meta: person });
    mux("turn_started", { promptId: "p-1", turnId: "t1" });
    say("Initial status before follow-up.", "t1.b.1");
    await settle(() => has("Initial status before follow-up."));

    // 1. User sends Annotation 1 as a steer -> optimistic row local-ee6a3221 records sentPlaces.
    const sent = client.send("Annotation 1", [], "ee6a3221", undefined, undefined, true).catch(() => undefined);
    await settle(() => rpc.params !== undefined && has("Annotation 1"));

    // 2. acpmux queues it instead of steering immediately -> optimistic row is settled into queue.
    mux("queued", { text: "Annotation 1", promptId: "ee6a3221", client: "cmux-react-agent-pane#01a1ce" });
    rpc.resolve?.({ stopReason: "queued" });
    await settle(() => (shown.queue ?? []).some((entry: { id: string }) => entry.id === "ee6a3221"));
    expect(has("Annotation 1")).toBe(false);

    // 3. Minutes later in the same turn, Gemini emits 5 assistant messages.
    const intervening = [
      "Wave 60B complete.",
      "Wave 60C complete.",
      "Wave 60F complete.",
      "MERGED PR #87000.",
      "Independent Reviewer approved.",
    ];
    intervening.forEach((msg, index) => {
      call(`c-wave-${index}`, `step ${index}`);
      say(msg, `t1.b.${index + 2}`);
    });
    await settle(() => has("Independent Reviewer approved."));

    // 4. User clicks Steer on the queued Annotation 1 -> dequeued + user_message (steer: true, sendNow: true).
    mux("dequeued", { promptId: "ee6a3221" });
    mux("user_message", {
      text: "Annotation 1",
      promptId: "ee6a3221",
      steer: true,
      sendNow: true,
      turnId: "t1",
      client: "cmux-react-agent-pane#01a1ce",
      _meta: person,
    });
    mux("steer_read", { promptId: "ee6a3221", turnId: "t1" });
    say("Addressing Annotation 1 now.", "t1.b.7");
    mux("turn_end", { turnId: "t1", stopReason: "end_turn" });
    mux("turn_result", { status: "completed", promptId: "p-1", turnId: "t1" });
    daemon.touch(id, { status: "idle", turn: undefined });
    await settle(() => has("Addressing Annotation 1 now."));
    void sent;

    const assertOrder = (list: readonly AcpmuxRow[], label: string) => {
      const annAt = where(list, "Annotation 1");
      const replyAt = where(list, "Addressing Annotation 1 now.");
      expect(annAt, `${label}: Annotation 1 present`).toBeGreaterThanOrEqual(0);
      for (const msg of intervening) {
        const msgAt = where(list, msg);
        expect(msgAt, `${label}: ${msg} present`).toBeGreaterThanOrEqual(0);
        expect(annAt, `${label}: Annotation 1 must stay below ${msg}`).toBeGreaterThan(msgAt);
      }
      expect(annAt, `${label}: Annotation 1 above its reply`).toBeLessThan(replyAt);
    };

    assertOrder(rows, "rows");
    assertOrder(turnView(rows, new Set(), { agentFamily: "antigravity" }), "drawn");
    assertOrder(live!.rows, "live");

    // Rebuilding the transcript must keep Annotation 1 below the intervening messages too.
    (client as unknown as { rebuild(): void }).rebuild();
    assertOrder(rows, "rows after rebuild");
    assertOrder(turnView(rows, new Set(), { agentFamily: "antigravity" }), "drawn after rebuild");
  } finally {
    client.close?.();
  }
});

test("accepted steerOnStart preserves its sent place above later assistant messages across rebuild", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const rpc: { params?: any; resolve?: (value: unknown) => void } = {};
  let socket!: InstanceType<typeof MockAcpmuxSocket>;
  class Held extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as unknown as Hooks;
      const answer = hooks.answer.bind(this);
      hooks.answer = (method, params) => {
        if (method !== "session/prompt") return answer(method, params);
        rpc.params = params;
        return new Promise((resolve) => (rpc.resolve = resolve));
      };
    }
  }
  let rows: readonly AcpmuxRow[] = [];
  let shown: any;
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      shown = snapshot;
      rows = snapshot.rows;
    },
    undefined,
    () => (socket = new Held()) as unknown as WebSocket,
  );
  try {
    const id = mockHost.sessionId!;
    const daemon = socket as unknown as Daemon;
    await settle(() => shown?.summary !== undefined);
    const mux = (kind: string, msg: unknown) => daemon.emit(id, { mux: kind, msg });
    const say = (text: string, messageId: string) =>
      daemon.emit(id, { update: { sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text } } });
    const has = (text: string) => rows.some((row) => (row.text ?? "").includes(text));

    daemon.touch(id, { status: "running", turn: { turnId: "t1" } });
    mux("user_message", { text: "Start task", promptId: "p-1", turnId: "t1", _meta: person });
    mux("turn_started", { promptId: "p-1", turnId: "t1" });
    say("Opening message.", "m-open");
    await settle(() => has("Opening message."));

    // User sends steer; acpmux holds it with steerOnStart while assistant emits a message before the echo.
    const sent = client.send("Keep me above", [], "sos-1", undefined, undefined, true).catch(() => undefined);
    await settle(() => rpc.params !== undefined && has("Keep me above"));
    mux("queued", {
      text: "Keep me above",
      promptId: "sos-1",
      client: "cmux-react-agent-pane#01a1ce",
      turnId: "t1",
      steerOnStart: true,
      position: 1,
    });
    say("Arrived between send and echo.", "m-between");
    await settle(() => has("Arrived between send and echo."));

    mux("dequeued", { promptId: "sos-1", turnId: "t1" });
    mux("user_message", {
      text: "Keep me above",
      promptId: "sos-1",
      steer: true,
      turnId: "t1",
      client: "cmux-react-agent-pane#01a1ce",
      _meta: person,
    });
    rpc.resolve?.({ stopReason: "steered" });
    mux("steer_read", { promptId: "sos-1", turnId: "t1" });
    say("Answer to steer.", "m-answer");
    await settle(() => has("Answer to steer."));
    void sent;

    expect(where(rows, "Keep me above")).toBeLessThan(where(rows, "Arrived between send and echo."));
    // Rebuilding replays queued(steerOnStart) -> dequeued -> user_message and must keep sentPlaces intact.
    (client as unknown as { rebuild(): void }).rebuild();
    expect(where(rows, "Keep me above")).toBeLessThan(where(rows, "Arrived between send and echo."));
    // Second rebuild stays idempotent.
    (client as unknown as { rebuild(): void }).rebuild();
    expect(where(rows, "Keep me above")).toBeLessThan(where(rows, "Arrived between send and echo."));
  } finally {
    client.close?.();
  }
});
