// Retry for a subagent or sub-session that failed on a transient error (Leo 2026-10-26: "this
// needs to retry :("). acpmux retries on its own (`autoResumeDelaysMs`) and reports it on the
// session row (`retry`, session/list) and on each `_meta.acpmux.subagents` entry (`retry` while
// waiting, `retryable` when retryable). A waiting row reads "Retrying (2/4) after a capacity error".
// A failed row offers Retry, which asks acpmux (`_acpmux/retry`) to run it now; for a Claude
// Agent-tool subagent acpmux prompts the parent to resume it by agent id. Where acpmux cannot (no
// `retryable`, no method, a shell run of another family) the row offers no Retry (Leo, 2026-11-14:
// "we maybe want to remove the "ask parent to retry" if we haven't already").
//
// The daemon's field names live in ``readRetry`` and ``RETRY_METHOD`` alone.
import type { ConnectionQuietKeys } from "../../../ui/lasting";
import { AutoRetryLoop, type AutoRetryOptions } from "../autoRetry";
import { readCapacityWait } from "../capacityWait";
import type { StringKey, Translate } from "../i18n";
import type { RetrySummary } from "../protocol/generated/types";
import type { Subagent } from "./subagent";

/// A retry acpmux scheduled: attempt, of, reason, and when it runs (epoch ms). The session row's
/// is `RetrySummary`; a subagent's carries the same fields.
export type RetryState = Pick<RetrySummary, "attempt" | "of"> &
  Partial<Pick<RetrySummary, "nextAt">> & { reason?: string };

/// acpmux's on-demand retry: `{sessionId, subagentId?}` answers `{promptId, turnId?, kind}`.
export const RETRY_METHOD = "_acpmux/retry";

const positive = (value: unknown) =>
  typeof value === "number" && Number.isInteger(value) && value > 0 ? value : undefined;

/// acpmux's `retry` field: state while waiting, null once none, undefined when the record doesn't
/// say (a progress report leaves it as it was).
export function readRetry(raw: unknown): RetryState | null | undefined {
  if (raw === null) return null;
  if (!raw || typeof raw !== "object") return undefined;
  const value = raw as Record<string, unknown>;
  const attempt = positive(value.attempt);
  const of = positive(value.of);
  if (attempt === undefined || of === undefined) return undefined;
  return {
    attempt,
    of: Math.max(attempt, of),
    ...(typeof value.reason === "string" && value.reason && { reason: value.reason }),
    ...(typeof value.nextAt === "number" && Number.isFinite(value.nextAt) && { nextAt: value.nextAt }),
  };
}

/// Folds a subagent record's retry fields into `agent` (subagentFold.ts `apply`). A retry that
/// went away while the subagent still failed means acpmux gave up: the line says how many tries.
export function applyRetry(
  agent: Pick<Subagent, "retry" | "retryable" | "retriedOut" | "state" | "error" | "capacityWait">,
  change: { retry?: unknown; retryable?: unknown; error?: unknown; capacityWait?: unknown },
): void {
  if (typeof change.retryable === "boolean") agent.retryable = change.retryable;
  if (typeof change.error === "string" && change.error.trim()) agent.error = change.error.replace(/\s+/g, " ").trim();
  if (Object.prototype.hasOwnProperty.call(change, "capacityWait")) {
    const wait = readCapacityWait(change.capacityWait);
    if (wait) agent.capacityWait = wait;
    else delete agent.capacityWait;
  }
  const retry = readRetry(change.retry);
  if (retry === undefined) return;
  // A cleared wait may have fired or run out: only the `subagent_retry` record says which
  // (``applyRetryStep``).
  if (retry) {
    agent.retry = retry;
    delete agent.retriedOut;
  } else delete agent.retry;
}

/// acpmux's `subagent_retry` record of one automatic retry step (`hub/subagent_retry.rs`):
/// `exhausted` means it gave up; scheduled or fired means retrying again. Returns whether the
/// subagent changed.
export function applyRetryStep(agent: Pick<Subagent, "retriedOut">, step: Record<string, unknown>): boolean {
  if (step.outcome === "exhausted") {
    const tries = readRetry({ attempt: step.attempt ?? step.of, of: step.of, reason: step.reason });
    if (!tries) return false;
    agent.retriedOut = tries;
    return true;
  }
  if ((step.outcome === "scheduled" || step.outcome === "fired") && agent.retriedOut) {
    delete agent.retriedOut;
    return true;
  }
  return false;
}

/// Where a row stands with acpmux's retry. Every surface reads it from ``subagentRetry`` or
/// ``sessionRetry`` alone, so they agree:
/// - `retrying`: a retry waits; no Retry, no Restart. Once fired, `retry` clears and the row reads
///   failed until the subagent runs: a Retry then is refused `retry.busy`.
/// - `settling`: acpmux is deciding or starting a sub-session's retry (`retryDeciding`); likewise.
/// - `failed`: nothing retries it; `action` is the offered Retry, `gaveUp` the automatic retries used.
/// - `none`: not failed, a nested subagent, or a sub-session whose chat runs again.
export type RetryPhase =
  | { kind: "retrying"; retry: RetryState }
  | { kind: "settling" }
  | { kind: "failed"; action?: RetryAction; gaveUp?: RetryState }
  | { kind: "none" };

const NONE: RetryPhase = { kind: "none" };
const SETTLING: RetryPhase = { kind: "settling" };

/// A sub-session's retry fields from its session row (subsessions.ts ``SubsessionInfo``).
/// `error`: why its turn failed, shown on its end line (SubagentDoneLine.tsx).
export type SessionRetryFields = { retry?: RetryState; retryDeciding?: true; state?: string; error?: string };

/// A subagent's phase. `child`: a sub-session's session row, where acpmux keeps its retry.
/// `capabilities`: from acpmux's `initialize`; undefined means try the method. If named and
/// lacking this row's: no Retry.
export function subagentRetry(
  agent: Pick<
    Subagent,
    "state" | "parent" | "retry" | "retriedOut" | "retryable" | "child" | "harness" | "capacityWait"
  >,
  capabilities?: ReadonlySet<string>,
  child?: SessionRetryFields,
): RetryPhase {
  if (agent.parent !== null || (agent.state !== "failed" && agent.state !== "disconnected")) return NONE;
  // A sub-session whose chat runs again is no failure to retry.
  if (child?.state !== undefined && child.state !== "failed") return NONE;
  const retry = agent.retry ?? child?.retry;
  if (retry) return { kind: "retrying", retry };
  // The daemon keeps a capacity hold while the resume is in flight, after `retry` clears.
  if (agent.capacityWait) return SETTLING;
  if (child?.retryDeciding) return SETTLING;
  const served = (capability: string) => !capabilities || capabilities.has(capability);
  const action: RetryAction | undefined = agent.child
    ? served(TURN_RETRY)
      ? "daemon"
      : undefined
    : !agent.harness && agent.retryable && served(SUBAGENT_RETRY)
      ? "daemon"
      : undefined;
  return { kind: "failed", ...(action && { action }), ...(agent.retriedOut && { gaveUp: agent.retriedOut }) };
}

/// A sub-session's phase from its session row (card, summary list, tray): only a failed one
/// retries. Its Retry is on its end line (``subagentRetry``).
export function sessionRetry(session: SessionRetryFields & { state: string }): RetryPhase {
  if (session.state !== "failed") return NONE;
  if (session.retry) return { kind: "retrying", retry: session.retry };
  if (session.retryDeciding) return SETTLING;
  return { kind: "failed" };
}

/// The retry a row shows working on (spinner, "Retrying (2/4) …"), if any. `child`: a
/// sub-session's session row.
export const retrying = (agent: Parameters<typeof subagentRetry>[0], child?: SessionRetryFields) => {
  const phase = subagentRetry(agent, undefined, child);
  return phase.kind === "retrying" ? phase.retry : undefined;
};

/// The fields a subagent's retry is read from, as one cache-key part (runningTray.ts, App.tsx): a
/// change to any of them redraws its rows.
export function retryKey(
  agent: Pick<Subagent, "retry" | "retriedOut" | "retryable" | "error" | "capacityWait">,
): string {
  const part = (r?: RetryState) => (r ? `${r.attempt}/${r.of}/${r.reason ?? ""}` : "");
  const wait = agent.capacityWait;
  return [
    part(agent.retry),
    part(agent.retriedOut),
    agent.retryable ?? "",
    agent.error ?? "",
    wait?.reason ?? "",
    wait?.resumesAt ?? "",
  ].join("\u0001");
}

const REASON: Record<string, StringKey> = {
  capacity: "retry.waiting.capacity",
  transport: "retry.waiting.transport",
  agent_exited: "retry.waiting.agentExited",
};

/// "Retrying (2/4) after a capacity error".
export function retryLabel(t: Translate, retry: RetryState): string {
  const values = { attempt: retry.attempt, of: retry.of };
  return t((retry.reason && REASON[retry.reason]) || "retry.waiting", values);
}

/// Whether a row's retry has waited out the shared bound, by key: `useConnectionQuietKeys`
/// (ui/lasting.ts). A retry heals itself, so for its first `CONNECTION_QUIET_MS` the row reads as
/// running (Leo, 2026-11-14: "i also want all our connectivity stuff to shut up").
export type RetryQuiet = ConnectionQuietKeys;

/// A subagent's retry key (``RetryQuiet``), the same on every surface.
export const subagentRetryKey = (agent: Pick<Subagent, "id">) => `agent:${agent.id}`;

/// A sub-session's retry key (``RetryQuiet``), the same on every surface.
export const sessionRetryKey = (sessionId: string) => `session:${sessionId}`;

/// A row's state words while acpmux retries: "Retrying (2/4) after a capacity error" once the
/// retry outlasts the bound (``RetryQuiet``), the running word before; undefined when none waits.
/// Every draw asks, so an ended retry is forgotten.
export function retryWords(
  t: Translate,
  retry: RetryState | undefined,
  key: string,
  connectionQuiet: RetryQuiet,
): string | undefined {
  const lasting = connectionQuiet(key, retry !== undefined);
  if (!retry) return undefined;
  return lasting ? retryLabel(t, retry) : t("subagents.state.running");
}

/// Whether a prompt record is acpmux's continuation, not the person's: provenance `auto_resume`
/// (turn retry), `subagent_retry` (subagent resumed by agent id) or `subagent_resume` (the row's
/// Resume, hub/subagent_resume.rs).
export function isRetryContinuation(msg: { _meta?: { provenance?: unknown } } | undefined): boolean {
  const kind = (msg?._meta?.provenance as { kind?: unknown } | undefined)?.kind;
  return kind === "auto_resume" || kind === "subagent_retry" || kind === "subagent_resume";
}

/// acpmux's ask that the chat's agent resume a transiently failed subagent (hub/subagent_retry.rs
/// `retry_text`): name and/or agent id, and the error. Queued, its row is a compact labelled line,
/// the name after "Resume subagent" (ComposerQueue.tsx), never the agent's text (Leo, 2026-10-30:
/// "this looks weird and unrendered").
export type SubagentRetryNotice = { name?: string; agentId?: string; error?: string };

/// `retry_text`'s words: `Your subagent "<name>" (agent id <id>) failed on a transient upstream
/// error (<error>). Resume it …`, the name left out when acpmux has none. acpmux writes the name as
/// it is, so a name may hold quotes: it ends at the `" (agent id ` that follows it.
// l10n-allow: acpmux's words to the agent (retry_text), matched, never shown
const RETRY_WORDS =
  /^Your subagent (?:"([^\n]*?)" )?\(agent id ([^)\s]+)\) failed on a transient upstream error(?: \(([^\n]*?)\)\. Resume it)?/;

/// The resume acpmux asked for: only a prompt whose record has `subagent_retry` provenance (its
/// `queued` record; any edit drops it, making the prompt the person's). The words give name and
/// error. Text alone decides nothing: a person's prompt may read the same, and a queue listing
/// names no provenance (`fromAgent` and `author` are null for both).
export function subagentRetryNotice(
  text: string,
  msg?: { _meta?: { provenance?: unknown } },
): SubagentRetryNotice | undefined {
  const provenance = msg?._meta?.provenance as Record<string, unknown> | undefined;
  if (provenance?.kind !== "subagent_retry") return undefined;
  const given = (key: string) =>
    typeof provenance[key] === "string" && (provenance[key] as string).trim()
      ? (provenance[key] as string).trim()
      : undefined;
  // acpmux names subagent and error in the provenance; an older one only in the words.
  const words = RETRY_WORDS.exec(text.trimStart());
  const agentId = given("agentId") ?? words?.[2];
  const [name, error] = [given("name") ?? words?.[1]?.trim(), given("error") ?? words?.[3]?.trim()];
  if (!name && !agentId) return undefined;
  return { ...(name ? { name } : {}), ...(agentId ? { agentId } : {}), ...(error ? { error } : {}) };
}

/// What a row's Retry does: `daemon` asks acpmux, the only retrier.
export type RetryAction = "daemon";

/// The Retry a failed row offers (``subagentRetry``): acpmux sub-sessions and subagents acpmux
/// says it can retry go to acpmux; others get none.
export function retryActionOf(
  agent: Parameters<typeof subagentRetry>[0],
  capabilities?: ReadonlySet<string>,
): RetryAction | undefined {
  const phase = subagentRetry(agent, capabilities);
  return phase.kind === "failed" ? phase.action : undefined;
}

/// The short note a Retry acpmux refused leaves on its row.
export type RetryNote = "retry.nothingFailed" | "retry.busy" | "retry.failed" | "retry.running" | "retry.gone";

/// acpmux's `_acpmux/retry` capabilities (capabilities.rs): `turn-retry-v1` retries a
/// sub-session's failed turn, `subagent-retry-v1` a subagent.
export const TURN_RETRY = "turn-retry-v1";
export const SUBAGENT_RETRY = "subagent-retry-v1";

/// What a row's Retry reaches: acpmux's request and its served capabilities (undefined: try the
/// method).
export type RetryDeps = {
  request: (method: string, params: Record<string, unknown>) => Promise<unknown>;
  capabilities?: ReadonlySet<string>;
  /// Whether the pane still shows the row's chat, connected; checked before asking acpmux. An
  /// unreachable Retry is refused `retry.failed`, never sent.
  reaches?: () => boolean;
};

/// A refusal's words. `retry.nothing_failed` gives `data.why`: running again, or gone (chat
/// closed, subagent resumed, replaced, ended or forgotten), else nothing failed. `unsupported`: no
/// method or no subagent retry; a failed turn's Retry then resends its prompt (turnRetry.ts), a
/// subagent's says `retry.failed`.
export function refusalNote(error: unknown): RetryNote | "unsupported" {
  const value = (error ?? {}) as { code?: unknown; reason?: unknown; data?: { why?: unknown } };
  const codes = [value.code, value.reason].map((part) => (part === undefined ? "" : String(part)));
  const has = (code: string) => codes.includes(code);
  if (has("retry.busy")) return "retry.busy";
  if (has("retry.nothing_failed")) {
    const why = value.data?.why;
    if (why === "running") return "retry.running";
    if (typeof why === "string" && ["closed", "resumed", "replaced", "ended", "forgotten"].includes(why))
      return "retry.gone";
    return "retry.nothingFailed";
  }
  if (has("retry.stopped") || has("retry.unknown_subagent")) return "retry.gone";
  if (has("retry.subagent_unsupported") || has("-32601")) return "unsupported";
  return "retry.failed";
}

/// Runs a row's Retry for `agent` of chat `chat` via acpmux (``retryActionOf``). Settles with the
/// note to show, or undefined when it went. Preventing a second Retry is the row's (button
/// disabled) and acpmux's (`retry.busy`); this keeps no state.
export async function runRetry(agent: RetryTarget, chat: string, deps: RetryDeps): Promise<RetryNote | undefined> {
  if (!retryActionOf(agent, deps.capabilities)) return undefined;
  if (deps.reaches !== undefined && !deps.reaches()) return "retry.failed";
  const params = agent.child ? { sessionId: agent.child } : { sessionId: chat, subagentId: agent.id };
  try {
    await deps.request(RETRY_METHOD, params);
    return undefined;
  } catch (error) {
    const note = refusalNote(error);
    return note === "unsupported" ? "retry.failed" : note;
  }
}

export type RetryTarget = Parameters<typeof retryActionOf>[0] & Pick<Subagent, "id">;

/// A Retry or Resume the person chose, asked of acpmux until it is not refused `retry.busy`. acpmux
/// refuses a person's retry while a turn runs (or a Resume is already out) and never queues it
/// (hub/mod.rs `no_queue`); "Busy, try again shortly" asked the person to click again for what they
/// already chose (Leo, 2026-11-22: "vacuous decisions like that should be just done"). So the row
/// stays busy and asks again on its own (autoRetry.ts: jittered backoff from 1 s to 30 s, only while
/// the page is visible), until acpmux takes it or answers anything else. `stop` ends the wait (the
/// row went away): its answer is then never given.
export function untilNotBusy(
  attempt: () => Promise<RetryNote | undefined>,
  options: AutoRetryOptions = {},
): { answer: Promise<RetryNote | undefined>; stop: () => void } {
  let stopped = false;
  let loop: AutoRetryLoop | undefined;
  const onVisibility = () => loop?.wake();
  const end = () => {
    loop?.dispose();
    if (typeof document !== "undefined") document.removeEventListener("visibilitychange", onVisibility);
  };
  const answer = new Promise<RetryNote | undefined>((resolve, reject) => {
    const ask = () => {
      loop?.pause();
      attempt().then(
        (note) => {
          if (stopped) return;
          if (note === "retry.busy") return loop?.fail();
          end();
          resolve(note);
        },
        (error: unknown) => {
          if (stopped) return;
          end();
          reject(error);
        },
      );
    };
    loop = new AutoRetryLoop(ask, options);
    if (typeof document !== "undefined") document.addEventListener("visibilitychange", onVisibility);
    ask();
  });
  return {
    answer,
    stop: () => {
      stopped = true;
      end();
    },
  };
}
