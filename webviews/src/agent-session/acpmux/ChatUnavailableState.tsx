import { useLayoutEffect, useRef } from "react";
import { RESUME_NOTE_DELAY_MS, useAfterDelay, useLinkDownSaid } from "./afterDelay";
import type { ChatUnavailable, OfflineWhy } from "./chatUnavailable";
import { WaitSpinner } from "./conversation/WaitSpinner";
import { relativeTime } from "./conversation/relativeTime";
import { currentLanguage, useT } from "./i18n";
import { shortSession } from "./chatUnavailableStateModel";
import { useAutoRetry } from "./autoRetry";

/// The tab's chat is not here (`missingSession`): centered in place of the transcript, quiet, in the
/// new chat hero's type (EmptyState.tsx), it says which case it is. Deleted: Remove from Sidebar
/// closes the tab. Its machine is not connected: the machine and when it was last seen, while the
/// pane reads the machines and the chat list again on its own (`onReconnect`, on the shared backoff,
/// autoRetry.ts), so the chat opens once it is listed; no Reconnect button, since asking again is no
/// one's decision (Leo, 2026-11-22: "vacuous decisions like that should be just done"). Still
/// connecting (the grace, chatUnavailable.ts): nothing, an empty area where the chat opens once it
/// is listed; never "unavailable" (Leo 2026-10-21: "second pic is weird has "this chat isn't
/// available"") and no spinner or "Reconnecting…" (Leo, 2026-10-29: "STOP SHOWING FUCKING BULLSHIT
/// ON LOAD"). Not listed and never seen here (it may be deleted, or in an acpmux this tab is
/// not routed to): the pane reports that the device could not find it. Every case but loading keeps what MissingChat.tsx
/// offered (Lawrence, 86dec887282): the chat's short session id, so a person knows which chat it was,
/// More than one chat here goes by the id the tab recorded (its name, or a harness's own session id),
/// and none by acpmux's id: "This session no longer exists", never "Reconnecting…" forever.
/// Resume from Transcript, which opens All Chats, where the chat's saved transcript resumes in a new
/// session, and Close Tab (a deleted chat's is Remove from Sidebar).
///
/// `line`: the chat's rows as last read are drawn below (direct.ts `drawMissingTail`), so the same
/// case and actions sit as one line under the header, above the transcript, instead of in its place;
/// still loading draws no line at all.
export function ChatUnavailableState({
  unavailable,
  session,
  machine,
  now = Date.now(),
  onResumeMachine,
  resuming = false,
  resumeLong = false,
  error,
  onRemove,
  onReconnect,
  onResume,
  onClose,
  noteDelayMs = RESUME_NOTE_DELAY_MS,
  offlineDelayMs,
  line = false,
}: {
  unavailable: ChatUnavailable;
  /// The session the tab recorded (`missingSession`); its first 13 characters show under the detail.
  session?: string;
  /// The machine the app says the tab's chat is on (the handshake's `machineName`), for a deleted chat.
  machine?: string;
  now?: number;
  onResumeMachine?(): void;
  resuming?: boolean;
  /// The resume has run past useCloudChatRecovery's RESUME_SLOW_MS: one line says it is taking longer
  /// than usual, and Resume machine is enabled again (Resume from Transcript is the other way out).
  resumeLong?: boolean;
  error?: string;
  onRemove(): void;
  /// Reads the machines and the chat list again; the state asks it on its own while offline.
  onReconnect(): void;
  onResume?(): void;
  /// Close Tab, on every case but deleted (Remove from Sidebar closes that one's tab).
  onClose?(): void;
  /// How long a paused machine, and a resume, stay out of sight (afterDelay.ts); the gallery's
  /// settled variants pass 0.
  noteDelayMs?: number;
  /// How long a machine whose link dropped stays out of sight (afterDelay.ts `LINK_DOWN_SAID_MS`);
  /// a settled variant (`noteDelayMs` 0) shows it at once.
  offlineDelayMs?: number;
  /// Over the chat's last-read rows: a line under the header, not the centered state.
  line?: boolean;
}) {
  const t = useT();
  // A machine that is not connected: read the machines and the chat list again on the shared
  // backoff while this shows (a hidden pane asks nothing, and asks once when it shows again).
  useAutoRetry(unavailable.reason === "offline", onReconnect);
  // A pause is invisible at first, as a resume is (Leo, 2026-11-03: the wait "you mostly perceive as
  // "thinking""): a machine that wakes within RESUME_NOTE_DELAY_MS never shows its card, and one
  // resuming shows its spinner only past it. The spinner's slot is kept from the first frame, so it
  // shifts nothing when it appears.
  const pausedShown = useAfterDelay(unavailable.reason === "paused", noteDelayMs);
  const resumeSlow = useAfterDelay(resuming, noteDelayMs);
  // A machine whose link just dropped: its offline line with Reconnect shows only after
  // LINK_DOWN_SAID_MS, the time acpmux takes to notice a dead link and redial it, so a link back on
  // its own never shows the state (Leo, 2026-11-14: "i also want all our connectivity stuff to shut
  // the fuck up").
  const offlineShown = useLinkDownSaid(
    unavailable.reason === "offline",
    undefined,
    offlineDelayMs ?? (noteDelayMs <= 0 ? 0 : undefined),
  );
  // Still loading, or paused or offline for less than the threshold: nothing shows, in the loading
  // layout, until the chat opens or the wait goes on (then offline or paused, below).
  if (
    unavailable.reason === "connecting" ||
    (unavailable.reason === "paused" && !pausedShown) ||
    (unavailable.reason === "offline" && !offlineShown)
  )
    return line ? null : <ConnectingArea />;
  // A deleted chat names the machine acpmux had it on when the pane knows it, else the tab's machine;
  // one not connected names only the peer acpmux had it on, never this Mac's name (the handshake's
  // for a chat of this Mac); one not found here is not on the tab's machine.
  const named =
    unavailable.reason === "deleted"
      ? (unavailable.machine ?? machine)
      : unavailable.reason === "notFound" || unavailable.reason === "gone" || unavailable.reason === "refused"
        ? machine
        : unavailable.machine;
  let title: string;
  let detail: string | undefined;
  let action: { label: string; run(): void; kind: string } | undefined;
  if (unavailable.reason === "paused") {
    title = t("unavailable.paused.title");
    detail = t("unavailable.paused.detail", { machine: named ?? machine ?? "" });
    if (onResumeMachine)
      action = {
        label: t("unavailable.resumeMachine"),
        run: onResumeMachine,
        kind: "resumeMachine",
      };
  } else if (unavailable.reason === "machineDeleted") {
    title = t("unavailable.machineDeleted.title");
    detail = t("unavailable.machineDeleted.detail", { machine: named ?? machine ?? "" });
  } else if (unavailable.reason === "deleted") {
    title = t("unavailable.deleted.title");
    detail = named ? t("unavailable.deleted.detailOn", { machine: named }) : t("unavailable.deleted.detail");
    action = { label: t("unavailable.remove"), run: onRemove, kind: "remove" };
  } else if (unavailable.reason === "gone") {
    // The tab's id names more than one chat here, and none by its id: no machine coming back
    // opens it, so it never reads as "Reconnecting…" (Leo, 2026-11-05). Resume from Transcript
    // (All Chats, where the person picks the chat they meant) and Close Tab stay.
    title = t("unavailable.gone.title");
    detail = t("unavailable.gone.detail");
  } else if (unavailable.reason === "unreached") {
    // A sender chip named a chat on a machine this Mac's acpmux has no connection to: no Reconnect,
    // since nothing here would reach it.
    title = t("unavailable.unreached.title", { machine: unavailable.machine });
    detail = t("unavailable.unreached.detail", { machine: unavailable.machine });
  } else if (unavailable.reason === "notFound" || unavailable.reason === "refused") {
    // Not listed here and never seen here: it may be deleted, or in an acpmux this tab is not routed
    // to (a Chief home's own), so the pane never says it was deleted.
    title = t("unavailable.refused.title");
    const reason = unavailable.reason === "refused" ? unavailable.refusal : "no_session";
    if (reason === "no_session")
      detail = named ? t("unavailable.notFound.detailOn", { machine: named }) : t("unavailable.notFound.detail");
    else if (reason === "device.revoked") detail = t("unavailable.refused.revoked");
    else if (reason === "device.unauthorized") detail = t("unavailable.refused.unauthorized");
    else detail = t("unavailable.refused.required");
  } else {
    // A machine down past the bound says it is offline, with Reconnect: never a "Reconnecting…" that
    // leaves the person in limbo (Leo, 2026-11-24: "making the user think they're constsntly suspended
    // in a state of connection limbo").
    // A machine down for a reason acpmux named says that reason, not a bare Offline (Leo,
    // 2026-11-28: "surface concrete failure reasons instead of a blank screen"); the words are the
    // status dot's own (composer_status.rs `machine_link_item`), so the two never disagree.
    title = offlineTitle(t, unavailable.why, unavailable.machine);
    detail =
      unavailable.lastSeen !== undefined
        ? t("unavailable.offline.lastSeen", {
            time: relativeTime(unavailable.lastSeen, now, currentLanguage()),
          })
        : t("unavailable.offline.detail");
  }
  // Remove from Sidebar closes a deleted chat's tab; every other case keeps MissingChat's Close Tab.
  const closes = onClose !== undefined && unavailable.reason !== "deleted";
  const actions = (action || onResume || closes) && (
    <div className="acpmux-unavailable-actions">
      {action && (
        <button
          type="button"
          className="acpmux-unavailable-action"
          data-action={action.kind}
          disabled={resuming && !resumeLong}
          onClick={action.run}
        >
          {action.label}
        </button>
      )}
      {onResume && (
        <button type="button" className="acpmux-unavailable-action" data-action="resume" onClick={onResume}>
          {t("link.missing.resume")}
        </button>
      )}
      {closes && (
        <button type="button" className="acpmux-unavailable-action" data-action="close" onClick={onClose}>
          {t("link.missing.close")}
        </button>
      )}
    </div>
  );
  if (line)
    return (
      <div
        className="acpmux-link-missing acpmux-unavailable-line"
        data-unavailable={unavailable.reason}
        data-why={unavailable.reason === "offline" ? unavailable.why : undefined}
        role={unavailable.reason === "offline" || unavailable.reason === "paused" ? "status" : "alert"}
        data-enter="top"
      >
        <p className="acpmux-peer-copy-title">
          {resuming && <WaitSpinner size={12} loading className="acpmux-peer-copy-spinner" />}
          {title}
        </p>
        {error && (
          <p className="acpmux-watch-hint" role="alert">
            {error}
          </p>
        )}
        {detail && <p className="acpmux-watch-hint">{detail}</p>}
        {resumeLong && <p className="acpmux-watch-hint">{t("unavailable.resumeSlow")}</p>}
        {actions}
      </div>
    );
  return (
    <div
      className="acpmux-empty acpmux-unavailable"
      data-unavailable={unavailable.reason}
      data-why={unavailable.reason === "offline" ? unavailable.why : undefined}
      // A paused machine is a calm state, never an alert (a resume is one click or one send away).
      role={unavailable.reason === "offline" || unavailable.reason === "paused" ? "status" : "alert"}
      data-enter="fade"
    >
      {/* No spinner for an offline machine: it says Offline with Reconnect, not limbo. */}
      <svg
        className="acpmux-empty-glyph"
        width={36}
        height={36}
        viewBox="0 0 36 36"
        fill="none"
        stroke="currentColor"
        strokeWidth={1.5}
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
        focusable="false"
      >
        <rect x="4.75" y="6.75" width="26.5" height="22.5" rx="6" />
        {unavailable.reason === "deleted" ||
        unavailable.reason === "notFound" ||
        unavailable.reason === "gone" ||
        unavailable.reason === "unreached" ? (
          <path d="M13.5 18h9" />
        ) : (
          <path d="M11.5 18h1M17.5 18h1M23.5 18h1" />
        )}
      </svg>
      <h2 className="acpmux-empty-title acpmux-unavailable-title">{title}</h2>
      <div className="acpmux-unavailable-copy">
        {unavailable.reason === "paused" ? (
          <span className="acpmux-unavailable-progress" aria-hidden={!resumeSlow}>
            {resumeSlow && (
              <span className="acpmux-unavailable-progress-mark" data-enter="fade">
                <WaitSpinner size={20} loading />
              </span>
            )}
          </span>
        ) : (
          resuming && <WaitSpinner size={20} loading />
        )}
        {error && (
          <p className="acpmux-unavailable-detail" role="alert">
            {error}
          </p>
        )}
        {detail && <p className="acpmux-unavailable-detail">{detail}</p>}
        {resumeLong && <p className="acpmux-unavailable-detail">{t("unavailable.resumeSlow")}</p>}
        {session && (
          <p className="acpmux-unavailable-detail acpmux-unavailable-session">
            {t("unavailable.session", { session: shortSession(session) })}
          </p>
        )}
        {actions}
      </div>
    </div>
  );
}

/// The offline state's title: the concrete reason acpmux named for the machine (`why`), else Offline.
function offlineTitle(t: ReturnType<typeof useT>, why: OfflineWhy | undefined, machine: string | undefined): string {
  if (why === "localNetwork") return t("machineLink.localNetwork");
  if (why === undefined || !machine) return t("machineLink.offline");
  const subject = { subject: machine };
  switch (why) {
    case "authFailed":
      return t("status.machineLink.authFailed", subject);
    case "updateRequired":
      return t("status.machineLink.updateRequired", subject);
    case "credentialUnavailable":
      return t("status.machineLink.offline.credentialUnavailable", subject);
    case "machineStopped":
      return t("status.machineLink.offline.machineStopped", subject);
    case "loginNeeded":
      return t("status.machineLink.offline.loginNeeded", subject);
    case "restartBudgetExceeded":
      return t("status.machineLink.offline.restartBudgetExceeded", subject);
    case "diskFull":
      return t("status.machineLink.offline.diskFull", subject);
  }
}

/// The loading layout's empty area. While it is up it marks the pane (`.acpmux-main[data-connecting]`),
/// which styles.css reads to keep the dock in flow and lay its notices over the stage's foot. An
/// attribute, not `.acpmux-main:has(> .acpmux-stage > [data-unavailable="connecting"])`: once a `:has()`
/// over the pane is matched (every open chat, its dock always there), each node any later render inserts
/// under the pane restyles the whole pane (about 2,300 elements, 25 ms in the god chat's open). The
/// layout effect sets it before paint.
function ConnectingArea() {
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const main = ref.current?.closest<HTMLElement>(".acpmux-main");
    if (!main) return;
    main.dataset.connecting = "";
    return () => {
      delete main.dataset.connecting;
    };
  }, []);
  return <div ref={ref} className="acpmux-empty acpmux-unavailable" data-unavailable="connecting" aria-busy="true" />;
}
