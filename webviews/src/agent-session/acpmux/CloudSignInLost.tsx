import { useState } from "react";
import type { CloudV2SignIn } from "./cloudV2StartRefused";
import { useT } from "./i18n";

/// A Cloud chat whose turn ended because Cloud no longer held the person's model login: what happened, that the
/// message is kept, and Continue, which sends the chat on (the login goes along with it). `said`: the chat's own
/// text ends with those words, so the notice says only what Continue does. A Continue that did not go says so here.
export function CloudSignInLost({
  login,
  said,
  onContinue,
  onDismiss,
}: {
  login: CloudV2SignIn;
  said: boolean;
  /// Undefined where this pane may not send to the chat: words alone.
  onContinue: (() => Promise<void>) | undefined;
  onDismiss(): void;
}) {
  const t = useT();
  const [sending, setSending] = useState<"going" | "failed">();
  const words =
    said && onContinue
      ? t("cloudSignInLost.next")
      : t(login === "codex" ? "cloudSignInLost.key" : "cloudSignInLost.claude");
  const goOn = () => {
    if (!onContinue || sending === "going") return;
    setSending("going");
    onContinue().then(
      () => setSending(undefined),
      () => setSending("failed"),
    );
  };
  return (
    <output className="acpmux-host-error acpmux-harness-notice" data-cloud-sign-in-lost="">
      <div className="acpmux-host-error-card">
        <p className="acpmux-host-error-message" role="alert">
          {words}
        </p>
        {sending === "failed" && (
          <p className="acpmux-host-error-hint" role="alert">
            {t("prompt.notSentAgain")}
          </p>
        )}
        <div className="acpmux-host-error-actions">
          {onContinue && (
            <button type="button" disabled={sending === "going"} onClick={goOn}>
              {t("turn.continue")}
            </button>
          )}
          <button type="button" data-notice-action="dismiss" onClick={onDismiss}>
            {t("sideQuestion.dismiss")}
          </button>
        </div>
      </div>
    </output>
  );
}
