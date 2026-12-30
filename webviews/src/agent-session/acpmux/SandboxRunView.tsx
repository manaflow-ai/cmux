import React from "react";
import { useAutoRetry } from "./autoRetry";
import { PromptTyped } from "./conversation/PromptText";
import { WaitSpinner } from "./conversation/WaitSpinner";
import { useT, type Translate } from "./i18n";
import { sandboxFailureKey, sandboxRetryable, type SandboxReceipt, type SandboxRun } from "./sandboxRun";
import "./sandboxRun.css";

/// A Sandboxed send in the chat (hq#3367): the message, then a spinner while the throwaway VM runs
/// it, then its receipt as the chat's result. The reply leads; how it ended, what it cost and
/// whether the VM is gone follow.
export function SandboxRunView({
  run,
  onBack,
  onPersistent,
  onCheckAgain,
  unread = false,
}: {
  run: SandboxRun;
  /// The newest read of the host didn't answer: the card reads again on its own, whatever its state (the
  /// chat view hides the composer's notice while a card shows), and says so only once that has lasted.
  unread?: boolean;
  onBack?(): void;
  /// Sandboxed was picked but can't run now: send as a Persistent chat instead.
  onPersistent?(): void;
  /// The answer was lost (the run may still be going): read the host's send again. A read changes
  /// nothing, so it is never the person's click (Leo, 2026-11-22: "vacuous decisions like that should be
  /// just done"): the card asks again on its own (autoRetry.ts) until a read answers.
  onCheckAgain?(): void;
}) {
  const t = useT();
  // A read that didn't answer, or a failure that may hide a live Run: read the host again on its own.
  const unchecked =
    onCheckAgain !== undefined &&
    (unread || (run.state === "failed" && !sandboxRetryable(run))) &&
    run.state !== "done";
  const { stillTrying } = useAutoRetry(unchecked, () => onCheckAgain?.());
  // Only a read that keeps failing is said, in one quiet line with no button.
  const stillChecking = unread && unchecked && stillTrying;
  // A failure that may hide a live Run says so, whatever the host's own words were.
  const failureKey =
    run.state === "failed"
      ? (sandboxFailureKey(run.code) ?? (sandboxRetryable(run) ? undefined : "sandbox.error.uncertain"))
      : undefined;
  return (
    <div className="acpmux-sandbox-run" data-state={run.state}>
      {onBack && (
        <button type="button" className="acpmux-folder-choice-button acpmux-sandbox-back" onClick={onBack}>
          {t("sandbox.back")}
        </button>
      )}
      <div className="cv-user">
        <div className="ui-glass cv-user__bubble selectable">
          <PromptTyped text={run.task} lead />
        </div>
      </div>
      {run.state === "running" ? (
        <output className="acpmux-sandbox-running">
          <WaitSpinner size={14} loading />
          <span>{t("sandbox.running")}</span>
          {stillChecking && (
            <>
              {" "}
              <span data-still-trying="">{t("sandbox.stillChecking")}</span>
            </>
          )}
        </output>
      ) : run.state === "failed" ? (
        <div className="acpmux-sandbox-receipt" role="alert">
          {t(failureKey ?? "sandbox.error.failed")}
          {stillChecking && (
            <>
              {" "}
              <span data-still-trying="">{t("sandbox.stillChecking")}</span>
            </>
          )}
          {onPersistent && (
            <>
              {" "}
              <button type="button" className="acpmux-folder-choice-button" onClick={onPersistent}>
                {t("sandbox.usePersistent")}
              </button>
            </>
          )}
        </div>
      ) : (
        <SandboxReceiptCard receipt={run.receipt} />
      )}
    </div>
  );
}

function seconds(t: Translate, ms: number | null | undefined): string | undefined {
  return typeof ms === "number" ? t("sandbox.seconds", { value: (ms / 1000).toFixed(1) }) : undefined;
}

/// The receipt card: the reply first, then status and exit, time, cost, artifacts and cleanup.
export function SandboxReceiptCard({ receipt }: { receipt: SandboxReceipt }) {
  const t = useT();
  const succeeded = receipt.status === "succeeded";
  const exit = receipt.timedOut
    ? t("sandbox.timedOut")
    : typeof receipt.exitCode === "number"
      ? t("sandbox.exit", { code: String(receipt.exitCode) })
      : undefined;
  const total = seconds(t, receipt.timings?.totalMs);
  const boot = seconds(t, receipt.timings?.bootMs);
  const usd = receipt.cost?.estimateUsd;
  return (
    <section className="acpmux-sandbox-receipt" aria-label={t("sandbox.receipt")} data-succeeded={String(succeeded)}>
      {receipt.reply && <div className="acpmux-sandbox-reply selectable">{receipt.reply}</div>}
      <dl className="acpmux-sandbox-facts">
        <dt>{t("sandbox.status")}</dt>
        <dd>
          {(() => {
            const statusLabel = t(succeeded ? "sandbox.succeeded" : "sandbox.failed");
            return exit ? (statusLabel ? `${statusLabel} · ${exit}` : exit) : statusLabel;
          })()}
        </dd>
        {total && (
          <>
            <dt>{t("sandbox.time")}</dt>
            <dd>{boot ? t("sandbox.timeWithBoot", { total, boot }) : total}</dd>
          </>
        )}
        <dt>{t("sandbox.cost")}</dt>
        <dd>{typeof usd === "number" ? t("sandbox.costValue", { usd: usd.toFixed(4) }) : t("sandbox.costUnknown")}</dd>
        {receipt.artifacts && receipt.artifacts.length > 0 && (
          <>
            <dt>{t("sandbox.artifacts")}</dt>
            <dd>
              {(() => {
                let out = "";
                for (let i = 0; i < receipt.artifacts!.length; i += 1) {
                  const name = receipt.artifacts![i]!.name ?? "?";
                  out = i === 0 ? name : `${out}, ${name}`;
                }
                return out;
              })()}
            </dd>
          </>
        )}
        <dt>{t("sandbox.vm")}</dt>
        <dd>
          {t(
            receipt.cleanup === "destroyed"
              ? "sandbox.vmDestroyed"
              : receipt.cleanup === "abandoned"
                ? "sandbox.vmAbandoned"
                : "sandbox.vmPending",
          )}
        </dd>
      </dl>
    </section>
  );
}
