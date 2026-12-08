import { useT } from "./i18n";
import { isAgentHome, projectLabel } from "./sessionList";
import { type FolderAsk } from "./startFolderModel";
/// New Worktree's refusal above the composer: what happened in plain words, Retry (when the folder
/// is known, the same ask again) and Dismiss. The host's own words are in the log.
/// `message`: the host's own words for the failure (a GitHub repository's clone), in place of the plain one.
export function WorktreeFailure({
  message,
  onRetry,
  onDismiss,
}: {
  message?: string;
  onRetry?(): void;
  onDismiss(): void;
}) {
  const t = useT();
  return (
    <output className="acpmux-switch-notice acpmux-folder-choice">
      <span role="alert">{message ?? t("worktree.failedPlain")}</span>{" "}
      {/* retry-prompt-ok: makes the worktree again (a new branch and checkout on disk, a clone for a GitHub repository). */}
      {onRetry && (
        <>
          <button type="button" className="acpmux-folder-choice-button" onClick={onRetry}>
            {t("project.retry")}
          </button>{" "}
        </>
      )}
      <button type="button" className="acpmux-folder-choice-button" onClick={onDismiss}>
        {t("worktree.dismiss")}
      </button>
    </output>
  );
}

/// The question above the composer, in the place of the private-folder line: what the home
/// folder means for the agent, Use Home Folder, and the way back (the private folder, or the
/// workspace's folder the chat keeps). `/` gets no Use button. `error` is the refusal in plain words.
export function StartFolderAsk({
  ask,
  current,
  error,
  confirming,
  onUse,
  onCancel,
}: {
  ask: FolderAsk;
  /// The chat's start folder now, when it has one (else it starts in the private folder).
  current?: string;
  error?: string;
  confirming?: boolean;
  onUse(): void;
  onCancel(): void;
}) {
  const t = useT();
  const canConfirm = ask.reason === "home" || ask.confirmable === true;
  return (
    <output className="acpmux-switch-notice acpmux-folder-choice acpmux-start-folder-ask" aria-live="polite">
      {ask.reason === "home"
        ? t("startFolder.homeQuestion")
        : canConfirm
          ? t("trust.askFolder", { folder: ask.cwd })
          : t("startFolder.root", { folder: ask.cwd })}{" "}
      {canConfirm && (
        <button type="button" className="acpmux-folder-choice-button" disabled={confirming} onClick={onUse}>
          {ask.reason === "home" ? t("startFolder.useHome") : t("trust.trustFolder")}
        </button>
      )}{" "}
      <button type="button" className="acpmux-folder-choice-button" onClick={onCancel}>
        {current && !isAgentHome(current)
          ? t("startFolder.keep", { folder: projectLabel(current) })
          : t("startFolder.usePrivate")}
      </button>
      {error && (
        <>
          {" "}
          <span role="alert">{error}</span>
        </>
      )}
    </output>
  );
}
