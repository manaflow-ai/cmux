// The browser's sign-in (Leo, 2026-11-30: "prevent the problem from being fixed at the root"): an `/app/`
// tab with no device signs in with the person's email code, then enrolls (browserDevice.ts). Until it
// has, a chat the hub lists opens here, never a "device required" dead end.
import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore, type FormEvent } from "react";
import { Button } from "../../../ui/Button";
import { useT } from "../i18n";
import {
  browserSignInNeeded,
  openBrowserSignIn,
  subscribeBrowserSignIn,
  type BrowserSignInFlow,
  type BrowserSignInReason,
} from "../browserDevice";

export type BrowserSignInStep = "email" | "code";

/** The sign-in card: email, then the emailed code. Pure: the gate below supplies its flow. */
export function BrowserSignIn({
  reason,
  step,
  email,
  code,
  busy,
  error,
  onEmail,
  onCode,
  onSubmit,
  onBack,
}: {
  reason: BrowserSignInReason;
  step: BrowserSignInStep;
  email: string;
  code: string;
  busy: boolean;
  /// The daemon's refusal reason (`signin.unconfigured`, `browser.sign_in.*`) or a link failure.
  error?: string;
  onEmail(value: string): void;
  onCode(value: string): void;
  onSubmit(): void;
  onBack(): void;
}) {
  const t = useT();
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (!busy) onSubmit();
  };
  const signedOut = reason === "device.revoked" || reason === "device.unauthorized";
  return (
    <section className="acpmux-browser-sign-in" aria-labelledby="acpmux-browser-sign-in-title">
      <form className="acpmux-browser-sign-in-card" onSubmit={submit}>
        <h1 id="acpmux-browser-sign-in-title">{t("browserSignIn.title")}</h1>
        <p>
          {step === "code"
            ? t("browserSignIn.codeSent")
            : signedOut
              ? t("browserSignIn.signedOut")
              : t("browserSignIn.body")}
        </p>
        {step === "email" ? (
          <input
            type="email"
            autoComplete="email"
            required
            aria-label={t("browserSignIn.email")}
            placeholder={t("browserSignIn.email")}
            value={email}
            disabled={busy}
            onChange={(event) => onEmail(event.currentTarget.value)}
          />
        ) : (
          <input
            inputMode="numeric"
            autoComplete="one-time-code"
            required
            aria-label={t("browserSignIn.code")}
            placeholder={t("browserSignIn.code")}
            value={code}
            disabled={busy}
            onChange={(event) => onCode(event.currentTarget.value)}
          />
        )}
        {error && (
          <p className="acpmux-browser-sign-in-error" role="alert">
            {error === "signin.unconfigured" ? t("browserSignIn.unconfigured") : t("browserSignIn.failed")}
          </p>
        )}
        <div className="acpmux-browser-sign-in-actions">
          {step === "code" && (
            <Button variant="ghost" disabled={busy} onClick={onBack}>
              {t("browserSignIn.otherEmail")}
            </Button>
          )}
          <Button type="submit" variant="solid" disabled={busy}>
            {step === "email" ? t("browserSignIn.sendCode") : t("browserSignIn.signIn")}
          </Button>
        </div>
      </form>
    </section>
  );
}

/** One sign-in step: busy while it runs, its refusal reason shown if it fails. A plain function, so
 * the React Compiler compiles the gate (it skips a component holding `try`/`finally`). */
async function runSignInStep(
  work: () => Promise<void>,
  isCurrent: () => boolean,
  onSettled: () => void,
  setBusy: (busy: boolean) => void,
  setError: (error: string | undefined) => void,
  onFailure?: () => void,
): Promise<void> {
  setBusy(true);
  setError(undefined);
  try {
    await work();
  } catch (failure) {
    if (!isCurrent()) return;
    onFailure?.();
    const why = (failure as { reason?: unknown } | null)?.reason;
    setError(typeof why === "string" ? why : "signin.failed");
  } finally {
    onSettled();
    if (isCurrent()) setBusy(false);
  }
}

/** Over the pane while this browser must sign in; gone once it has (the pane then connects at once). */
export function BrowserSignInGate() {
  const reason = useSyncExternalStore(subscribeBrowserSignIn, browserSignInNeeded, () => undefined);
  const flow = useRef<BrowserSignInFlow | undefined>(undefined);
  const mounted = useRef(true);
  const submitting = useRef(false);
  const attempt = useRef(0);
  const [step, setStep] = useState<BrowserSignInStep>("email");
  const [email, setEmail] = useState("");
  const [code, setCode] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string>();
  const [prevReason, setPrevReason] = useState(reason);
  if (prevReason !== reason) {
    setPrevReason(reason);
    if (reason === undefined) {
      setBusy(false);
      setStep("email");
      setCode("");
      setError(undefined);
    }
  }
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      submitting.current = false;
      attempt.current += 1;
      flow.current?.close();
      flow.current = undefined;
    };
  }, []);
  useLayoutEffect(() => {
    if (reason !== undefined) return;
    // Signed in: abort any in-flight attempt so the next sign-in (after a sign-out or revocation) starts over cleanly.
    attempt.current += 1;
    submitting.current = false;
    flow.current?.close();
    flow.current = undefined;
  }, [reason]);
  if (reason === undefined) return null;
  const resetAttempt = () => {
    attempt.current += 1;
    submitting.current = false;
    flow.current?.close();
    flow.current = undefined;
    setBusy(false);
    setStep("email");
    setCode("");
  };
  const onSubmit = () => {
    if (submitting.current || busy) return;
    submitting.current = true;
    const id = ++attempt.current;
    const isCurrent = () => mounted.current && attempt.current === id;
    void runSignInStep(
      async () => {
        if (step === "email") {
          flow.current?.close();
          const opened = openBrowserSignIn();
          flow.current = opened;
          await opened.start(email);
          if (!isCurrent()) {
            opened.close();
            if (flow.current === opened) flow.current = undefined;
            return;
          }
          setStep("code");
        } else {
          const current = flow.current ?? openBrowserSignIn();
          flow.current = current;
          await current.complete(code);
          if (isCurrent() && flow.current === current) flow.current = undefined;
        }
      },
      isCurrent,
      () => {
        if (attempt.current === id) submitting.current = false;
      },
      setBusy,
      setError,
      step === "code" ? resetAttempt : undefined,
    );
  };
  return (
    <BrowserSignIn
      reason={reason}
      step={step}
      email={email}
      code={code}
      busy={busy}
      error={error}
      onEmail={setEmail}
      onCode={setCode}
      onSubmit={onSubmit}
      onBack={() => {
        resetAttempt();
        setError(undefined);
      }}
    />
  );
}
