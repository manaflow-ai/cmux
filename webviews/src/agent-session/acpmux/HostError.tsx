import { type ReactNode, useEffect, useId, useState } from "react";
import { Notice } from "../../ui/Notice";
import { Clock } from "../../ui/Typography";
import { type HostRestoring, hostRecoveryLine } from "../../chat/transcript/hostRetry";
import { noteHostLine } from "../../chat/transcript/flickerLog";
import { useNow } from "../../chat/transcript/subagents/subagentGroupModel";
import { useT } from "../../chat/transcript/i18n";
import { waitedText } from "./hostErrorModel";
import { useDotSaysRecovery } from "./composerStatusStore";
import { Icon } from "../../chat/transcript/icons/Icon";
import "../../chat/transcript/conversation/cardFit.css";

/// A chat acpmux would not start (a folder harness without its Enable or Trust): the reason shows above
/// the composer as the shared notice (ui/Notice.tsx) with its own `hint` (null: none) and button
/// (`action`, the label for `onRetry`); without both, no button. A warning that waits for that step,
/// never a plain Retry: asking again gets the same refusal, and the start reruns itself once the step
/// is done (Leo, 2026-11-22).
export function HostError({
  message,
  retrying,
  onRetry,
  hint,
  action,
}: {
  message: string;
  retrying?: boolean;
  onRetry?(): void;
  hint?: string | null;
  action?: string;
}) {
  return (
    <div className="acpmux-host-error">
      <Notice
        kind={action ? "warning" : "error"}
        title={hint ? message : undefined}
        message={hint ?? message}
        actions={
          action && onRetry
            ? [{ id: "action", label: action, onSelect: onRetry, disabled: retrying, primary: true }]
            : []
        }
      />
    </div>
  );
}

/// Why the host could not hand the pane acpmux, once it is a failure (hostRetry.ts `hostErrorShows`).
/// One plain line, never red, one small action, no recovery steps: the pane retries by itself and the
/// prompt stays in the composer (Leo, 2026-10-29: "GOD THESE FUCKING RECOVERY STEPS ARE SO FUCKING RETARDED").
/// acpmux's own words (code, link state, command) are `detail`, shown only in Details (hostLine.ts, Leo
/// 2026-10-30: "that's not the fucking right time to be showing that kind of fucking message"). The action
/// is Restart acpmux when another binary's daemon holds this app's socket (`onRestart`, `restarting`
/// while in flight), else Retry (`retrying` while an attempt is in flight).
///
/// While the pane retries by itself (`selfRetrying`), the line is only "Reconnecting…": no Retry, no
/// Details (Leo, 2026-11-12: "the recovery needs to be a lot better and it shouldn't talk so much bullshit";
/// "try what? no, it should just automatically do stuff"). Only a failure asking again cannot clear keeps
/// its message and action.
/// Records the host line `line` in the flicker ring while on screen: `shown` on mount, `cleared` with its
/// duration on unmount (flickerLog.ts `host-line`). The gallery and tests record nothing.
function useHostLineLog(line: string): void {
  useEffect(() => {
    const shown = Date.now();
    noteHostLine(line, "shown");
    return () => noteHostLine(line, "cleared", Date.now() - shown);
  }, [line]);
}

function HostLineLog({ line }: { line: string }) {
  useHostLineLog(line);
  return null;
}

export function HostUnavailableLine({
  message,
  detail,
  retrying,
  onRetry,
  restarting,
  onRestart,
  selfRetrying = true,
}: {
  message: string;
  detail?: string;
  retrying?: boolean;
  onRetry?(): void;
  restarting?: boolean;
  onRestart?(): void;
  selfRetrying?: boolean;
}) {
  const t = useT();
  const [open, setOpen] = useState(false);
  const detailId = useId();
  // The pane recovers by itself: nothing shows (Leo, 2026-11-24: "all the connecting...
  // indicators ... nah let's not do that. let's just keep optimistically connecting"). Past
  // hostRetry.ts SELF_RETRY_SAID_MS the failure is said with its action.
  if (selfRetrying && !onRestart) return null;
  const restartLabel = t(restarting ? "host.restarting" : "host.restart");
  const retryLabel = t(retrying ? "host.retryQueued" : "host.retry");
  // Its own width decides the layout (cardFit.css): narrow puts buttons under the reason, narrower shows icons.
  return (
    <div className="acpmux-host-line-group cv-fit" role="alert">
      <HostLineLog line="unavailable" />
      <div className="acpmux-host-line cv-fit-row">
        <p
          className="acpmux-host-line-message cv-fit-text selectable"
          // tooltip-allow: a long reason is cut to the line; its whole text is the tooltip
          title={message}
        >
          {message}
        </p>
        <span className="acpmux-host-line-actions cv-fit-actions">
          {onRestart ? (
            // A queued Retry holds Restart acpmux until its handshake settles (#27646).
            <button
              type="button"
              title={restartLabel}
              aria-label={restartLabel}
              onClick={onRestart}
              disabled={restarting || retrying}
            >
              <Icon name="action.restart" size={12} />
              <span className="cv-fit-label">{restartLabel}</span>
            </button>
          ) : (
            onRetry && (
              // retry-prompt-ok: only a failure that asking again cannot clear reaches here, and App.tsx passes
              // `onRetry` only for a chat too large to open or a chat's machine the person brings back. The app's
              // own agent service has no Retry: the pane asks again itself and starts a stopped one
              // (paneSnapshot.ts `startOnAsk`; cmux#60478, a brief forwarded as Leo's, unverified).
              <button type="button" title={retryLabel} aria-label={retryLabel} onClick={onRetry} disabled={retrying}>
                <Icon name="action.retry" size={12} />
                <span className="cv-fit-label">{retryLabel}</span>
              </button>
            )
          )}
          {detail && (
            <button
              type="button"
              className="acpmux-host-line-details"
              aria-expanded={open}
              aria-controls={detailId}
              onClick={() => setOpen((was) => !was)}
            >
              {t("host.details")}
            </button>
          )}
        </span>
      </div>
      {detail && open && (
        <p id={detailId} className="acpmux-host-line-detail selectable">
          {detail}
        </p>
      )}
    </div>
  );
}

/// The pane's link state as a small chip, never a row. Leo, 2026-11-21, on the phone's "reconnecting
/// to..." messages: "these messages should not be pushing up the text... typically for these connection
/// indicstors you can just put a small unobtrusive thing somewhere without needing to block any
/// content ... toast type thing somewhere at top middle or left or right as a symbol or short thing,
/// not a sentence. stop layout shifting"; and "where did I say this is only iOS?": the rule is the
/// desktop's and the web's too. So the chip is drawn out of flow: HostLineSlot is a zero-height box in
/// the dock, and the chip floats over the transcript's last pixels above the composer, so it appears
/// and goes without moving one row (noLayoutShift.ts is the test). It shows only while the
/// connection is down for real, as the transport says (hostRetry.ts `hostRecoveryLine`), never after a clock.
///
/// `variant` is for the gallery: `chip` (shipped) is a dot and one word beside the composer's top edge,
/// `dot` only the dot (its words are the tooltip and the label), `corner` the chip in the pane's top
/// end corner.
export type ConnectionChipVariant = "chip" | "dot" | "corner";

export function ConnectionChip({
  kind,
  words,
  variant = "chip",
}: {
  kind: "reconnecting" | "restoring";
  /// The chip's words; a dot keeps them as label and tooltip.
  words: ReactNode;
  variant?: ConnectionChipVariant;
}) {
  const label = typeof words === "string" ? words : undefined;
  useHostLineLog(kind);
  return (
    <output
      className="acpmux-host-chip"
      data-host-recovering={kind}
      data-chip={variant}
      aria-label={variant === "dot" ? label : undefined}
      // tooltip-allow: the dot's only words
      title={variant === "dot" ? label : undefined}
    >
      <span className="acpmux-host-chip-dot" aria-hidden="true" />
      {variant !== "dot" && <span className="acpmux-host-chip-words">{words}</span>}
    </output>
  );
}

/// The pane's host line slot: a zero-height box above the composer, always in the dock, so its content
/// (chip, Restart acpmux or Retry line) sits over the transcript's end instead of pushing messages up
/// (styles.css `.acpmux-host-slot`).
export function HostLineSlot({ children }: { children?: ReactNode }) {
  return (
    <div className="acpmux-host-slot" data-host-slot>
      {children}
    </div>
  );
}

/// The quiet line while the pane recovers by itself (hostRetry.ts `hostRecoveryLine`): "Restoring
/// sessions… m:ss" while acpmux restores its chats, "Reconnecting…" while a lost connection returns,
/// as an out-of-flow ConnectionChip. No button or card. Otherwise `otherwise`, the host's other line.
export function HostRecoveringLine({
  linkDown,
  restoring,
  failureShown,
  otherwise = null,
  now: fixedNow,
  variant,
}: {
  /// The chip's look, for the gallery; the pane passes none.
  variant?: ConnectionChipVariant;
  /// An attempt to connect failed for real and none connected since (App.tsx `linkDown`).
  linkDown?: boolean;
  restoring?: HostRestoring;
  /// The pane already says a failure (`hostErrorSaid`): "Reconnecting…" leaves the line to it.
  failureShown?: boolean;
  otherwise?: ReactNode;
  /// A fixed clock for the gallery and tests; the pane passes none.
  now?: number;
}) {
  const t = useT();
  // Once mounted, the composer's status dot says this recovery instead (ComposerStatusDot.tsx), so the
  // words never draw over the transcript (Leo, 2026-11-22); the line still yields to `otherwise`.
  const dotSays = useDotSaysRecovery();
  // Only the restore's m:ss needs the clock.
  const ticking = useNow(fixedNow === undefined && !dotSays && linkDown === true && restoring !== undefined);
  const line = hostRecoveryLine({ linkDown, restoring, failureShown, now: fixedNow ?? ticking });
  // A returning connection shows nothing: the composer stays live and a prompt sent meanwhile goes once
  // back (Leo, 2026-11-24: "let's just keep optimistically connecting and reinforcing the connection").
  // Only an acpmux-reported restore keeps its chip, and the status dot says even that once mounted.
  if (!line || dotSays || line.kind !== "restoring") return otherwise;
  return (
    <ConnectionChip
      kind="restoring"
      variant={variant}
      words={<ClockedWords text={t("host.restoringSessions", { time: SLOT })} time={waitedText(line.waitedMs)} />}
    />
  );
}

/// The translation's time slot, filled with the ticking time.
const SLOT = "\u0000";

/// A line's words with its ticking `m:ss` in the shared clock (ui/Typography.tsx `Clock`): tabular
/// figures in a box as wide as the widest time, so a tick never shifts what follows. `text` has `SLOT`
/// where the time goes.
function ClockedWords({ text, time }: { text: string; time: string }) {
  const [before, after = ""] = text.split(SLOT);
  return (
    <>
      {before}
      <Clock text={time} />
      {after}
    </>
  );
}
