import { describe, expect, test } from "bun:test";
import { assertFSM, exploreFSM, formatCounterexample } from "./support/fsmModelCheck";
import { keptPaneSubagent, ownLogRetryDelay } from "../src/agent-session/acpmux/subagents/subagentPaneKeep";
import { liveAutoResume, turnPhase, type TurnPhase } from "../src/agent-session/acpmux/turnPhase";
import { linkUp, type QueuedPrompt } from "../src/agent-session/acpmux/model";
import { runsNext, TurnHandover } from "../src/agent-session/acpmux/composer/turnHandover";
import {
  DEFINITELY_OVERFLOWS_UNLOADED,
  forgetOpenHolds,
  openHeld,
  openHoldNext,
  openHoldRanOut,
  openRestsAtTop,
  openShown,
  type OpenHold,
} from "../src/agent-session/acpmux/transcript/openHold";
import {
  HIDDEN_DROP,
  landDropOverlay,
  landingDeadlineMs,
  sameDropState,
  stepDropOverlay,
  type DropOverlayState,
} from "../src/agent-session/acpmux/composer/dropOverlayState";
import { DWELL_MS, HOLD_MS, LINGER_MS, TurnPresence } from "../src/agent-session/acpmux/composer/turnPresence";

describe("exploreFSM model checker core", () => {
  test("finds the provably minimal shortest counterexample trace via BFS", () => {
    type S = { n: number };
    type A = "inc1" | "inc2" | "reset";
    // Shortest path from 0 to 5 (violating n < 5) is 0 -> 2 -> 4 -> 5 (3 steps),
    // not 0 -> 1 -> 2 -> 3 -> 4 -> 5 (5 steps).
    const report = exploreFSM<S, A>({
      name: "shortest-counterexample",
      initialStates: [{ n: 0 }],
      actions: ["inc1", "inc2", "reset"],
      step: (s, a) => {
        if (a === "inc1") return { n: s.n + 1 };
        if (a === "inc2") return { n: s.n + 2 };
        return { n: 0 };
      },
      key: (s) => String(s.n),
      invariants: [{ name: "lt-5", check: (s) => s.n < 5 }],
    });

    expect(report.ok).toBe(false);
    expect(report.violation?.kind).toBe("state-invariant");
    expect(report.violation?.invariant).toBe("lt-5");
    expect(report.violation?.trace.length).toBe(3);
    expect(report.violation?.violatingState).toEqual({ n: 5 });
    const formatted = formatCounterexample(report.violation!);
    expect(formatted).toContain("[state-invariant] lt-5");
    expect(formatted).toContain("step 3:");
  });

  test("rejects vacuous specs: 0 initialStates, 0 actions, 0 invariants, 0 transitions, and unused actions", () => {
    const noInit = exploreFSM<{ n: number }, "a">({
      name: "no-init",
      initialStates: [],
      actions: ["a"],
      step: (s) => s,
      key: (s) => String(s.n),
      invariants: [{ name: "ok", check: () => true }],
    });
    expect(noInit.ok).toBe(false);
    expect(noInit.violation?.kind).toBe("vacuous");

    const noInvariants = exploreFSM<{ n: number }, "a">({
      name: "no-invariants",
      initialStates: [{ n: 0 }],
      actions: ["a"],
      step: (s) => s,
      key: (s) => String(s.n),
      invariants: [],
    });
    expect(noInvariants.ok).toBe(false);
    expect(noInvariants.violation?.kind).toBe("vacuous");

    const zeroTransitions = exploreFSM<{ n: number }, "a">({
      name: "zero-transitions",
      initialStates: [{ n: 0 }],
      actions: ["a"],
      step: () => undefined,
      key: (s) => String(s.n),
      invariants: [{ name: "ok", check: () => true }],
    });
    expect(zeroTransitions.ok).toBe(false);
    expect(zeroTransitions.violation?.kind).toBe("vacuous");

    const unusedAction = exploreFSM<{ n: number }, "used" | "never">({
      name: "unused-action",
      initialStates: [{ n: 0 }],
      actions: ["used", "never"],
      step: (s, a) => (a === "used" ? { n: 1 - s.n } : undefined),
      key: (s) => String(s.n),
      invariants: [{ name: "binary", check: (s) => s.n === 0 || s.n === 1 }],
    });
    expect(unusedAction.ok).toBe(false);
    expect(unusedAction.violation?.kind).toBe("vacuous");
    expect(unusedAction.violation?.detail).toContain("never");
  });

  test("enforces deadlock freedom and maxStates cap", () => {
    const deadlocked = exploreFSM<{ n: number }, "step">({
      name: "deadlock-check",
      initialStates: [{ n: 0 }],
      actions: ["step"],
      step: (s) => (s.n < 2 ? { n: s.n + 1 } : undefined),
      key: (s) => String(s.n),
      invariants: [{ name: "non-negative", check: (s) => s.n >= 0 }],
      noDeadlock: true,
    });
    expect(deadlocked.ok).toBe(false);
    expect(deadlocked.violation?.kind).toBe("deadlock");
    expect(deadlocked.violation?.trace.map((t) => t.action)).toEqual(["step", "step"]);

    const capped = exploreFSM<{ n: number }, "inc">({
      name: "cap-check",
      initialStates: [{ n: 0 }],
      actions: ["inc"],
      step: (s) => ({ n: s.n + 1 }),
      key: (s) => String(s.n),
      invariants: [{ name: "non-negative", check: (s) => s.n >= 0 }],
      maxStates: 10,
    });
    expect(capped.ok).toBe(false);
    expect(capped.violation?.kind).toBe("state-cap");
  });
});

// ============================================================================
// Production FSM 1: Subagent pane retention, home binding, chat switch & retry
// Real module: webviews/src/agent-session/acpmux/subagents/subagentPaneKeep.ts
// ============================================================================
describe("Production FSM 1: subagentPaneKeep", () => {
  type SubagentId = "sub-1" | "sub-2";
  type ChatId = "chat-A" | "chat-B";
  type PaneState = {
    shown: SubagentId | undefined;
    home: ChatId | undefined;
    chat: ChatId | undefined;
    retryAttempt: number;
    retryDelayMs: number;
  };
  type PaneAction =
    | "reveal-sub1"
    | "reveal-sub2"
    | "link-drop"
    | "attach-chatA"
    | "attach-chatB"
    | "read-fail"
    | "read-ok"
    | "close-subagent";

  const makeSpec = (keepFn: typeof keptPaneSubagent = keptPaneSubagent, name = "subagentPaneKeep") => ({
    name,
    initialStates: [
      { shown: undefined, home: undefined, chat: undefined, retryAttempt: 0, retryDelayMs: 0 },
      { shown: "sub-1" as SubagentId, home: undefined, chat: undefined, retryAttempt: 0, retryDelayMs: 0 },
    ],
    actions: [
      "reveal-sub1",
      "reveal-sub2",
      "link-drop",
      "attach-chatA",
      "attach-chatB",
      "read-fail",
      "read-ok",
      "close-subagent",
    ] as const satisfies readonly PaneAction[],
    step: (s: PaneState, action: PaneAction): PaneState => {
      switch (action) {
        case "reveal-sub1":
          return {
            shown: "sub-1",
            home: s.chat,
            chat: s.chat,
            retryAttempt: 0,
            retryDelayMs: 0,
          };
        case "reveal-sub2":
          return {
            shown: "sub-2",
            home: s.chat,
            chat: s.chat,
            retryAttempt: 0,
            retryDelayMs: 0,
          };
        case "link-drop": {
          const kept = keepFn(s.shown, s.home, undefined);
          return {
            shown: kept as SubagentId | undefined,
            home: kept ? s.home : undefined,
            chat: undefined,
            retryAttempt: kept ? s.retryAttempt : 0,
            retryDelayMs: kept ? s.retryDelayMs : 0,
          };
        }
        case "attach-chatA":
        case "attach-chatB": {
          const nextChat: ChatId = action === "attach-chatA" ? "chat-A" : "chat-B";
          const kept = keepFn(s.shown, s.home, nextChat);
          return {
            shown: kept as SubagentId | undefined,
            home: kept ? (s.home ?? nextChat) : undefined,
            chat: nextChat,
            retryAttempt: kept ? s.retryAttempt : 0,
            retryDelayMs: kept ? s.retryDelayMs : 0,
          };
        }
        case "read-fail": {
          if (!s.shown) return s;
          const attempt = Math.min(s.retryAttempt + 1, 6);
          return {
            ...s,
            retryAttempt: attempt,
            retryDelayMs: ownLogRetryDelay(attempt),
          };
        }
        case "read-ok":
          return { ...s, retryAttempt: 0, retryDelayMs: 0 };
        case "close-subagent":
          return { ...s, shown: undefined, home: undefined, retryAttempt: 0, retryDelayMs: 0 };
      }
    },
    key: (s: PaneState) => `${s.shown ?? "-"}|${s.home ?? "-"}|${s.chat ?? "-"}|${s.retryAttempt}|${s.retryDelayMs}`,
    noDeadlock: true,
    invariants: [
      {
        name: "home-only-set-when-subagent-shown",
        check: (s: PaneState) => s.shown !== undefined || s.home === undefined,
      },
      {
        name: "retry-delay-bounded-and-zero-at-rest",
        check: (s: PaneState) =>
          s.retryAttempt === 0 ? s.retryDelayMs === 0 : s.retryDelayMs >= 1_000 && s.retryDelayMs <= 15_000,
      },
      {
        name: "never-shows-subagent-under-foreign-chat",
        check: (s: PaneState) => s.shown === undefined || s.chat === undefined || s.home === s.chat,
      },
    ],
    transitionInvariants: [
      {
        name: "link-drop-never-loses-subagent",
        check: (prev: PaneState, action: PaneAction, next: PaneState) =>
          action !== "link-drop" || next.shown === prev.shown,
      },
      {
        name: "reconnecting-to-home-preserves-subagent",
        check: (prev: PaneState, action: PaneAction, next: PaneState) => {
          if (action !== "attach-chatA" && action !== "attach-chatB") return true;
          const target: ChatId = action === "attach-chatA" ? "chat-A" : "chat-B";
          if (prev.shown !== undefined && (prev.home === undefined || prev.home === target)) {
            return next.shown === prev.shown && next.home === target;
          }
          return true;
        },
      },
      {
        name: "switching-to-other-chat-clears-subagent",
        check: (prev: PaneState, action: PaneAction, next: PaneState) => {
          if (action !== "attach-chatA" && action !== "attach-chatB") return true;
          const target: ChatId = action === "attach-chatA" ? "chat-A" : "chat-B";
          if (prev.shown !== undefined && prev.home !== undefined && prev.home !== target) {
            return next.shown === undefined;
          }
          return true;
        },
      },
      {
        name: "backoff-monotone-on-consecutive-failures",
        check: (prev: PaneState, action: PaneAction, next: PaneState) =>
          action !== "read-fail" || next.retryDelayMs >= prev.retryDelayMs,
      },
    ],
  });

  test("exhaustively proves 100% of reachable pane states and transitions", () => {
    const report = assertFSM(makeSpec());
    expect(report.ok).toBe(true);
    expect(report.reachableStates).toBeGreaterThanOrEqual(40);
    expect(report.transitionsExplored).toBeGreaterThanOrEqual(300);
    expect(report.elapsedMs).toBeLessThan(500);
  });

  test("negative control: catches the historical high-load link-drop bug in 1 step", () => {
    // Historical regression: closing the subagent whenever `next` changed to undefined.
    const buggyKeep: typeof keptPaneSubagent = (shown, home, next) =>
      shown !== undefined && next !== undefined && (home === undefined || next === home) ? shown : undefined;

    const report = exploreFSM(makeSpec(buggyKeep, "buggy-subagentPaneKeep"));
    expect(report.ok).toBe(false);
    expect(report.violation?.kind).toBe("transition-invariant");
    expect(report.violation?.invariant).toBe("link-drop-never-loses-subagent");
    expect(report.violation?.trace.map((t) => t.action)).toEqual(["link-drop"]);
  });
});

// ============================================================================
// Production FSM 2: TurnPhase + liveAutoResume + TurnHandover + runsNext
// Real modules: turnPhase.ts, composer/turnHandover.ts, model.ts (linkUp)
// ============================================================================
describe("Production FSM 2: turnPhase & TurnHandover", () => {
  type Conn = "disconnected" | "connecting" | "connecting:retry" | "connected" | "session changed";
  type QueueKind = "empty" | "runnable" | "held" | "heldByStop" | "awaitingOwner";
  type AutoResumeKind = "none" | "waitingRetry" | "sentAttempt";
  type HandoverOp = { kind: "see"; working: boolean; next: boolean } | { kind: "expire" };

  type TurnState = {
    connection: Conn;
    isWorking: boolean;
    stopping: boolean;
    queueKind: QueueKind;
    paused: boolean;
    autoResumeKind: AutoResumeKind;
    phase: TurnPhase;
    handingOver: boolean;
    /** Replay ops from initial working=false so every transition runs the real TurnHandover class. */
    ops: readonly HandoverOp[];
  };

  type TurnAction =
    | "conn-disconnected"
    | "conn-connecting"
    | "conn-connected"
    | "conn-event"
    | "start-turn"
    | "request-stop"
    | "end-turn"
    | "queue-empty"
    | "queue-runnable"
    | "queue-held"
    | "queue-held-by-stop"
    | "queue-awaiting-owner"
    | "toggle-paused"
    | "resume-none"
    | "resume-waiting"
    | "resume-sent"
    | "expire-handover";

  function buildQueue(kind: QueueKind): QueuedPrompt[] {
    switch (kind) {
      case "empty":
        return [];
      case "runnable":
        return [{ id: "q1", prompt: "go" }];
      case "held":
        return [{ id: "q1", prompt: "go", held: true }];
      case "heldByStop":
        return [{ id: "q1", prompt: "go", heldByStop: true }];
      case "awaitingOwner":
        return [{ id: "q1", prompt: "go", awaitingOwner: true }];
    }
  }

  function buildAutoResume(kind: AutoResumeKind) {
    if (kind === "none") return undefined;
    if (kind === "waitingRetry") return { retry: { at: 1000 }, attempt: 1 };
    return { attempt: 2 };
  }

  function replayHandover(
    ops: readonly HandoverOp[],
    initialWorking: boolean,
  ): {
    handingOver: boolean;
    idempotent: boolean;
  } {
    const h = new TurnHandover(initialWorking);
    let handingOver = false;
    for (const op of ops) {
      if (op.kind === "see") handingOver = h.see(op.working, op.next);
      else {
        h.expire();
        handingOver = false;
      }
    }
    const last = ops[ops.length - 1];
    const idempotent = last && last.kind === "see" ? h.see(last.working, last.next) === handingOver : true;
    return { handingOver, idempotent };
  }

  const makeSpec = (autoResumeFn: typeof liveAutoResume = liveAutoResume, name = "turnPhase+TurnHandover") => {
    const initial: TurnState = {
      connection: "connected",
      isWorking: false,
      stopping: false,
      queueKind: "empty",
      paused: false,
      autoResumeKind: "none",
      phase: turnPhase({ connection: "connected", isWorking: false, stopping: undefined }),
      handingOver: false,
      ops: [],
    };

    const actions = [
      "conn-disconnected",
      "conn-connecting",
      "conn-connected",
      "conn-event",
      "start-turn",
      "request-stop",
      "end-turn",
      "queue-empty",
      "queue-runnable",
      "queue-held",
      "queue-held-by-stop",
      "queue-awaiting-owner",
      "toggle-paused",
      "resume-none",
      "resume-waiting",
      "resume-sent",
      "expire-handover",
    ] as const satisfies readonly TurnAction[];

    return {
      name,
      initialStates: [initial],
      actions,
      step: (s: TurnState, action: TurnAction): TurnState | undefined => {
        let connection = s.connection;
        let isWorking = s.isWorking;
        let stopping = s.stopping;
        let queueKind = s.queueKind;
        let paused = s.paused;
        let autoResumeKind = s.autoResumeKind;
        let expire = false;

        switch (action) {
          case "conn-disconnected":
            connection = "disconnected";
            break;
          case "conn-connecting":
            connection = "connecting:retry";
            break;
          case "conn-connected":
            connection = "connected";
            break;
          case "conn-event":
            connection = "session changed";
            break;
          case "start-turn":
            isWorking = true;
            stopping = false;
            break;
          case "request-stop":
            if (!s.isWorking) return undefined;
            stopping = true;
            break;
          case "end-turn":
            isWorking = false;
            stopping = false;
            break;
          case "queue-empty":
            queueKind = "empty";
            break;
          case "queue-runnable":
            queueKind = "runnable";
            break;
          case "queue-held":
            queueKind = "held";
            break;
          case "queue-held-by-stop":
            queueKind = "heldByStop";
            break;
          case "queue-awaiting-owner":
            queueKind = "awaitingOwner";
            break;
          case "toggle-paused":
            paused = !paused;
            break;
          case "resume-none":
            autoResumeKind = "none";
            break;
          case "resume-waiting":
            autoResumeKind = "waitingRetry";
            break;
          case "resume-sent":
            autoResumeKind = "sentAttempt";
            break;
          case "expire-handover":
            if (!s.handingOver) return undefined;
            expire = true;
            break;
        }

        const nextRuns = runsNext(buildQueue(queueKind), paused);
        const phase = turnPhase({ connection, isWorking, stopping: stopping ? true : undefined });
        const op: HandoverOp = expire ? { kind: "expire" } : { kind: "see", working: isWorking, next: nextRuns };
        const ops = [...s.ops, op];
        const { handingOver } = replayHandover(ops, false);

        return {
          connection,
          isWorking,
          stopping,
          queueKind,
          paused,
          autoResumeKind,
          phase,
          handingOver,
          ops,
        };
      },
      key: (s: TurnState) =>
        `${linkUp(s.connection) ? "up" : "dn"}|${s.isWorking ? 1 : 0}|${s.stopping ? 1 : 0}|${s.queueKind}|${s.paused ? 1 : 0}|${s.autoResumeKind}|${s.handingOver ? 1 : 0}`,
      noDeadlock: true,
      invariants: [
        {
          name: "offline-link-always-yields-offline-phase",
          check: (s: TurnState) => linkUp(s.connection) || s.phase === "offline",
        },
        {
          name: "offline-never-surfaces-live-auto-resume",
          check: (s: TurnState) => {
            const shown = autoResumeFn(s.phase, buildAutoResume(s.autoResumeKind));
            return s.phase !== "offline" || shown === undefined;
          },
        },
        {
          name: "idle-never-surfaces-stale-sent-attempt",
          check: (s: TurnState) => {
            const shown = autoResumeFn(s.phase, buildAutoResume(s.autoResumeKind));
            if (s.phase === "idle" && s.autoResumeKind === "sentAttempt") return shown === undefined;
            return true;
          },
        },
        {
          name: "online-waiting-retry-always-surfaces",
          check: (s: TurnState) => {
            const shown = autoResumeFn(s.phase, buildAutoResume(s.autoResumeKind));
            if (s.phase !== "offline" && s.autoResumeKind === "waitingRetry") return shown !== undefined;
            return true;
          },
        },
        {
          name: "handover-requires-idle-and-runnable-unpaused-queue",
          check: (s: TurnState) => !s.handingOver || (!s.isWorking && s.queueKind === "runnable" && !s.paused),
        },
        {
          name: "handover-see-is-render-idempotent",
          check: (s: TurnState) => replayHandover(s.ops, false).idempotent,
        },
      ],
      transitionInvariants: [
        {
          name: "handover-never-starts-from-rest",
          check: (prev: TurnState, _action: TurnAction, next: TurnState) =>
            !(!prev.isWorking && !prev.handingOver && next.handingOver),
        },
        {
          name: "expire-always-clears-handover",
          check: (_prev: TurnState, action: TurnAction, next: TurnState) =>
            action !== "expire-handover" || !next.handingOver,
        },
      ],
    };
  };

  test("exhaustively proves 100% of reachable turn-phase and handover states", () => {
    const report = assertFSM(makeSpec());
    expect(report.ok).toBe(true);
    expect(report.reachableStates).toBe(186);
    expect(report.transitionsExplored).toBeGreaterThanOrEqual(2_500);
    expect(report.elapsedMs).toBeLessThan(500);
  });

  test("negative control: catches stale offline auto-resume leak with minimal 2-step trace", () => {
    // Historical regression: displaying retry state even when the pane link is offline.
    const buggyLiveAutoResume: typeof liveAutoResume = (phase, state) => {
      if (!state) return undefined;
      if (state.retry) return state;
      return phase === "working" || phase === "stopping" ? state : undefined;
    };

    const report = exploreFSM(makeSpec(buggyLiveAutoResume, "buggy-liveAutoResume"));
    expect(report.ok).toBe(false);
    expect(report.violation?.kind).toBe("state-invariant");
    expect(report.violation?.invariant).toBe("offline-never-surfaces-live-auto-resume");
    expect(report.violation?.trace.length).toBe(2);
  });
});

// ============================================================================
// Production FSM 3: Transcript Open-Hold & Resting-Position State Machine
// Real module: webviews/src/agent-session/acpmux/transcript/openHold.ts
// ============================================================================
describe("Production FSM 3: transcript openHold", () => {
  type SessionId = "s1" | "s2";
  type RememberedRest = "none" | "top" | "foot";
  type HoldState = {
    sessionId: SessionId;
    hold: OpenHold | undefined;
    restBySession: Readonly<Record<SessionId, RememberedRest>>;
    rowCount: number;
    viewHeight: number;
    rowsHeight: number;
    olderTurnsToLoad: boolean;
    knownUnloaded: number | undefined;
    working: boolean;
  };
  type HoldAction =
    | "switch-s1"
    | "switch-s2"
    | "layout-short-older"
    | "layout-short-complete"
    | "layout-fills"
    | "layout-overflow-unloaded"
    | "layout-working"
    | "layout-empty"
    | "timeout-hold";

  function syncRests(restBySession: Readonly<Record<SessionId, RememberedRest>>): void {
    forgetOpenHolds();
    for (const sid of ["s1", "s2"] as const) {
      const remembered = restBySession[sid];
      if (remembered === "foot") {
        openHoldRanOut(sid);
      } else if (remembered === "top") {
        openHoldNext(undefined, {
          sessionId: sid,
          rowCount: 1,
          viewHeight: 600,
          rowsHeight: 120,
          olderTurnsToLoad: false,
          knownUnloaded: 0,
          working: false,
        });
      }
    }
  }

  function readRest(
    sid: SessionId,
    prev: RememberedRest,
    nextHold: OpenHold | undefined,
    ranOut: boolean,
  ): RememberedRest {
    if (openRestsAtTop(sid)) return "top";
    if (ranOut) return "foot";
    // Detect if production code remembered "foot": probing a short older layout will NOT enter "held".
    if (prev === "foot") return "foot";
    if (nextHold?.sessionId === sid && nextHold.phase === "shown") {
      const probe = openHoldNext(undefined, {
        sessionId: sid,
        rowCount: 1,
        viewHeight: 600,
        rowsHeight: 120,
        olderTurnsToLoad: true,
        knownUnloaded: 1,
        working: false,
      });
      if (probe?.phase === "shown") return "foot";
    }
    return prev;
  }

  const makeSpec = (nextFn: typeof openHoldNext = openHoldNext, name = "transcript-openHold") => ({
    name,
    initialStates: [
      {
        sessionId: "s1" as SessionId,
        hold: undefined,
        restBySession: { s1: "none" as RememberedRest, s2: "none" as RememberedRest },
        rowCount: 0,
        viewHeight: 600,
        rowsHeight: 0,
        olderTurnsToLoad: true,
        knownUnloaded: undefined,
        working: false,
      },
    ],
    actions: [
      "switch-s1",
      "switch-s2",
      "layout-short-older",
      "layout-short-complete",
      "layout-fills",
      "layout-overflow-unloaded",
      "layout-working",
      "layout-empty",
      "timeout-hold",
    ] as const satisfies readonly HoldAction[],
    step: (s: HoldState, action: HoldAction): HoldState | undefined => {
      if (action === "switch-s1" || action === "switch-s2") {
        const nextSid: SessionId = action === "switch-s1" ? "s1" : "s2";
        if (nextSid === s.sessionId) return undefined;
        return { ...s, sessionId: nextSid };
      }

      if (action === "timeout-hold") {
        if (!openHeld(s.hold, s.sessionId)) return undefined;
        syncRests(s.restBySession);
        const hold = openHoldRanOut(s.sessionId);
        const rest = readRest(s.sessionId, s.restBySession[s.sessionId], hold, true);
        return {
          ...s,
          hold,
          restBySession: { ...s.restBySession, [s.sessionId]: rest },
        };
      }

      let rowCount = 2;
      let viewHeight = 600;
      let rowsHeight = 180;
      let olderTurnsToLoad = true;
      let knownUnloaded: number | undefined = 2;
      let working = false;

      switch (action) {
        case "layout-short-older":
          break;
        case "layout-short-complete":
          olderTurnsToLoad = false;
          knownUnloaded = 0;
          break;
        case "layout-fills":
          rowsHeight = 650;
          break;
        case "layout-overflow-unloaded":
          knownUnloaded = DEFINITELY_OVERFLOWS_UNLOADED;
          break;
        case "layout-working":
          working = true;
          break;
        case "layout-empty":
          rowCount = 0;
          rowsHeight = 0;
          break;
      }

      syncRests(s.restBySession);
      const hold = nextFn(s.hold, {
        sessionId: s.sessionId,
        rowCount,
        viewHeight,
        rowsHeight,
        olderTurnsToLoad,
        knownUnloaded,
        working,
      });
      const rest = readRest(s.sessionId, s.restBySession[s.sessionId], hold, false);
      return {
        ...s,
        hold,
        restBySession: { ...s.restBySession, [s.sessionId]: rest },
        rowCount,
        viewHeight,
        rowsHeight,
        olderTurnsToLoad,
        knownUnloaded,
        working,
      };
    },
    key: (s: HoldState) =>
      `${s.sessionId}|${s.hold ? `${s.hold.sessionId}:${s.hold.phase}` : "-"}|${s.restBySession.s1},${s.restBySession.s2}`,
    noDeadlock: true,
    invariants: [
      {
        name: "held-and-shown-mutually-exclusive",
        check: (s: HoldState) => !(openHeld(s.hold, s.sessionId) && openShown(s.hold, s.sessionId)),
      },
      {
        name: "remembered-session-is-never-held",
        check: (s: HoldState) => s.restBySession[s.sessionId] === "none" || !openHeld(s.hold, s.sessionId),
      },
    ],
    transitionInvariants: [
      {
        name: "working-or-overflow-or-filling-never-enters-held",
        check: (_prev: HoldState, action: HoldAction, next: HoldState) => {
          if (
            action === "layout-working" ||
            action === "layout-fills" ||
            action === "layout-overflow-unloaded" ||
            action === "layout-short-complete"
          ) {
            return !openHeld(next.hold, next.sessionId);
          }
          return true;
        },
      },
      {
        name: "shown-session-never-regresses-to-held",
        check: (prev: HoldState, _action: HoldAction, next: HoldState) => {
          if (prev.sessionId !== next.sessionId) return true;
          return !(openShown(prev.hold, prev.sessionId) && openHeld(next.hold, next.sessionId));
        },
      },
      {
        name: "timeout-transitions-held-to-shown-and-foot",
        check: (_prev: HoldState, action: HoldAction, next: HoldState) =>
          action !== "timeout-hold" ||
          (openShown(next.hold, next.sessionId) && next.restBySession[next.sessionId] === "foot"),
      },
    ],
  });

  test("exhaustively proves 100% of reachable multi-session open-hold states", () => {
    forgetOpenHolds();
    const report = assertFSM(makeSpec());
    forgetOpenHolds();
    expect(report.ok).toBe(true);
    expect(report.reachableStates).toBeGreaterThanOrEqual(40);
    expect(report.transitionsExplored).toBeGreaterThanOrEqual(300);
    expect(report.elapsedMs).toBeLessThan(500);
  });

  test("negative control: catches holding a running turn in 1 step", () => {
    // Regression: ignoring `input.working` so live output gets hidden behind an open hold.
    const buggyNext: typeof openHoldNext = (state, input) => openHoldNext(state, { ...input, working: false });

    forgetOpenHolds();
    const report = exploreFSM(makeSpec(buggyNext, "buggy-openHold"));
    forgetOpenHolds();
    expect(report.ok).toBe(false);
    expect(report.violation?.kind).toBe("transition-invariant");
    expect(report.violation?.invariant).toBe("working-or-overflow-or-filling-never-enters-held");
    expect(report.violation?.trace.map((t) => t.action)).toEqual(["layout-working"]);
  });
});

// ============================================================================
// Production FSM 4: Composer Drop-Overlay Drag/Drop Lifecycle
// Real module: webviews/src/agent-session/acpmux/composer/dropOverlayState.ts
// ============================================================================
describe("Production FSM 4: dropOverlayState", () => {
  type Payload = "text" | "photos" | "pdfs" | "files";
  type AnimKind = "none" | "short" | "long";
  type OverlayFsmState = {
    overlay: DropOverlayState;
    allowImages: boolean;
    lastDropEffect: string | undefined;
    lastDeadlineMs: number | null;
  };
  type OverlayAction =
    | "toggle-allow-images"
    | "drag-text-inside"
    | "drag-photos-outside"
    | "drag-photos-inside"
    | "drag-pdfs-inside"
    | "drag-files-outside"
    | "drag-files-inside"
    | "drag-leave"
    | "drop-photos"
    | "drop-files"
    | "landing-end-none"
    | "landing-end-short"
    | "landing-end-long";

  const zone = {
    getBoundingClientRect: () => ({ left: 100, top: 100, right: 500, bottom: 500, width: 400, height: 400 }) as DOMRect,
  } as unknown as Element;

  function makeDragEvent(payload: Payload, inside: boolean): DragEvent {
    const types = payload === "text" ? ["text/plain"] : ["Files"];
    const items =
      payload === "photos"
        ? [{ kind: "file", type: "image/png" }]
        : payload === "pdfs"
          ? [{ kind: "file", type: "application/pdf" }]
          : payload === "files"
            ? [{ kind: "file", type: "text/plain" }]
            : [{ kind: "string", type: "text/plain" }];
    return {
      clientX: inside ? 200 : 10,
      clientY: inside ? 200 : 10,
      dataTransfer: {
        types,
        items,
        dropEffect: "move",
      },
    } as unknown as DragEvent;
  }

  function makeFiles(kind: "photos" | "files"): File[] {
    return [
      {
        name: kind === "photos" ? "a.png" : "a.txt",
        type: kind === "photos" ? "image/png" : "text/plain",
      } as File,
    ];
  }

  function animArgs(kind: AnimKind): [string, string] {
    if (kind === "none") return ["none", "0ms"];
    if (kind === "short") return ["cmux-drop-fade", "300ms"];
    return ["cmux-drop-fade", "5s"];
  }

  const makeSpec = (stepFn: typeof stepDropOverlay = stepDropOverlay, name = "dropOverlayState") => ({
    name,
    initialStates: [
      { overlay: HIDDEN_DROP, allowImages: true, lastDropEffect: undefined, lastDeadlineMs: null },
      { overlay: HIDDEN_DROP, allowImages: false, lastDropEffect: undefined, lastDeadlineMs: null },
    ],
    actions: [
      "toggle-allow-images",
      "drag-text-inside",
      "drag-photos-outside",
      "drag-photos-inside",
      "drag-pdfs-inside",
      "drag-files-outside",
      "drag-files-inside",
      "drag-leave",
      "drop-photos",
      "drop-files",
      "landing-end-none",
      "landing-end-short",
      "landing-end-long",
    ] as const satisfies readonly OverlayAction[],
    step: (s: OverlayFsmState, action: OverlayAction): OverlayFsmState | undefined => {
      switch (action) {
        case "toggle-allow-images":
          return { ...s, allowImages: !s.allowImages };
        case "drag-text-inside": {
          const ev = makeDragEvent("text", true);
          const next = stepFn(s.overlay, true, ev, s.allowImages, zone);
          return { ...s, overlay: next, lastDropEffect: ev.dataTransfer?.dropEffect };
        }
        case "drag-photos-outside":
        case "drag-photos-inside":
        case "drag-pdfs-inside":
        case "drag-files-outside":
        case "drag-files-inside": {
          const payload: Payload = action.includes("photos") ? "photos" : action.includes("pdfs") ? "pdfs" : "files";
          const inside = action.endsWith("inside");
          const ev = makeDragEvent(payload, inside);
          const next = stepFn(s.overlay, true, ev, s.allowImages, zone);
          // Also assert sameDropState reflexivity on the real production output.
          if (!sameDropState(next, next)) return undefined;
          return { ...s, overlay: next, lastDropEffect: ev.dataTransfer?.dropEffect };
        }
        case "drag-leave": {
          const next = stepFn(s.overlay, false, undefined, s.allowImages, zone);
          return { ...s, overlay: next, lastDropEffect: undefined };
        }
        case "drop-photos":
        case "drop-files": {
          const files = makeFiles(action === "drop-photos" ? "photos" : "files");
          const next = landDropOverlay(s.overlay, files);
          return { ...s, overlay: next, lastDropEffect: undefined };
        }
        case "landing-end-none":
        case "landing-end-short":
        case "landing-end-long": {
          if (s.overlay.phase !== "landing") return undefined;
          const kind: AnimKind =
            action === "landing-end-none" ? "none" : action === "landing-end-short" ? "short" : "long";
          const [animName, animDur] = animArgs(kind);
          const deadline = landingDeadlineMs(animName, animDur);
          return { ...s, overlay: HIDDEN_DROP, lastDropEffect: undefined, lastDeadlineMs: deadline };
        }
      }
    },
    key: (s: OverlayFsmState) => {
      const ov =
        s.overlay.phase === "hidden"
          ? "hidden"
          : `${s.overlay.phase}:${s.overlay.summary.kind}:${s.overlay.summary.count}:${s.overlay.summary.refused ? 1 : 0}`;
      return `${ov}|img=${s.allowImages ? 1 : 0}`;
    },
    noDeadlock: true,
    invariants: [
      {
        name: "over-never-refused",
        check: (s: OverlayFsmState) => s.overlay.phase !== "over" || !s.overlay.summary.refused,
      },
      {
        name: "refused-always-sets-dropEffect-none",
        check: (s: OverlayFsmState) =>
          s.overlay.phase !== "refused" ||
          (s.overlay.summary.refused && (s.lastDropEffect === undefined || s.lastDropEffect === "none")),
      },
      {
        name: "landing-deadline-strictly-bounded",
        check: (s: OverlayFsmState) => s.lastDeadlineMs === null || (s.lastDeadlineMs > 0 && s.lastDeadlineMs <= 2000),
      },
    ],
    transitionInvariants: [
      {
        name: "non-file-drag-always-hides-overlay",
        check: (_prev: OverlayFsmState, action: OverlayAction, next: OverlayFsmState) =>
          action !== "drag-text-inside" || next.overlay.phase === "hidden",
      },
      {
        name: "outside-zone-never-enters-over-or-refused",
        check: (_prev: OverlayFsmState, action: OverlayAction, next: OverlayFsmState) =>
          (action !== "drag-photos-outside" && action !== "drag-files-outside") || next.overlay.phase === "armed",
      },
      {
        name: "drag-leave-clears-non-landing-and-preserves-landing",
        check: (prev: OverlayFsmState, action: OverlayAction, next: OverlayFsmState) => {
          if (action !== "drag-leave") return true;
          return prev.overlay.phase === "landing" ? next.overlay.phase === "landing" : next.overlay.phase === "hidden";
        },
      },
      {
        name: "photos-refused-iff-images-disallowed-inside",
        check: (prev: OverlayFsmState, action: OverlayAction, next: OverlayFsmState) => {
          if (action !== "drag-photos-inside") return true;
          return prev.allowImages
            ? next.overlay.phase === "over" && next.lastDropEffect === "copy"
            : next.overlay.phase === "refused" && next.lastDropEffect === "none";
        },
      },
    ],
  });

  test("exhaustively proves 100% of reachable drop-overlay states and transitions", () => {
    const report = assertFSM(makeSpec());
    expect(report.ok).toBe(true);
    expect(report.reachableStates).toBeGreaterThanOrEqual(20);
    expect(report.transitionsExplored).toBeGreaterThanOrEqual(200);
    expect(report.elapsedMs).toBeLessThan(500);
  });

  test("negative control: catches stuck overlay on drag-leave in 2 steps", () => {
    // Historical regression: overlay sticks open after drag leaves the window.
    const buggyStep: typeof stepDropOverlay = (current, active, event, allowImages, zoneArg, memo) =>
      active ? stepDropOverlay(current, active, event, allowImages, zoneArg, memo) : current;

    const report = exploreFSM(makeSpec(buggyStep, "buggy-dropOverlayState"));
    expect(report.ok).toBe(false);
    expect(report.violation?.kind).toBe("transition-invariant");
    expect(report.violation?.invariant).toBe("drag-leave-clears-non-landing-and-preserves-landing");
    expect(report.violation?.trace.length).toBe(2);
    expect(report.violation?.trace[1]?.action).toBe("drag-leave");
  });
});

// ============================================================================
// Production FSM 5: Timed Automaton for Composer Stop-Button TurnPresence
// Real module: webviews/src/agent-session/acpmux/composer/turnPresence.ts
// ============================================================================
describe("Production FSM 5: TurnPresence timed automaton", () => {
  type PresenceOp = { kind: "set"; running: boolean; immediate: boolean; dt: number } | { kind: "advance"; dt: number };

  type PresenceState = {
    initialRunning: boolean;
    now: number;
    running: boolean;
    shown: boolean;
    lingering: boolean;
    pulses: number;
    runningSince: number;
    shownSince: number | undefined;
    immediate: boolean;
    nextWake: number | undefined;
    ops: readonly PresenceOp[];
  };

  type PresenceAction =
    | "start-normal"
    | "start-immediate"
    | "stop-turn"
    | "tick-half-dwell"
    | "tick-dwell"
    | "tick-hold"
    | "tick-next-wake";

  function replayPresence(
    initialRunning: boolean,
    ops: readonly PresenceOp[],
  ): {
    model: TurnPresence;
    now: number;
    runningSince: number;
    shownSince: number | undefined;
    immediate: boolean;
  } {
    let now = 0;
    let runningSince = 0;
    let shownSince: number | undefined = undefined;
    let immediate = false;
    const model = new TurnPresence(initialRunning, 0);

    for (const op of ops) {
      now += op.dt;
      const prevShown = model.shown;
      const prevRunning = model.running;
      const prevDue = model.nextWake();
      if (op.kind === "set") {
        if (op.running !== prevRunning) {
          runningSince = now;
          immediate = op.running && op.immediate;
        } else if (op.running && op.immediate) {
          immediate = true;
        }
        model.set(op.running, now, op.immediate);
      } else {
        model.advance(now);
      }
      if (model.shown !== prevShown) {
        shownSince = prevDue !== undefined && now >= prevDue ? prevDue : now;
        immediate = false;
      }
    }
    return { model, now, runningSince, shownSince, immediate };
  }

  function snapshotFrom(initialRunning: boolean, ops: readonly PresenceOp[]): PresenceState {
    const { model, now, runningSince, shownSince, immediate } = replayPresence(initialRunning, ops);
    return {
      initialRunning,
      now,
      running: model.running,
      shown: model.shown,
      lingering: model.lingering,
      pulses: model.pulses,
      runningSince,
      shownSince,
      immediate,
      nextWake: model.nextWake(),
      ops,
    };
  }

  const HALF_DWELL = Math.max(1, Math.floor(DWELL_MS / 2));

  const makeSpec = (skipDwellBug = false) => ({
    name: skipDwellBug ? "buggy-TurnPresence" : "TurnPresence",
    initialStates: [snapshotFrom(false, []), snapshotFrom(true, [])],
    actions: [
      "start-normal",
      "start-immediate",
      "stop-turn",
      "tick-half-dwell",
      "tick-dwell",
      "tick-hold",
      "tick-next-wake",
    ] as const satisfies readonly PresenceAction[],
    step: (s: PresenceState, action: PresenceAction): PresenceState | undefined => {
      let op: PresenceOp;
      switch (action) {
        case "start-normal":
          op = { kind: "set", running: true, immediate: skipDwellBug, dt: 0 };
          break;
        case "start-immediate":
          op = { kind: "set", running: true, immediate: true, dt: 0 };
          break;
        case "stop-turn":
          op = { kind: "set", running: false, immediate: false, dt: 0 };
          break;
        case "tick-half-dwell":
          op = { kind: "advance", dt: HALF_DWELL };
          break;
        case "tick-dwell":
          op = { kind: "advance", dt: DWELL_MS };
          break;
        case "tick-hold":
          op = { kind: "advance", dt: HOLD_MS };
          break;
        case "tick-next-wake":
          if (s.nextWake === undefined) return undefined;
          op = { kind: "advance", dt: Math.max(0, s.nextWake - s.now) };
          break;
      }
      return snapshotFrom(s.initialRunning, [...s.ops, op]);
    },
    // Canonicalize relative ages capped at HOLD_MS and pulses capped at 2 -> strictly finite timed automaton!
    key: (s: PresenceState) => {
      const rAge = Math.min(HOLD_MS, s.now - s.runningSince);
      const sAge = s.shownSince === undefined ? -1 : Math.min(HOLD_MS, s.now - s.shownSince);
      const wakeDelta = s.nextWake === undefined ? -1 : Math.min(HOLD_MS, Math.max(0, s.nextWake - s.now));
      return `${s.running ? 1 : 0}|${s.shown ? 1 : 0}|${s.immediate ? 1 : 0}|r=${rAge}|s=${sAge}|w=${wakeDelta}|p=${Math.min(s.pulses, 2)}`;
    },
    noDeadlock: true,
    invariants: [
      {
        name: "lingering-equals-shown-and-not-running",
        check: (s: PresenceState) => s.lingering === (s.shown && !s.running),
      },
      {
        name: "next-wake-defined-iff-shown-disagrees-with-running",
        check: (s: PresenceState) => (s.nextWake !== undefined) === (s.shown !== s.running),
      },
      {
        name: "next-wake-bounded-by-linger-and-hold",
        check: (s: PresenceState) =>
          s.nextWake === undefined || (s.nextWake >= s.now && s.nextWake - s.now <= Math.max(HOLD_MS, LINGER_MS)),
      },
    ],
    transitionInvariants: [
      {
        name: "normal-start-from-hidden-respects-dwell",
        check: (prev: PresenceState, action: PresenceAction, next: PresenceState) =>
          action !== "start-normal" || prev.shown || !next.shown,
      },
      {
        name: "immediate-send-shows-stop-immediately",
        check: (_prev: PresenceState, action: PresenceAction, next: PresenceState) =>
          action !== "start-immediate" || (next.shown && next.nextWake === undefined),
      },
      {
        name: "restart-during-linger-pulses-without-flicker",
        check: (prev: PresenceState, action: PresenceAction, next: PresenceState) => {
          if ((action !== "start-normal" && action !== "start-immediate") || !prev.lingering) return true;
          return next.shown && next.pulses === prev.pulses + 1;
        },
      },
      {
        name: "advancing-to-next-wake-resolves-pending-transition",
        check: (_prev: PresenceState, action: PresenceAction, next: PresenceState) =>
          action !== "tick-next-wake" || (next.shown === next.running && next.nextWake === undefined),
      },
    ],
  });

  test("exhaustively proves 100% of reachable timed-automaton states for TurnPresence", () => {
    const report = assertFSM(makeSpec(false));
    expect(report.ok).toBe(true);
    expect(report.reachableStates).toBeGreaterThanOrEqual(40);
    expect(report.transitionsExplored).toBeGreaterThanOrEqual(250);
    expect(report.elapsedMs).toBeLessThan(500);
  });

  test("negative control: catches dwell-bypass flicker bug in 1 step", () => {
    const report = exploreFSM(makeSpec(true));
    expect(report.ok).toBe(false);
    expect(report.violation?.kind).toBe("transition-invariant");
    expect(report.violation?.invariant).toBe("normal-start-from-hidden-respects-dwell");
    expect(report.violation?.trace.map((t) => t.action)).toEqual(["start-normal"]);
  });
});
