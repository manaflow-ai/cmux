import { loginTerminal } from "./loginTerminal";
import { memo, type ReactNode, useEffect, useLayoutEffect, useRef, useState } from "react";
import { CloudSignIn } from "./conversation/CloudSignIn";
import { ErrorDetails } from "./conversation/ErrorDetails";
import type { CloudSignIn as CloudSignInActions } from "./cloudAgentLogin";
import { WaitSpinner } from "./conversation/WaitSpinner";
import { useT } from "./i18n";
import { useNoticeTurn } from "./noticeSlotModel";
import {
  type HarnessHealth,
  needsLogin,
  skip,
  type UpdateOffer,
  skipped,
  updatedVersion,
} from "./harnessHealthNoticeModel";

type Open = (params: { kind: "terminal"; text: string; cwd?: string; run: true }) => void;
/// The host's calls (`callNative`): `harness.update {id}` -> `{ok, version?, error?}` (it waits for
/// the real updater, which can take minutes) and `harness.restart {}` -> `{restarted, after_turn}`.
type Native = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// Where an update started from this card is (cx-1mbnu), for the card it was started from.
type Progress =
  | { key: string; phase: "updating" }
  | { key: string; phase: "updated"; version: string; restarting?: boolean; restartFailed?: boolean; error?: string }
  | { key: string; phase: "waiting"; version: string }
  | { key: string; phase: "failed"; error: string };

function record(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" ? (value as Record<string, unknown>) : {};
}

const message = (error: unknown) => (error instanceof Error ? error.message.trim() : "");

/// Agent CLI health above the composer, one quiet line in the composer's notice slot: a
/// signed-out agent says so with Log In (an error: it outranks every other line), which runs its
/// login in a terminal tab of the chat's folder (`open`, the host's `tab.open`). An outdated one
/// draws nothing here: it hands `onOffer` its Update, which the model chip offers. Once the person
/// starts it, the host runs it in place (`harness.update`) while the line says so (the lowest
/// tier, so it never covers an error), then Restart Chat (`harness.restart`) to use the new
/// version. An update that needs sudo is left to Settings > Agents, which shows its command.
/// Where this Mac's daemon runs the agent's own login (`signIn`, cloudAgentLogin.ts
/// `localAgentLogin`), Log In is the sign-in card instead: the page beside the chat and the code in
/// the card, no terminal tab (logins done right; Leo, 2026-11-22: "this is simply logins, done
/// righr."). Without it the login runs in the terminal tab as before.
function HarnessHealthNoticeView({
  health,
  harness,
  name,
  cwd,
  open,
  native,
  signIn,
  turnRunning = false,
  onUpdated,
  onOffer,
  onSignInVisible,
}: {
  health: HarnessHealth | undefined;
  /// The chat's agent now; a row for another (fetched before a switch) shows nothing.
  harness: string | undefined;
  name: string;
  cwd?: string;
  open: Open;
  native: Native;
  /// The agent's own login on this Mac, in the card; none: Log In runs the login in a terminal tab.
  signIn?: CloudSignInActions;
  /// Whether the chat's turn is running: a restart the host holds for it happens when it ends.
  turnRunning?: boolean;
  /// The update is in use (or the restart is waiting on the turn): read the agent's health again.
  onUpdated?: () => void;
  /// The update on offer for the model chip, or undefined once there is none (or it started).
  onOffer?: (offer: UpdateOffer | undefined) => void;
  /// The sign-in card actually drawn, after dismissal and NoticeSlot arbitration.
  onSignInVisible?: (visible: boolean) => void;
}) {
  const t = useT();
  const [dismissed, setDismissed] = useState<string>();
  const [progress, setProgress] = useState<Progress>();
  const signedOut = health && needsLogin(health.auth) && health.login ? health.login : undefined;
  const update =
    health &&
    health.outdated &&
    health.version &&
    health.latest &&
    health.update &&
    !health.update.elevated &&
    skipped()[health.id] !== health.latest
      ? health.update.command
      : undefined;
  const kind = signedOut ? "signedOut" : update ? "outdated" : undefined;
  // Not Now holds for what it was said to (a newer version or a sign-out asks again).
  // An update started here holds its card (Restart Chat) even when health, read again, is current.
  const started = progress && health?.id === harness && progress.key.startsWith(`${harness}:outdated:`);
  const key = started ? progress.key : health && kind && `${health.id}:${kind}:${health.latest ?? ""}`;
  const state = started ? progress : undefined;
  const waiting = state?.phase === "waiting";
  // A restart held for the turn happened when it ended: the card is done.
  useLayoutEffect(() => {
    if (!waiting || turnRunning) return;
    setDismissed(key);
    setProgress(undefined);
    onUpdated?.();
  }, [waiting, turnRunning, key, onUpdated]);
  const ours = !!health && health.id === harness;
  // The offer (an outdated CLI nobody started updating) goes to the model chip, never this line.
  const offering = ours && kind === "outdated" && !state && key !== dismissed;
  const offerKey = offering ? key : undefined;
  const actions = useRef<{ start(reply?: Promise<unknown>): void; skip(): void }>({ start: () => {}, skip: () => {} });
  const offerOut = useRef(onOffer);
  useLayoutEffect(() => {
    offerOut.current = onOffer;
  }, [onOffer]);
  const offerId = health?.id;
  const offerVersion = health?.version ?? "";
  const offerLatest = health?.latest ?? "";
  useEffect(() => {
    if (!offerKey || !offerId) {
      offerOut.current?.(undefined);
      return;
    }
    offerOut.current?.({
      harness: offerId,
      agent: name,
      version: offerVersion,
      latest: offerLatest,
      update: () => actions.current.start(),
      updateWith: (reply) => actions.current.start(reply),
      skip: () => actions.current.skip(),
    });
  }, [offerKey, offerId, offerVersion, offerLatest, name]);
  useEffect(() => () => offerOut.current?.(undefined), []);
  const line = ours && !offering && !!(kind || state) && !!key && key !== dismissed;
  const turn = useNoticeTurn("harness-health", kind === "signedOut" ? "error" : "update", line);
  const signInVisible = ours && kind === "signedOut" && !offering && !!key && key !== dismissed && turn.shown;
  useLayoutEffect(() => {
    onSignInVisible?.(signInVisible);
  }, [onSignInVisible, signInVisible]);
  useLayoutEffect(() => () => onSignInVisible?.(false), [onSignInVisible]);
  const activeId = health && health.id === harness ? health.id : undefined;
  const activeKey = activeId && (kind || state) && key && key !== dismissed ? key : undefined;
  // The updater's own words are Details; none is no Details, never a stand-in sentence there.
  const failed = (targetKey: string, error: string) => setProgress({ key: targetKey, phase: "failed", error });
  // `reply`: an update the model menus' Update all already asked of the host, for this agent.
  const startUpdateFor = (targetId: string, targetKey: string, reply?: Promise<unknown>) => {
    setProgress({ key: targetKey, phase: "updating" });
    (reply ?? native("harness.update", { id: targetId })).then(
      (value) => {
        const reply = record(value);
        const version = updatedVersion(reply, offerVersion);
        if (version)
          setProgress({
            key: targetKey,
            phase: "updated",
            version,
          });
        else failed(targetKey, typeof reply.error === "string" ? reply.error.trim() : "");
      },
      (error: unknown) => failed(targetKey, message(error)),
    );
  };
  useLayoutEffect(() => {
    if (!activeId || !activeKey) return;
    actions.current = {
      start: (reply?: Promise<unknown>) => startUpdateFor(activeId, activeKey, reply),
      skip: () => {
        skip(activeId, offerLatest);
        setDismissed(activeKey);
      },
    };
  });
  if (!health || health.id !== harness || !activeKey) return null;
  const id = health.id;
  const run = (text: string) =>
    open(cwd ? { kind: "terminal", text, cwd, run: true } : { kind: "terminal", text, run: true });
  const startUpdate = (reply?: Promise<unknown>) => startUpdateFor(id, activeKey, reply);
  const restart = (version: string) => {
    setProgress({ key: activeKey, phase: "updated", version, restarting: true });
    native("harness.restart", {}).then(
      (value) => {
        const reply = record(value);
        const later = typeof reply.after_turn === "number" ? reply.after_turn : 0;
        if (typeof reply.failed === "number" && reply.failed > 0) {
          const error = typeof reply.error === "string" ? reply.error.trim() : "";
          setProgress({ key: activeKey, phase: "updated", version, error, restartFailed: true });
          return;
        }
        if (later > 0) {
          setProgress({ key: activeKey, phase: "waiting", version });
          return;
        }
        setDismissed(activeKey);
        setProgress(undefined);
        onUpdated?.();
      },
      (error: unknown) =>
        setProgress({ key: activeKey, phase: "updated", version, error: message(error), restartFailed: true }),
    );
  };
  if (offering || !turn.shown) return null;
  const updating = state?.phase === "updating";
  const notNow = (
    <button type="button" data-notice-action="dismiss" disabled={updating} onClick={() => setDismissed(key)}>
      {t("harness.notNow")}
    </button>
  );
  let text: string;
  let buttons: ReactNode;
  // What failed, in the updater's or the host's own words, for Details.
  let detail: string | undefined;
  if (kind === "signedOut") {
    // Names whose sign-in it is and the one fix, as the composer's notice does (sessionAuth.ts).
    text = t(health.auth === "expired" ? "auth.login.expired" : "auth.login.signedOut", { agent: name });
    buttons = signIn ? (
      <CloudSignIn signIn={signIn} rowId={undefined} prompt={undefined} />
    ) : (
      <button type="button" data-notice-action="login" onClick={() => open(loginTerminal(signedOut!, cwd))}>
        {t("auth.fix.signInTo", { name })}
      </button>
    );
  } else if (state?.phase === "updated") {
    text = state.restartFailed
      ? t("harness.restartFailedShort")
      : t("harness.updated", { agent: name, version: state.version });
    detail = state.restartFailed ? state.error || undefined : undefined;
    buttons = (
      <button
        type="button"
        data-notice-action="restart"
        disabled={state.restarting === true}
        onClick={() => restart(state.version)}
      >
        {t("harness.restartChat")}
      </button>
    );
  } else if (state?.phase === "waiting") {
    text = t("harness.restartAfterTurn", { version: state.version });
    buttons = null;
  } else if (state?.phase === "failed") {
    text = t("harness.updateFailedShort", { agent: name });
    detail = state.error || undefined;
    // Update in Terminal runs the same command where its output and any password prompt show.
    const command = health.update?.command;
    buttons = (
      <>
        {command && (
          <button type="button" data-notice-action="terminal" onClick={() => run(command)}>
            {t("harness.updateInTerminal")}
          </button>
        )}
        <button type="button" data-notice-action="retry" onClick={() => startUpdate()}>
          {/* retry-prompt-ok: runs the agent's updater again (an install). */}
          {t("harness.tryAgain")}
        </button>
      </>
    );
  } else {
    // Only an update the person started reaches here (the offer is the chip's).
    text = t("harness.updating", { agent: name });
    buttons = null;
  }
  const busy = state?.phase === "updating" || (state?.phase === "updated" && state.restarting === true);
  return (
    <output
      className="acpmux-host-error acpmux-harness-notice"
      data-harness-notice={kind ?? "outdated"}
      data-harness-phase={state?.phase}
      aria-busy={busy || undefined}
    >
      <div className="acpmux-host-error-card">
        {/* The spinner trails the text, so starting or finishing work never moves the words. */}
        <p className="acpmux-host-error-message">
          {text}
          {busy && <WaitSpinner size={12} className="acpmux-harness-spinner" loading />}
        </p>
        {/* Not Now leads, so Restart Chat or Try Again appearing or going never moves it. */}
        <div className="acpmux-host-error-actions">
          {notNow}
          {buttons}
        </div>
        {detail && <ErrorDetails text={detail} className="acpmux-host-error-details" />}
      </div>
    </output>
  );
}

/// Drawn again only when its props change: the pane renders on every streamed token and hands it
/// stable callbacks (pane/paneHeld.ts), so a token draws none of it.
export const HarnessHealthNotice = memo(HarnessHealthNoticeView);
