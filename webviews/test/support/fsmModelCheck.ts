/**
 * Explicit-state BFS finite-automata model checker for pure UI state machines.
 *
 * Explores 100% of reachable states and transitions in breadth-first order, so any violated
 * state invariant, transition invariant, or deadlock yields a provably minimal (shortest)
 * counterexample trace from an initial state.
 *
 * Built-in non-vacuity enforcement rejects specs that declare zero initial states, zero
 * actions, zero checks, zero explored transitions, or actions that never fire (unless
 * explicitly allowlisted).
 */

export type FsmInvariant<S> = {
  readonly name: string;
  readonly check: (state: S) => boolean;
  readonly describe?: (state: S) => string;
};

export type FsmTransitionInvariant<S, A extends string> = {
  readonly name: string;
  readonly check: (prev: S, action: A, next: S) => boolean;
  readonly describe?: (prev: S, action: A, next: S) => string;
};

export type FsmSpec<S, A extends string> = {
  readonly name: string;
  readonly initialStates: readonly S[];
  readonly actions: readonly A[];
  /**
   * Deterministic transition function. Return `undefined` when `action` is disabled in `state`.
   */
  readonly step: (state: S, action: A) => S | undefined;
  /**
   * Canonical state key. Two states with the same key are considered identical in the state graph.
   */
  readonly key: (state: S) => string;
  readonly invariants: readonly FsmInvariant<S>[];
  readonly transitionInvariants?: readonly FsmTransitionInvariant<S, A>[];
  /** When true, every reachable state must have at least one enabled action. */
  readonly noDeadlock?: boolean;
  /** Hard safety ceiling on distinct reachable states (default: 50_000). */
  readonly maxStates?: number;
  /** Actions explicitly allowed to fire 0 times without triggering the non-vacuity check. */
  readonly allowUnusedActions?: readonly A[];
  /** Enforce non-vacuity checks (default: true). */
  readonly requireNonVacuous?: boolean;
};

export type FsmTraceStep<S, A extends string> = {
  readonly action: A;
  readonly state: S;
  readonly key: string;
};

export type FsmViolationKind = "state-invariant" | "transition-invariant" | "deadlock" | "state-cap" | "vacuous";

export type FsmViolation<S, A extends string> = {
  readonly kind: FsmViolationKind;
  readonly invariant?: string;
  readonly detail: string;
  readonly initialState?: S;
  readonly initialKey?: string;
  readonly trace: readonly FsmTraceStep<S, A>[];
  readonly violatingState?: S;
  readonly failedAction?: A;
};

export type FsmReport<S, A extends string> = {
  readonly name: string;
  readonly ok: boolean;
  readonly reachableStates: number;
  readonly transitionsExplored: number;
  readonly stateTransitions: number;
  readonly maxDepth: number;
  readonly elapsedMs: number;
  readonly actionFireCounts: Readonly<Record<A, number>>;
  readonly invariantChecks: number;
  readonly violation?: FsmViolation<S, A>;
};

type ParentEdge<A extends string> = {
  readonly prevKey: string;
  readonly action: A;
};

type QueueNode<S> = {
  readonly key: string;
  readonly state: S;
  readonly depth: number;
};

const DEFAULT_MAX_STATES = 50_000;

function nowMs(): number {
  return typeof performance !== "undefined" ? performance.now() : Date.now();
}

function reconstructTrace<S, A extends string>(
  targetKey: string,
  statesByKey: ReadonlyMap<string, S>,
  parents: ReadonlyMap<string, ParentEdge<A> | null>,
): { initialState: S | undefined; initialKey: string; trace: FsmTraceStep<S, A>[] } {
  const reversed: FsmTraceStep<S, A>[] = [];
  let cursor = targetKey;
  while (true) {
    const edge = parents.get(cursor);
    if (!edge) break;
    const state = statesByKey.get(cursor);
    if (state !== undefined) {
      reversed.push({ action: edge.action, state, key: cursor });
    }
    cursor = edge.prevKey;
  }
  reversed.reverse();
  return {
    initialState: statesByKey.get(cursor),
    initialKey: cursor,
    trace: reversed,
  };
}

function defaultFormatState<S>(state: S): string {
  try {
    return JSON.stringify(state);
  } catch {
    return String(state);
  }
}

export function formatCounterexample<S, A extends string>(
  violation: FsmViolation<S, A>,
  formatState: (state: S) => string = defaultFormatState,
): string {
  const lines: string[] = [];
  const header = violation.invariant
    ? `[${violation.kind}] ${violation.invariant}: ${violation.detail}`
    : `[${violation.kind}] ${violation.detail}`;
  lines.push(header);
  if (violation.initialState !== undefined) {
    lines.push(`  initial (${violation.initialKey ?? "?"}): ${formatState(violation.initialState)}`);
  }
  for (let i = 0; i < violation.trace.length; i += 1) {
    const step = violation.trace[i]!;
    lines.push(`  step ${i + 1}: --[${step.action}]--> (${step.key}) ${formatState(step.state)}`);
  }
  if (violation.failedAction !== undefined && violation.violatingState !== undefined) {
    const last = violation.trace[violation.trace.length - 1];
    if (!last || last.action !== violation.failedAction || last.state !== violation.violatingState) {
      lines.push(`  violating transition: --[${violation.failedAction}]--> ${formatState(violation.violatingState)}`);
    }
  }
  return lines.join("\n");
}

export function exploreFSM<S, A extends string>(spec: FsmSpec<S, A>): FsmReport<S, A> {
  const started = nowMs();
  const maxStates = spec.maxStates ?? DEFAULT_MAX_STATES;
  const requireNonVacuous = spec.requireNonVacuous ?? true;
  const transitionInvariants = spec.transitionInvariants ?? [];
  const allowUnused = new Set<A>(spec.allowUnusedActions ?? []);

  const actionFireCounts = Object.create(null) as Record<A, number>;
  for (const action of spec.actions) {
    actionFireCounts[action] = 0;
  }

  let transitionsExplored = 0;
  let stateTransitions = 0;
  let maxDepth = 0;
  let invariantChecks = 0;

  const statesByKey = new Map<string, S>();
  const parents = new Map<string, ParentEdge<A> | null>();
  const queue: QueueNode<S>[] = [];

  const fail = (violation: FsmViolation<S, A>): FsmReport<S, A> => ({
    name: spec.name,
    ok: false,
    reachableStates: statesByKey.size,
    transitionsExplored,
    stateTransitions,
    maxDepth,
    elapsedMs: nowMs() - started,
    actionFireCounts,
    invariantChecks,
    violation,
  });

  if (requireNonVacuous) {
    if (spec.initialStates.length === 0) {
      return fail({
        kind: "vacuous",
        detail: `FSM "${spec.name}" declared 0 initialStates.`,
        trace: [],
      });
    }
    if (spec.actions.length === 0) {
      return fail({
        kind: "vacuous",
        detail: `FSM "${spec.name}" declared 0 actions.`,
        trace: [],
      });
    }
    if (spec.invariants.length === 0 && transitionInvariants.length === 0 && !spec.noDeadlock) {
      return fail({
        kind: "vacuous",
        detail: `FSM "${spec.name}" declared 0 invariants, 0 transitionInvariants, and noDeadlock is false.`,
        trace: [],
      });
    }
  }

  for (const init of spec.initialStates) {
    const k = spec.key(init);
    if (statesByKey.has(k)) continue;
    statesByKey.set(k, init);
    parents.set(k, null);

    if (statesByKey.size > maxStates) {
      return fail({
        kind: "state-cap",
        detail: `FSM "${spec.name}" exceeded maxStates (${maxStates}) while seeding initial states.`,
        initialState: init,
        initialKey: k,
        trace: [],
        violatingState: init,
      });
    }

    for (const inv of spec.invariants) {
      invariantChecks += 1;
      if (!inv.check(init)) {
        return fail({
          kind: "state-invariant",
          invariant: inv.name,
          detail: inv.describe ? inv.describe(init) : `Initial state violated invariant "${inv.name}".`,
          initialState: init,
          initialKey: k,
          trace: [],
          violatingState: init,
        });
      }
    }

    queue.push({ key: k, state: init, depth: 0 });
  }

  // Index-based BFS queue for O(1) dequeue.
  for (let head = 0; head < queue.length; head += 1) {
    const current = queue[head]!;
    if (current.depth > maxDepth) maxDepth = current.depth;

    let enabledFromCurrent = 0;

    for (const action of spec.actions) {
      const next = spec.step(current.state, action);
      if (next === undefined) continue;

      enabledFromCurrent += 1;
      transitionsExplored += 1;
      actionFireCounts[action] += 1;

      const nextKey = spec.key(next);
      if (nextKey !== current.key) {
        stateTransitions += 1;
      }

      for (const tinv of transitionInvariants) {
        invariantChecks += 1;
        if (!tinv.check(current.state, action, next)) {
          const { initialState, initialKey, trace } = reconstructTrace(current.key, statesByKey, parents);
          trace.push({ action, state: next, key: nextKey });
          return fail({
            kind: "transition-invariant",
            invariant: tinv.name,
            detail: tinv.describe
              ? tinv.describe(current.state, action, next)
              : `Transition --[${action}]--> violated "${tinv.name}".`,
            initialState,
            initialKey,
            trace,
            violatingState: next,
            failedAction: action,
          });
        }
      }

      if (!statesByKey.has(nextKey)) {
        if (statesByKey.size >= maxStates) {
          const { initialState, initialKey, trace } = reconstructTrace(current.key, statesByKey, parents);
          trace.push({ action, state: next, key: nextKey });
          return fail({
            kind: "state-cap",
            detail: `FSM "${spec.name}" exceeded maxStates (${maxStates}) at depth ${current.depth + 1}.`,
            initialState,
            initialKey,
            trace,
            violatingState: next,
            failedAction: action,
          });
        }

        statesByKey.set(nextKey, next);
        parents.set(nextKey, { prevKey: current.key, action });

        for (const inv of spec.invariants) {
          invariantChecks += 1;
          if (!inv.check(next)) {
            const { initialState, initialKey, trace } = reconstructTrace(nextKey, statesByKey, parents);
            return fail({
              kind: "state-invariant",
              invariant: inv.name,
              detail: inv.describe ? inv.describe(next) : `State violated invariant "${inv.name}".`,
              initialState,
              initialKey,
              trace,
              violatingState: next,
              failedAction: action,
            });
          }
        }

        queue.push({ key: nextKey, state: next, depth: current.depth + 1 });
      }
    }

    if (spec.noDeadlock && enabledFromCurrent === 0) {
      const { initialState, initialKey, trace } = reconstructTrace(current.key, statesByKey, parents);
      return fail({
        kind: "deadlock",
        detail: `State (${current.key}) has 0 enabled actions.`,
        initialState,
        initialKey,
        trace,
        violatingState: current.state,
      });
    }
  }

  if (requireNonVacuous) {
    if (transitionsExplored === 0) {
      return fail({
        kind: "vacuous",
        detail: `FSM "${spec.name}" explored 0 transitions across ${statesByKey.size} state(s).`,
        trace: [],
      });
    }
    const unused = spec.actions.filter((action) => actionFireCounts[action] === 0 && !allowUnused.has(action));
    if (unused.length > 0) {
      return fail({
        kind: "vacuous",
        detail: `FSM "${spec.name}" has unexercised action(s): ${unused.join(", ")}.`,
        trace: [],
      });
    }
  }

  return {
    name: spec.name,
    ok: true,
    reachableStates: statesByKey.size,
    transitionsExplored,
    stateTransitions,
    maxDepth,
    elapsedMs: nowMs() - started,
    actionFireCounts,
    invariantChecks,
  };
}

export function assertFSM<S, A extends string>(
  spec: FsmSpec<S, A>,
  formatState?: (state: S) => string,
): FsmReport<S, A> {
  const report = exploreFSM(spec);
  if (!report.ok && report.violation) {
    throw new Error(
      `FSM model check failed for "${spec.name}" after ${report.reachableStates} states / ${report.transitionsExplored} transitions (${report.elapsedMs.toFixed(2)} ms):\n${formatCounterexample(report.violation, formatState)}`,
    );
  }
  return report;
}
