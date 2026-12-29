import type {
  AcpmuxSessionOffer,
  AcpmuxOfferResult,
  AcpmuxBackgroundState,
  AcpmuxBackgroundTask,
  AcpmuxCompaction,
} from "../model";

/// Claude Code says it is still compacting every 30 seconds (2.1.305): a running note this soon
/// after a row's last one is that compaction going on; a later one is a new compaction.
export const COMPACTION_REPEAT_WINDOW = 90_000;

/// A compaction's next running note on its row: what the row knew (a wrapper's reason), still running.
export function stillRunning(prior: AcpmuxCompaction, next: AcpmuxCompaction): AcpmuxCompaction {
  if (!("inferred" in prior)) return { ...prior, ...next };
  const { inferred: _inferred, ...known } = prior;
  return { ...known, ...next };
}

/// A `compaction` update's state, sizes and, for a failed one, why; undefined for a state
/// acpmux does not send.
export function compactionOf(update: any): AcpmuxCompaction | undefined {
  const state = update?.state;
  if (state !== "running" && state !== "completed" && state !== "failed") return undefined;
  const out: AcpmuxCompaction = { state };
  const trigger = update.trigger;
  if (trigger === "auto" || trigger === "manual") out.trigger = trigger;
  const reason = update.reason;
  if (typeof reason === "string" && reason) out.reason = reason;
  if (state === "failed" && typeof update.error === "string") {
    const error = update.error.trim();
    if (error) out.error = error;
  }
  const preTokens = update.preTokens;
  if (typeof preTokens === "number" && Number.isFinite(preTokens)) out.preTokens = preTokens;
  const postTokens = update.postTokens;
  if (typeof postTokens === "number" && Number.isFinite(postTokens)) out.postTokens = postTokens;
  return out;
}

/// A `background_task_update`'s shell and how it ended; undefined when it names neither.
/// A `session_offer` record's offer, or undefined when it lacks an id, title, prompt or folder.
export function sessionOffer(msg: any): AcpmuxSessionOffer | undefined {
  if (!msg) return undefined;
  const offerId = msg.offerId;
  const title = msg.title;
  const prompt = msg.prompt;
  const cwd = msg.cwd;
  if (
    typeof offerId !== "string" ||
    !offerId ||
    typeof title !== "string" ||
    !title ||
    typeof prompt !== "string" ||
    !prompt ||
    typeof cwd !== "string" ||
    !cwd
  ) {
    return undefined;
  }
  const out: AcpmuxSessionOffer = { offerId, title, prompt, cwd, worktree: msg.worktree === true };
  const harness = msg.harness;
  if (typeof harness === "string" && harness) out.harness = harness;
  const model = msg.model;
  if (typeof model === "string" && model) out.model = model;
  const groupId = msg.groupId;
  if (typeof groupId === "string" && groupId) out.groupId = groupId;
  return out;
}

/// The started offer a `user_message` brings the result of (`_meta.provenance`, kind
/// `offer_result`), or undefined for any other prompt.
export function offerResult(msg: any): AcpmuxOfferResult | undefined {
  const provenance = msg?._meta?.provenance;
  if (provenance?.kind !== "offer_result") return undefined;
  const offerId = provenance.offerId;
  const childSessionId = provenance.childSessionId;
  const title = provenance.title;
  if (typeof offerId !== "string" || typeof childSessionId !== "string" || typeof title !== "string" || !title)
    return undefined;
  return { offerId, childSessionId, title };
}

/// A background shell's update: running in the background, or how it ended.
export type BackgroundUpdate = Omit<AcpmuxBackgroundTask, "state"> & {
  state: AcpmuxBackgroundState["state"];
};

export function backgroundTask(update: any, at?: number): BackgroundUpdate | undefined {
  const state = update.state;
  if (
    typeof update.toolCallId !== "string" ||
    (state !== "running" && state !== "completed" && state !== "failed" && state !== "stopped")
  ) {
    return undefined;
  }
  const ownerId =
    typeof update.ownerId === "string"
      ? update.ownerId
      : typeof update.subagentSessionId === "string"
        ? update.subagentSessionId
        : typeof update.subagent === "string"
          ? update.subagent
          : typeof update?._meta?.acpmux?.subagent === "string"
            ? update._meta.acpmux.subagent
            : undefined;
  const ownerTitle =
    typeof update.ownerTitle === "string"
      ? update.ownerTitle.trim()
      : typeof update.subagentTitle === "string"
        ? update.subagentTitle.trim()
        : undefined;
  const startedAt = typeof update.startedAt === "number" ? update.startedAt : undefined;
  const endedAt = state === "running" ? undefined : typeof update.endedAt === "number" ? update.endedAt : at;
  const out: BackgroundUpdate = {
    toolCallId: update.toolCallId,
    command: typeof update.command === "string" ? update.command : "",
    state,
  };
  if (ownerId) out.ownerId = ownerId;
  if (ownerTitle) out.ownerTitle = ownerTitle;
  if (typeof update.description === "string") {
    const description = update.description.trim();
    if (description) out.description = description;
  }
  if (startedAt !== undefined) out.startedAt = startedAt;
  if (endedAt !== undefined) out.endedAt = endedAt;
  if (typeof update.reason === "string" && update.reason) out.reason = update.reason;
  if (typeof update.summary === "string" && update.summary) out.summary = update.summary;
  if (Number.isInteger(update.exitCode)) out.exitCode = update.exitCode as number;
  return out;
}

const BG_NOTICE_PREFIX = 'Background command "';
const BG_EXIT_PAREN = " (exit code ";
const BG_EXIT_WITH = " with exit code ";

/// Older task_started records put the SDK's description in the command field. A completion
/// notice can still name that task explicitly, even when the original Bash call was never saved.
export function backgroundNoticeLabel(task: BackgroundUpdate): string | undefined {
  const state = task.state;
  if (state === "running") return undefined;
  const summary = task.summary;
  if (!summary || summary.length > 4096 || !summary.startsWith(BG_NOTICE_PREFIX)) return undefined;
  let end = summary.length;
  const lastCode = summary.charCodeAt(end - 1);
  if (lastCode === 41) {
    let i = end - 2;
    let digits = 0;
    while (i >= 0) {
      const ch = summary.charCodeAt(i);
      if (ch < 48 || ch > 57) break;
      digits += 1;
      i -= 1;
    }
    if (digits > 0) {
      if (i >= 0 && summary.charCodeAt(i) === 45) i -= 1;
      const prefixStart = i + 1 - BG_EXIT_PAREN.length;
      if (prefixStart >= BG_NOTICE_PREFIX.length && summary.startsWith(BG_EXIT_PAREN, prefixStart)) {
        end = prefixStart;
      }
    }
  } else if (lastCode >= 48 && lastCode <= 57) {
    let i = end - 1;
    let digits = 0;
    while (i >= 0) {
      const ch = summary.charCodeAt(i);
      if (ch < 48 || ch > 57) break;
      digits += 1;
      i -= 1;
    }
    if (digits > 0) {
      if (i >= 0 && summary.charCodeAt(i) === 45) i -= 1;
      const prefixStart = i + 1 - BG_EXIT_WITH.length;
      if (prefixStart >= BG_NOTICE_PREFIX.length && summary.startsWith(BG_EXIT_WITH, prefixStart)) {
        end = prefixStart;
      }
    }
  }
  const suffix = state === "completed" ? '" completed' : state === "failed" ? '" failed' : '" was stopped';
  const labelEnd = end - suffix.length;
  if (labelEnd <= BG_NOTICE_PREFIX.length || !summary.startsWith(suffix, labelEnd)) return undefined;
  for (let i = BG_NOTICE_PREFIX.length; i < labelEnd; i += 1) {
    const ch = summary.charCodeAt(i);
    if (ch === 10 || ch === 13) return undefined;
  }
  return summary.slice(BG_NOTICE_PREFIX.length, labelEnd).trim() || undefined;
}
