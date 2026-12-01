// A compaction of the chat's context, noted where it happened (acpmux `compaction`): "Compacting
// the conversation…" while it runs, then how it ended: how much context it left, or why it
// failed. One whose turn ended before its end was heard says only that it ended: Claude Code never
// said it failed, and it often finished (Leo, 2026-10-21: "what the hell is this compaction fail?
// But it literally succeeded"). One compaction is one note, however often Claude Code says it is
// still compacting. A compaction account gateway ran to move the chat to another account says so. Drawn as a tool row, like a
// background task's end (BackgroundTaskNote.tsx).
//
// A failover note says acpmux moved the chat onto its fallback harness after a usage limit, which
// is otherwise invisible: the turn just goes on, answered by another harness.
//
// A policy note says the chat's harness cannot keep its permission policy (acpmux
// `policy_unenforced`), which is otherwise invisible too: the chat still names the policy while
// its agent runs without the asks the policy would answer.
import { useExperimentSwitch } from "../../../experiments/switches";
import { type StringKey, useT } from "../i18n";
import type { AcpmuxCompaction, AcpmuxFailover, AcpmuxPolicyUnenforced } from "../model";
import { ArrowRight, Lock, SummaryToggle } from "./icons";
import { CACHE_EXPIRY_REASON } from "./cacheCompaction";
import { compactTokens } from "./compactionNoteModel";
import { LiveShimmer } from "./LiveShimmer";
import { SHIMMER_CLASS } from "./Thinking";
export function CompactionNote({ compaction }: { compaction: AcpmuxCompaction }) {
  const t = useT();
  const showThreshold = useExperimentSwitch("compactionThresholdInsight");
  const { state, inferred, reason, error, preTokens, postTokens } = compaction;
  // How it ended was never heard: neither a failure nor a completion is claimed.
  const unheard = state === "failed" && inferred === true && !error;
  const accountSwitch = reason === "account_switch";
  // acpmux's cache timer ran it (cacheCompaction.ts): the note says so, since no one typed /compact.
  const cacheExpiry = reason === CACHE_EXPIRY_REASON;
  let text: string;
  if (state === "running")
    text = accountSwitch
      ? t("compaction.runningAccountSwitch")
      : cacheExpiry
        ? t("compaction.runningCacheExpiry")
        : t("turn.live.compacting");
  else if (unheard) text = t("compaction.ended");
  else if (state === "failed") text = error ? t("compaction.failedWithError", { error }) : t("compaction.failed");
  else {
    text = accountSwitch
      ? t("compaction.completedAccountSwitch")
      : cacheExpiry
        ? t("compaction.completedCacheExpiry")
        : t("compaction.completed");
    if (preTokens !== undefined && postTokens !== undefined)
      text = t("compaction.withSizes", { text, before: compactTokens(preTokens), after: compactTokens(postTokens) });
    if (
      showThreshold &&
      compaction.trigger === "auto" &&
      !reason &&
      preTokens !== undefined &&
      Number.isSafeInteger(preTokens) &&
      preTokens > 0
    ) {
      if (postTokens === undefined) text = t("compaction.automaticAt", { before: compactTokens(preTokens) });
      text = t("compaction.thresholdInsight", { text });
    }
  }
  // A compaction still running with no live line to fold into (one that starts out of turn, after
  // the turn ended or between turns): drawn as the live line draws "Compacting conversation", its
  // words under the one shimmer and no spinner icon, so it looks the same whenever it runs (Leo,
  // 2026-11-29: "this is some sort of weird special compact that occurs out-of turn that doesnt have
  // the same appearance as the usual non-icon glimmer").
  if (state === "running")
    return (
      <div className="cv-worked cv-worked--live cv-compaction" data-state="running" data-compacting="">
        <output className={`cv-thinking ${SHIMMER_CLASS}`}>
          <span className="cv-shimmer__row">
            <LiveShimmer label={text} />
          </span>
        </output>
      </div>
    );
  return (
    <div className="cv-tools">
      <div className="cv-tool cv-compaction" data-state={unheard ? "ended" : state}>
        <span className="cv-tool__icon">
          <SummaryToggle />
        </span>
        <span className="cv-tool__text">{text}</span>
      </div>
    </div>
  );
}

export function FailoverNote({ failover }: { failover: AcpmuxFailover }) {
  const t = useT();
  return (
    <div className="cv-tools">
      <div className="cv-tool cv-failover">
        <span className="cv-tool__icon">
          <ArrowRight />
        </span>
        <span className="cv-tool__text">{t("failover.continued", { from: failover.from, to: failover.to })}</span>
      </div>
    </div>
  );
}

/// The name of each acpmux permission policy a harness can fail to keep (approve-all always holds).
const POLICY_NAMES: Record<string, StringKey> = {
  ask: "policy.ask",
  "approve-reads": "policy.approveReads",
  "approve-edits": "policy.approveEdits",
  "deny-all": "policy.denyAll",
};

export function PolicyUnenforcedNote({ note }: { note: AcpmuxPolicyUnenforced }) {
  const t = useT();
  const name = POLICY_NAMES[note.policy];
  // A policy this pane does not know yet keeps acpmux's id.
  const values = { policy: name ? t(name) : note.policy };
  return (
    <div className="cv-tools">
      <div className="cv-tool cv-policy-unenforced">
        <span className="cv-tool__icon">
          <Lock />
        </span>
        <span className="cv-tool__text cv-policy-unenforced__text">
          {note.why === "ownSettings"
            ? t("policyUnenforced.ownSettings", values)
            : t("policyUnenforced.noAskingMode", values)}
        </span>
      </div>
    </div>
  );
}
