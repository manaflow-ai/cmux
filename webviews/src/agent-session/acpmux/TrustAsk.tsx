import { useId, useRef, useState } from "react";
import { Button } from "../../ui/Button";
import { Surface } from "../../ui/surface/Surface";
import { Tooltip } from "../../ui/Tooltip";
import { AlertCircle, ArrowRight, Check, ChevronRight, Folder, Lock, OpenBook, Undo } from "./conversation/icons";
import { useT } from "./i18n";
import { isAgentHome } from "./sessionList";
import type { FolderTrustAsk } from "./useFolderTrustAsk";
import { trustSubject, trustedLabel } from "./trustAskModel";

/// The folder trust question among the chat's permission asks, above the composer. Uses the same
/// `<Surface role="ask">` card frame and button rhythm as the unified C2 permission cards
/// (`PermissionCard.tsx`, `permissions/Panel.tsx`): icon + title header, full-width description or
/// recessed option well, and secondary action(s) leading with the solid primary action trailing.
/// After "Not now", recovery choices (`Read-only here`, `Continue without folder`) sit as paired
/// rows inside a recessed `<Surface.Inset>` well, with `Undo` leading and `Trust folder` / `Trust
/// repo` trailing.
export function TrustAsk({
  ask,
  agent,
  onTrust,
  onTrustRepo,
  onDistrust,
  onUndo,
  onContinueWithoutFolder,
  onContinueReadOnly,
  answers = true,
}: {
  ask: FolderTrustAsk;
  agent: string;
  /// This pane can record an answer (not a remote chat whose host keeps it). Without it the card
  /// only says where the folder stands: Trust, Not now and Undo would each send an answer the host
  /// refuses, and that refusal's failed state would offer Trust again.
  answers?: boolean;
  /// Trust only this folder.
  onTrust(): void;
  /// Trust the repository holding the folder (every worktree of it).
  onTrustRepo?(): void;
  onDistrust(): void;
  onUndo(): void;
  /// Continue in the private no-project chat after explicitly declining this folder.
  onContinueWithoutFolder?(): void | Promise<void>;
  /// Continue in this same folder, read-only (acpmux hub/restricted.rs), after declining it.
  onContinueReadOnly?(): void | Promise<void>;
}) {
  const t = useT();
  const readOnlyDetailId = useId();
  const withoutFolderDetailId = useId();
  const [continuing, setContinuing] = useState(false);
  const continuingRef = useRef(false);
  const [continueError, setContinueError] = useState(false);
  // A workspace's new chat starts in its private folder under Application Support: named in words.
  const owned = isAgentHome(ask.cwd);
  const subject = trustSubject(ask);
  const { folder, repo } = subject;
  const recovery =
    ask.state === "decided" &&
    ask.level === "untrusted" &&
    answers &&
    !!(onContinueWithoutFolder || onContinueReadOnly);
  // One recovery at a time: both start a chat that takes this one's draft.
  const runRecovery = (action: () => void | Promise<void>) => {
    if (continuingRef.current) return;
    continuingRef.current = true;
    setContinuing(true);
    setContinueError(false);
    void Promise.resolve()
      .then(action)
      .catch(() => setContinueError(true))
      .finally(() => {
        continuingRef.current = false;
        setContinuing(false);
      });
  };
  const asking = ask.state === "ask" || ask.state === "failed";
  // Why the last save failed, in the pane's own words (useFolderTrustAsk `failedAsk`): a refusal
  // that can never pass reads as one. The host's raw text never shows here.
  const failedReason =
    ask.state === "failed" ? ask.reason : ask.state === "ask" && ask.declined ? t("trust.askedDeclined") : undefined;
  // The repository is offered whole only when the pane can record it (`onTrustRepo`).
  const offersRepo = Boolean(repo && onTrustRepo && !owned);
  // After Not now, Trust repo only where that answer lives (`trust.rs`: the folder's own answer,
  // then its worktree's, then its repository's). Else Trust records the folder, which answers first.
  const retrustsRepo = offersRepo && (subject.viaRepo || subject.atRoot);
  // The receipt's words, which name the folder or repository: cut to the line in a narrow pane, whole
  // on hover.
  const untrustedText = owned
    ? t("trust.untrustedPrivate")
    : (subject.viaRepo || subject.atRoot) && repo
      ? t("trust.notTrustedRepo", { agent, repo })
      : t("trust.notTrusted", { agent, folder: subject.viaFolder ?? folder });
  const receiptText =
    ask.state === "decided" && ask.level === "trusted"
      ? owned
        ? t("trust.trustedPrivate")
        : trustedLabel(t, ask)
      : untrustedText;
  const undo = t("trust.undo");
  const fullPath = offersRepo && ask.repo ? ask.repo.root : ask.cwd;

  // Compact receipt: trusted folder/repo, remote host, or gone folder.
  if (ask.state === "decided" && ask.level === "trusted") {
    return (
      <Surface
        as="div"
        // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
        role="ask"
        className="acpmux-trust-ask"
        data-compact=""
        aria-live="polite"
      >
        <Surface.Header
          icon={<Check size={16} />}
          trailing={
            answers && (
              <Button
                variant="ghost"
                size="sm"
                className="acpmux-trust-ask-action acpmux-trust-ask-undo-compact"
                aria-label={undo}
                onClick={onUndo}
              >
                <Undo size={14} />
                <span>{undo}</span>
              </Button>
            )
          }
        >
          <Tooltip label={receiptText}>
            <span className="acpmux-trust-ask-text">{receiptText}</span>
          </Tooltip>
        </Surface.Header>
      </Surface>
    );
  }

  if (ask.state === "remote" || ask.state === "asked") {
    return (
      <Surface
        as="div"
        // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
        role="ask"
        className="acpmux-trust-ask"
        data-compact=""
        aria-live="polite"
      >
        <Surface.Header icon={<Lock size={16} />}>
          <span className="acpmux-trust-ask-text">{t(ask.state === "asked" ? "trust.asked" : "trust.remote")}</span>
        </Surface.Header>
      </Surface>
    );
  }

  if (ask.state === "failed" && ask.gone && failedReason) {
    // A folder that does not exist can never be trusted: say that, and offer nothing to press.
    return (
      <Surface
        as="div"
        // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
        role="ask"
        tone="danger"
        className="acpmux-trust-ask"
        data-compact=""
        aria-live="polite"
      >
        <Surface.Header icon={<AlertCircle size={16} />}>
          <span className="acpmux-trust-ask-text" role="alert">
            {failedReason}
          </span>
        </Surface.Header>
      </Surface>
    );
  }

  // Declined ("Not now"): header, recessed well of paired recovery options (Read-only here,
  // Continue without folder), then Undo leading and Trust folder/repo trailing.
  if (ask.state === "decided" && ask.level === "untrusted") {
    return (
      <Surface
        as="div"
        // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
        role="ask"
        className="acpmux-trust-ask"
        data-recovery={recovery ? "" : undefined}
        aria-live="polite"
      >
        <Surface.Header icon={<Lock size={16} />}>
          <Tooltip label={untrustedText}>
            <span className="acpmux-trust-ask-text">{untrustedText}</span>
          </Tooltip>
        </Surface.Header>
        {recovery && (
          <Surface.Inset className="acpmux-trust-well">
            {onContinueReadOnly && (
              <Button
                bare
                className="acpmux-trust-option"
                disabled={continuing}
                aria-label={t("trust.continueReadOnlyLabel")}
                aria-describedby={readOnlyDetailId}
                onClick={() => runRecovery(onContinueReadOnly)}
              >
                <span className="acpmux-trust-option-icon" aria-hidden="true">
                  <OpenBook size={14} />
                </span>
                <span className="acpmux-trust-option-body">
                  <span className="acpmux-trust-option-label">{t("trust.continueReadOnlyLabel")}</span>
                  <span id={readOnlyDetailId} className="acpmux-trust-option-detail acpmux-trust-ask-detail">
                    {t("trust.continueReadOnly")}
                  </span>
                </span>
                <span className="acpmux-trust-option-chevron" aria-hidden="true">
                  <ChevronRight size={12} />
                </span>
              </Button>
            )}
            {onContinueWithoutFolder && (
              <Button
                bare
                className="acpmux-trust-option"
                disabled={continuing}
                aria-label={t("trust.continueWithoutFolderLabel")}
                aria-describedby={withoutFolderDetailId}
                onClick={() => runRecovery(onContinueWithoutFolder)}
              >
                <span className="acpmux-trust-option-icon" aria-hidden="true">
                  <ArrowRight size={14} />
                </span>
                <span className="acpmux-trust-option-body">
                  <span className="acpmux-trust-option-label">{t("trust.continueWithoutFolderLabel")}</span>
                  <span id={withoutFolderDetailId} className="acpmux-trust-option-detail acpmux-trust-ask-detail">
                    {t("trust.continueWithoutFolder")}
                  </span>
                </span>
                <span className="acpmux-trust-option-chevron" aria-hidden="true">
                  <ChevronRight size={12} />
                </span>
              </Button>
            )}
          </Surface.Inset>
        )}
        {continueError && (
          <p className="acpmux-trust-ask-detail acpmux-trust-ask-alert" role="alert">
            {t("trust.failed")}
          </p>
        )}
        {answers && (
          <Surface.Actions className="acpmux-trust-ask-actions">
            <Surface.Action
              kind="secondary"
              className="acpmux-trust-ask-action"
              aria-label={undo}
              disabled={continuing}
              onClick={onUndo}
            >
              <Undo size={14} />
              <span>{undo}</span>
            </Surface.Action>
            <Surface.Trailing>
              {retrustsRepo ? (
                <Surface.Action
                  kind="primary"
                  className="acpmux-trust-ask-action acpmux-trust-ask-primary"
                  disabled={continuing}
                  onClick={onTrustRepo}
                >
                  {t("trust.trustRepo")}
                </Surface.Action>
              ) : (
                <Surface.Action
                  kind="primary"
                  className="acpmux-trust-ask-action acpmux-trust-ask-primary"
                  disabled={continuing}
                  onClick={onTrust}
                >
                  {owned ? t("trust.trust") : t("trust.trustFolder")}
                </Surface.Action>
              )}
            </Surface.Trailing>
          </Surface.Actions>
        )}
      </Surface>
    );
  }

  // Open question (or failed save): icon + title, full-width scope explanation, then Not now
  // leading and Only this folder / Trust folder / Trust repo trailing.
  const askTitle =
    ask.state === "failed"
      ? t("trust.failed")
      : owned
        ? t("trust.askPrivate", { agent })
        : offersRepo && repo
          ? t("trust.askRepo", { repo })
          : t("trust.askFolder", { folder });

  return (
    <Surface
      as="div"
      // oxlint-disable-next-line jsx-a11y/aria-role -- the Surface role, not an ARIA role
      role="ask"
      tone={ask.state === "failed" ? "danger" : undefined}
      className="acpmux-trust-ask"
      data-asking={asking ? "" : undefined}
      aria-live="polite"
    >
      <Surface.Header icon={ask.state === "failed" ? <AlertCircle size={16} /> : <Folder size={16} />}>
        {owned ? (
          <span className="acpmux-trust-ask-text">{askTitle}</span>
        ) : (
          <Tooltip label={fullPath}>
            <span className="acpmux-trust-ask-text">{askTitle}</span>
          </Tooltip>
        )}
      </Surface.Header>
      {(!owned || failedReason) && (
        <Surface.Body className="acpmux-trust-ask-body">
          {!owned && (
            <p className="acpmux-trust-ask-detail">
              {offersRepo
                ? subject.atRoot
                  ? t("trust.allowsRepo", { agent })
                  : t("trust.allowsRepoFrom", { agent, folder })
                : t("trust.allowsFolder", { agent })}
            </p>
          )}
          {failedReason && (
            <p className="acpmux-trust-ask-detail acpmux-trust-ask-alert" role="alert">
              {failedReason}
            </p>
          )}
        </Surface.Body>
      )}
      {answers && (
        <Surface.Actions className="acpmux-trust-ask-actions">
          <Surface.Action kind="secondary" className="acpmux-trust-ask-action" onClick={onDistrust}>
            {t("trust.notNow")}
          </Surface.Action>
          <Surface.Trailing>
            {offersRepo ? (
              <>
                {!subject.atRoot && (
                  <Surface.Action kind="secondary" className="acpmux-trust-ask-action" onClick={onTrust}>
                    {t("trust.onlyThisFolder")}
                  </Surface.Action>
                )}
                <Surface.Action
                  kind="primary"
                  className="acpmux-trust-ask-action acpmux-trust-ask-primary"
                  onClick={onTrustRepo}
                >
                  {t("trust.trustRepo")}
                </Surface.Action>
              </>
            ) : (
              <Surface.Action
                kind="primary"
                className="acpmux-trust-ask-action acpmux-trust-ask-primary"
                onClick={onTrust}
              >
                {owned ? t("trust.trust") : t("trust.trustFolder")}
              </Surface.Action>
            )}
          </Surface.Trailing>
        </Surface.Actions>
      )}
    </Surface>
  );
}
