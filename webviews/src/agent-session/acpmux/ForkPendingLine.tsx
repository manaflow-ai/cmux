import { WaitSpinner } from "./conversation/WaitSpinner";
import { waitedText } from "./hostErrorModel";
import { useT } from "./i18n";
import { useNow } from "./subagents/subagentGroupModel";

/// How long a fork runs before the line counts its time: a fork that answers sooner shows the
/// line only, no number that changes once and is gone.
export const FORK_COUNT_AFTER_MS = 2000;

/// A pending fork acpmux has not answered yet, in the stack above the composer as the host's
/// waiting line is (bottomStack.css): a spinner, "Forking…", and how long after a moment. Never a
/// row of the transcript: the chat's own rows stay as they were (Leo, 2026-11-06: "forking text is
/// weird"). `switching`: a switch onto another harness's model, which says "Switching to <model>…"
/// (or "Switching models…" with no name): the person picked a model, and "Forking" names the
/// mechanism, not what they asked for. `now`: a fixed clock for the gallery; the pane passes none
/// and the line counts each second.
export function ForkPendingLine({
  since,
  switching,
  onCancel: _onCancel,
  now: fixedNow,
}: {
  since: number;
  switching?: { model?: string };
  onCancel?(): void;
  now?: number;
}) {
  const t = useT();
  const ticking = useNow(fixedNow === undefined);
  const waited = (fixedNow ?? ticking) - since;
  return (
    <output className="acpmux-host-line acpmux-fork-pending" aria-live="polite" data-fork-pending>
      <span className="acpmux-fork-pending-chip">
        <WaitSpinner size={12} loading />
        <span className="acpmux-host-line-message">
          {switching
            ? switching.model
              ? t("notice.switchingTo", { model: switching.model })
              : t("notice.switchingModels")
            : t("notice.forking")}
          {waited >= FORK_COUNT_AFTER_MS && <span className="acpmux-fork-pending-time">{waitedText(waited)}</span>}
        </span>
      </span>
    </output>
  );
}
