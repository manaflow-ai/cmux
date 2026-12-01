import { useRef, useState } from "react";
import { Undo } from "../../chat/transcript/conversation/icons";
import { useT } from "../../chat/transcript/i18n";
import { isAgentHome } from "../../chat/transcript/sessionList";
import type { FolderTrustAsk } from "../../chat/transcript/useFolderTrustAsk";
import { trustSubject, trustedLabel } from "./trustAskModel";
import "../../chat/transcript/conversation/cardFit.css";
/// The folder trust question among the chat's permission asks, above the composer. It says what
/// is trusted (the repository and every worktree of it, or the folder), what trusting allows, and
/// offers Trust repo (the common case, first), Only this folder, and Not now; then the answer with
/// Undo. An untrusted answer keeps a Trust action beside Undo where the pane can answer, so Not now
/// never hides the recovery path. Nothing waits on it (Leo, 2026-10-21: say what is trusted, what it
/// allows, scoped choices).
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
  const failedReason = ask.state === "failed" ? ask.reason : undefined;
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
  const undoButton = (disabled?: boolean) => (
    <button
      type="button"
      className="acpmux-trust-ask-action"
      title={undo}
      aria-label={undo}
      disabled={disabled}
      onClick={onUndo}
    >
      <Undo size={14} />
      <span className="cv-fit-label">{undo}</span>
    </button>
  );
  return (
    // An open question reads as one (full text, the accent's edge, the primary answer first), not
    // as the quiet receipt it becomes once answered: a dim line was easy to miss while the agent
    // waited on it (Leo, 2026-10-21). It is a fit row (cardFit.css) but not a size container: the
    // composer's stack sizes it to its content, which inline-size containment collapsed (the gallery
    // measured it 34px wide). Its words keep 12em and the answers wrap under them when they don't fit.
    <div
      className="acpmux-trust-ask cv-fit-row"
      data-asking={asking || undefined}
      data-recovery={recovery || undefined}
      aria-live="polite"
    >
      {ask.state === "decided" && ask.level === "untrusted" ? (
        <>
          <span
            className={recovery ? "acpmux-trust-ask-body" : "acpmux-trust-ask-text cv-fit-text"}
            // tooltip-allow: the receipt names a folder or repository cut to the line; its whole text is the tooltip
            title={recovery ? undefined : untrustedText}
          >
            <span className="acpmux-trust-ask-text">{untrustedText}</span>
            {answers && onContinueWithoutFolder && (
              <span className="acpmux-trust-ask-detail">{t("trust.continueWithoutFolder")}</span>
            )}
            {/* retry-prompt-ok: "Try again" is the person's own answer (Continue without folder) saved again. */}
            {answers && onContinueReadOnly && (
              <span className="acpmux-trust-ask-detail">{t("trust.continueReadOnly")}</span>
            )}
            {continueError && <span role="alert">{t("trust.failed")}</span>}
          </span>
          <span className="acpmux-trust-ask-actions cv-fit-actions">
            {!answers ? null : retrustsRepo ? (
              <button
                type="button"
                className="acpmux-trust-ask-action acpmux-trust-ask-primary"
                disabled={continuing}
                onClick={onTrustRepo}
              >
                {t("trust.trustRepo")}
              </button>
            ) : (
              <button
                type="button"
                className="acpmux-trust-ask-action acpmux-trust-ask-primary"
                disabled={continuing}
                onClick={onTrust}
              >
                {owned ? t("trust.trust") : t("trust.trustFolder")}
              </button>
            )}
            {answers && (
              <>
                {onContinueWithoutFolder && (
                  <button
                    type="button"
                    className="acpmux-trust-ask-action"
                    disabled={continuing}
                    onClick={() => runRecovery(onContinueWithoutFolder)}
                  >
                    {t("trust.continueWithoutFolderLabel")}
                  </button>
                )}
                {onContinueReadOnly && (
                  <button
                    type="button"
                    className="acpmux-trust-ask-action"
                    disabled={continuing}
                    onClick={() => runRecovery(onContinueReadOnly)}
                  >
                    {t("trust.continueReadOnlyLabel")}
                  </button>
                )}
                {undoButton(continuing)}
              </>
            )}
          </span>
        </>
      ) : ask.state === "decided" ? (
        <>
          <span
            className="acpmux-trust-ask-text cv-fit-text"
            // tooltip-allow: the receipt names a folder or repository cut to the line; its whole text is the tooltip
            title={receiptText}
          >
            {receiptText}
          </span>
          {answers && <span className="acpmux-trust-ask-actions cv-fit-actions">{undoButton()}</span>}
        </>
      ) : ask.state === "remote" ? (
        <span className="acpmux-trust-ask-text">{t("trust.remote")}</span>
      ) : ask.state === "failed" && ask.gone && failedReason ? (
        // A folder that does not exist can never be trusted: say that, and offer nothing to press.
        <span className="acpmux-trust-ask-text" role="alert">
          {failedReason}
        </span>
      ) : owned ? (
        <>
          <span className="acpmux-trust-ask-text">
            {/* retry-prompt-ok: "Try again" is the person's trust answer, a security choice, saved again. */}
            {ask.state === "failed" ? t("trust.failed") : t("trust.askPrivate", { agent })}
          </span>
          {failedReason && (
            <span className="acpmux-trust-ask-detail" role="alert">
              {failedReason}
            </span>
          )}
          {answers && (
            <>
              <button type="button" className="acpmux-trust-ask-action acpmux-trust-ask-primary" onClick={onTrust}>
                {t("trust.trust")}
              </button>
              <button type="button" className="acpmux-trust-ask-action" onClick={onDistrust}>
                {t("trust.notNow")}
              </button>
            </>
          )}
        </>
      ) : (
        <>
          <span className="acpmux-trust-ask-body">
            <span className="acpmux-trust-ask-text">
              {/* retry-prompt-ok: "Try again" is the person's trust answer, a security choice, saved again. */}
              {ask.state === "failed"
                ? t("trust.failed")
                : offersRepo && repo
                  ? t("trust.askRepo", { repo })
                  : t("trust.askFolder", { folder })}
            </span>
            <span className="acpmux-trust-ask-detail">
              {offersRepo
                ? subject.atRoot
                  ? t("trust.allowsRepo", { agent })
                  : t("trust.allowsRepoFrom", { agent, folder })
                : t("trust.allowsFolder", { agent })}
            </span>
            {failedReason && (
              <span className="acpmux-trust-ask-detail" role="alert">
                {failedReason}
              </span>
            )}
          </span>
          {answers && (
            <span className="acpmux-trust-ask-actions cv-fit-actions">
              {offersRepo ? (
                <>
                  <button
                    type="button"
                    className="acpmux-trust-ask-action acpmux-trust-ask-primary"
                    onClick={onTrustRepo}
                  >
                    {t("trust.trustRepo")}
                  </button>
                  {!subject.atRoot && (
                    <button type="button" className="acpmux-trust-ask-action" onClick={onTrust}>
                      {t("trust.onlyThisFolder")}
                    </button>
                  )}
                </>
              ) : (
                <button type="button" className="acpmux-trust-ask-action acpmux-trust-ask-primary" onClick={onTrust}>
                  {t("trust.trustFolder")}
                </button>
              )}
              <button type="button" className="acpmux-trust-ask-action" onClick={onDistrust}>
                {t("trust.notNow")}
              </button>
            </span>
          )}
        </>
      )}
    </div>
  );
}
