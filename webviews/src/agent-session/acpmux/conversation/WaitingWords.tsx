// What the chat waits on the person for, in words ("Waiting for you: allow this?", waitingOn.ts):
// the fold line over a running turn (WorkingFor.tsx) and, for a prompt with no turn yet, the live
// line (Thinking.tsx). One look: the line's own tone under the live spot's one shimmer, no dot, no
// pill, no colour of its own (conversation.css `.cv-thinking.cv-waiting`).
import { useT } from "../i18n";
import { LiveShimmer } from "./LiveShimmer";
import { WAITING_LABEL, type WaitingOn } from "./waitingOn";

export function WaitingWords({ waiting, className }: { waiting: WaitingOn; className?: string }) {
  const t = useT();
  return (
    <output className={`cv-thinking is-shimmer cv-waiting${className ? ` ${className}` : ""}`} data-waiting={waiting}>
      <span className="cv-shimmer__row">
        <LiveShimmer label={t(WAITING_LABEL[waiting])} />
      </span>
    </output>
  );
}
