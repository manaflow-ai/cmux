import { Surface } from "../../ui/surface/Surface";
import { Tooltip } from "../../ui/Tooltip";
import { AlertCircle, Folder } from "./conversation/icons";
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

/// The folder start question above the composer (home folder or broad folder like `/`).
/// Uses the same unified C2 `<Surface role="ask">` card frame and action rhythm as `TrustAsk.tsx`:
/// icon + title header, full-width explanation body, secondary cancel leading, solid primary confirm trailing.
export function StartFolderAsk({
  ask,
  agent,
  current,
  error,
  confirming,
  onUse,
  onCancel,
}: {
  ask: FolderAsk;
  /// The active agent's display name for the folder-access explanation (falls back to `trust.agent`).
  agent?: string;
  /// The chat's start folder now, when it has one (else it starts in the private folder).
  current?: string;
  error?: string;
  confirming?: boolean;
  onUse(): void;
  onCancel(): void;
}) {
  const t = useT();
  const canConfirm = ask.reason === "home" || ask.confirmable === true;
  const title =
    ask.reason === "home" || canConfirm
      ? t("trust.askFolder", { folder: ask.cwd })
      : t("startFolder.root", { folder: ask.cwd });
  const detail =
    ask.reason === "home"
      ? t("startFolder.homeQuestion")
      : canConfirm
        ? t("trust.allowsFolder", { agent: agent || t("trust.agent") })
        : undefined;
  const cancelLabel =
    current && !isAgentHome(current)
      ? t("startFolder.keep", { folder: projectLabel(current) })
      : t("startFolder.usePrivate");
  return (
    <Surface
      as="div"
      // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
      role="ask"
      tone={error ? "danger" : undefined}
      className="acpmux-trust-ask acpmux-start-folder-ask"
      data-asking=""
      aria-live="polite"
    >
      <Surface.Header icon={error ? <AlertCircle size={16} /> : <Folder size={16} />}>
        <Tooltip label={ask.cwd}>
          <span className="acpmux-trust-ask-text">{title}</span>
        </Tooltip>
      </Surface.Header>
      {(detail || error) && (
        <Surface.Body className="acpmux-trust-ask-body">
          {detail && <p className="acpmux-trust-ask-detail">{detail}</p>}
          {error && (
            <p className="acpmux-trust-ask-detail acpmux-trust-ask-alert" role="alert">
              {error}
            </p>
          )}
        </Surface.Body>
      )}
      <Surface.Actions className="acpmux-trust-ask-actions">
        <Surface.Action kind="secondary" className="acpmux-trust-ask-action" onClick={onCancel}>
          {cancelLabel}
        </Surface.Action>
        {canConfirm && (
          <Surface.Trailing>
            <Surface.Action
              kind="primary"
              className="acpmux-trust-ask-action acpmux-trust-ask-primary"
              disabled={confirming}
              onClick={onUse}
            >
              {ask.reason === "home" ? t("startFolder.useHome") : t("trust.trustFolder")}
            </Surface.Action>
          </Surface.Trailing>
        )}
      </Surface.Actions>
    </Surface>
  );
}
