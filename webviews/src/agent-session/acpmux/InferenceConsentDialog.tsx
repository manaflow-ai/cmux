// The one-time sheet shown when a person picks a model that runs in shared-data mode (the Set up Cloud card's
// "Use included inference", the model picker's included entry, Settings > Cloud): who may keep the data, what is
// sent, what they get for it, and that zero data retention stays there. "Not now" is the default button and changes
// nothing; "Agree and use" records the agreement through the bridge on that press (inferenceConsent.ts).
import { useRef, useState, useEffect } from "react";
import { Dialog, DialogDescription, DialogTitle } from "../../ui/Dialog";
import { DialogButton } from "../../ui/DialogButton";
import { useT } from "./i18n";
import { agreeToSharedData, type ConsentPort, type ConsentView, type InferenceTiers } from "./inferenceConsent";
import "./inferenceConsent.css";

async function runConsentAgree(
  port: ConsentPort,
  view: Extract<ConsentView, { show: true }>,
): Promise<{ ok: true; tiers: InferenceTiers | undefined } | { ok: false }> {
  try {
    return await agreeToSharedData(port, view);
  } catch {
    return { ok: false };
  }
}

export function InferenceConsentDialog({
  view,
  port,
  onClose,
  onAgreed,
  warn = false,
  failed: failedBefore = false,
}: {
  view: Extract<ConsentView, { show: true }>;
  port: ConsentPort;
  /** "Not now", Escape or a press outside: nothing changed. */
  onClose(): void;
  /** The agreement is recorded; the backend's new answer. */
  onAgreed(tiers: InferenceTiers | undefined): void;
  /** Settings' "Zero data retention" switch turned off: the same sheet as a warning, its buttons named for what
   *  each does ("Keep zero data retention", "Turn off and share data"), with the two modes' usage side by side. */
  warn?: boolean;
  /** The agreement made in the app's dialog could not be recorded: the sheet opens saying so. */
  failed?: boolean;
}) {
  const t = useT();
  const notNow = useRef<HTMLButtonElement | null>(null);
  const mounted = useRef(true);
  const pendingRef = useRef(false);
  const attemptRef = useRef(0);
  const [pending, setPending] = useState(false);
  const [failed, setFailed] = useState(failedBefore);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      attemptRef.current += 1;
      pendingRef.current = false;
    };
  }, []);
  const agree = () => {
    if (pendingRef.current || pending || !view.canAgree) return;
    pendingRef.current = true;
    const attempt = ++attemptRef.current;
    // The press's tickets are taken inside this handler, before any await (agreeToSharedData).
    const asked = runConsentAgree(port, view);
    setPending(true);
    setFailed(false);
    void asked.then((result) => {
      if (attemptRef.current === attempt) pendingRef.current = false;
      if (!mounted.current || attemptRef.current !== attempt) return;
      setPending(false);
      if (result.ok) onAgreed(result.tiers);
      else setFailed(true);
    });
  };
  return (
    <Dialog
      open
      alert
      onOpenChange={(open) => {
        if (!open && !pendingRef.current && !pending) onClose();
      }}
      // Base UI resolves a callback after the popup mounts. Passing the ref object itself can
      // leave focus on the dialog in WebKit and in the test DOM, so make the default action
      // explicit while preserving the ref for the button.
      initialFocus={() => notNow.current}
      className="ui-glass ui-glass-floats acpmux-inference-consent"
    >
      <DialogTitle>
        {warn
          ? t("inferenceConsent.warnTitle")
          : view.trialEnded
            ? t("inferenceConsent.trialEndedTitle")
            : view.free
              ? t("inferenceConsent.titleFree", { provider: view.provider })
              : view.multiplier !== null
                ? t("inferenceConsent.titleMore", { times: view.multiplier })
                : t("inferenceConsent.title", { provider: view.provider })}
      </DialogTitle>
      {/* The ask is one short paragraph: who may keep the data, and where it is turned off. The warning from
          Settings' switch keeps the full list, with the two modes' usage side by side. */}
      <DialogDescription>
        {t(view.free ? "inferenceConsent.leadFree" : "inferenceConsent.lead", { provider: view.provider })}
        {!warn && ` ${t("inferenceConsent.revoke")}`}
      </DialogDescription>
      {!warn && view.models.length > 0 && (
        <p data-testid="inference-consent-models">
          {t("inferenceConsent.appliesTo", { models: view.models.join(", ") })}
        </p>
      )}
      {warn && (
        <ul data-testid="inference-consent-points">
          {view.models.length > 0 && <li>{t("inferenceConsent.appliesTo", { models: view.models.join(", ") })}</li>}
          {view.multiplier !== null && (
            <li data-testid="inference-consent-more">
              {view.prompts !== null
                ? t("inferenceConsent.moreWithPrompts", { times: view.multiplier, prompts: view.prompts })
                : t("inferenceConsent.more", { times: view.multiplier })}
            </li>
          )}
          {view.prompts !== null && view.promptsZdr !== null && (
            <li data-testid="inference-consent-quotas">
              {t("inferenceConsent.quotas", { zdr: view.promptsZdr, shared: view.prompts })}
            </li>
          )}
          <li>{t("inferenceConsent.revoke")}</li>
        </ul>
      )}
      {view.team === "ask_admin" && <p data-testid="inference-consent-team">{t("inferenceConsent.teamAsk")}</p>}
      {view.team === "admin_enables" && <p data-testid="inference-consent-team">{t("inferenceConsent.teamAdmin")}</p>}
      {failed && <p role="alert">{t("inferenceConsent.failed")}</p>}
      <div className="acpmux-inference-consent-actions">
        {/* Return presses "Not now": agreeing is never a key's default. */}
        <DialogButton
          dialogKey="return"
          className="ui-button ui-btn"
          data-variant="subtle"
          data-size="md"
          ref={notNow}
          onClick={onClose}
          disabled={pending}
          data-testid="inference-consent-not-now"
        >
          {t(warn ? "inferenceConsent.keepZdr" : "inferenceConsent.notNow")}
        </DialogButton>
        <DialogButton
          dialogKey={null}
          className="ui-button ui-btn"
          data-variant="solid"
          data-size="md"
          onClick={agree}
          disabled={pending || !view.canAgree}
          title={view.canAgree ? undefined : t("inferenceConsent.teamAsk")}
          data-testid="inference-consent-agree"
        >
          {t(warn ? "inferenceConsent.turnOff" : "inferenceConsent.agree")}
        </DialogButton>
      </div>
    </Dialog>
  );
}
