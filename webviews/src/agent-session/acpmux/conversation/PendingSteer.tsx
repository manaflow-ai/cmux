import { useContext, useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore, type ReactNode } from "react";

import { useT } from "../i18n";
import type { AcpmuxRow, QueueEdit } from "../model";
import { Close } from "./icons";
import { Tooltip } from "../../../ui/Tooltip";
import { MessageCopy, MessageFooterRow } from "./MessageActions";
import { ROW_ICON } from "./messageActionsModel";
import { TurnActionsContext, type QueuedActions, type TakeBack } from "./turnActions";
import { resendsItself, usePendingShown } from "./promptDeliveryModel";
import {
  NewestSteerContext,
  SteerChatContext,
  sentNowState,
  sentNowListeners,
  publishSentNow,
  sendPromptNow,
} from "./pendingSteerModel";
/// A prompt's one pending look, from the moment it is on its way until acpmux took it and the agent
/// read it: copy, Retry, Fork and the X on hover, and Send now, as a steer queued behind the
/// running turn has drawn them since #22834 (Leo, 2026-11-24: "why is THIS one find and good? ...
/// this one is good. why were ther e2 of them"). Before, a prompt acpmux had not answered yet said
/// "(clock) Sending" in its footer instead (#41513), a second look for the same waiting message.
/// Now one row serves three states:
/// - queued (acpmux holds it for the running turn's step, `row.steer === "waiting"`): X takes it
///   back into the composer and Send now sends it into the step now, as before;
/// - on its way (sent, not answered yet, past its first second, so a fast send shows nothing): it
///   cannot be stopped or hurried, so X and Send now are drawn disabled, the row the same size;
/// - going again by itself (it did not get there for a reason that passes: no answer in time, the
///   link down; sendFailure.ts `sendRetriesItself`): Send now tries again at once, and X takes it
///   back into the composer, as a queued prompt's X does.
export function PendingSteer({
  row,
  send,
  queued,
  children,
}: {
  row: AcpmuxRow;
  send: (promptId: string, edit: QueueEdit) => Promise<boolean>;
  queued?: QueuedActions;
  children?: ReactNode;
}) {
  const t = useT();
  const { unsteer, canStepNow } = useContext(TurnActionsContext);
  const newest = useContext(NewestSteerContext);
  const chat = useContext(SteerChatContext);
  const waiting = row.steer === "waiting";
  const promptId = row.steerPromptId;
  const scopeKey = `${chat}\0${row.id}\0${promptId ?? ""}`;
  const [sendingFor, setSendingFor] = useState<string | undefined>(undefined);
  const [keptFor, setKeptFor] = useState<string | undefined>(undefined);
  const sending = sendingFor === scopeKey;
  const kept = keptFor === scopeKey;
  const mounted = useRef(true);
  const activeScope = useRef(scopeKey);
  const inFlightFor = useRef<string | undefined>(undefined);
  const attempt = useRef(0);
  useLayoutEffect(() => {
    activeScope.current = scopeKey;
  }, [scopeKey]);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  const sent = useSentNow();
  // On its way or going again by itself, past its first second (PromptDelivery.tsx). A steer or a
  // prompt queued behind the turn has its own terms (queued above, or gone once sent now: Leo,
  // 2026-10-24: "after i clicked send now and it worked it should just disappear").
  const onItsWay = usePendingShown(row.delivery, row.steer !== undefined || row.delivery?.queued === true);
  const retrying = row.failed === true && resendsItself(row.delivery);
  // Sent now from any of its controls: this row's Send now, or the composer queue's or a queued
  // card's, which turn a queued prompt into a steer under the same promptId. Read from the store by
  // promptId, never this row's own state: row ids repeat across chats, so React keeps this row when
  // the page switches chats in place (cmux#32846).
  const ownSent = Boolean(promptId && sent.ids.has(promptId));
  // The newest steer's Send now covers the earlier ones: the agent reads them with it. Before paint,
  // so an earlier steer never shows its X for a frame after the newest's Send now worked.
  const isNewest = newest === row.id;
  useLayoutEffect(() => {
    if (waiting && ownSent && isNewest) coverUntil(chat, row.at);
  }, [waiting, ownSent, isNewest, chat, row.at]);
  const covered = newest !== undefined && !isNewest && row.at <= (sent.coveredAt.get(chat) ?? Number.NEGATIVE_INFINITY);
  // The transcript virtualizes rows: a remount must not offer an accepted send again.
  const queuedNow = waiting && !ownSent && !covered;
  const sendingNow = Boolean(promptId && sent.sending.has(promptId));
  // Harnesses without Claude Code's steer controls (`backgroundsWork === false`: Antigravity,
  // Codex, OpenCode) cannot withdraw a steer or interrupt the current step via `_acpmux/step_now`.
  // Draw the normal sent-message footer instead of a no-op Send now with no Edit/Delete controls,
  // while still showing "Sending…" if a queue-to-steer handoff is in flight.
  const hasSteerControls = Boolean(unsteer) || canStepNow !== false;
  if (queuedNow && !sendingNow && !hasSteerControls) return children ?? null;
  if (!queuedNow && !onItsWay) return children ?? null;
  if (queuedNow && !promptId) return null;
  const busy = sending || sendingNow;
  const offersSendNow = !queuedNow || newest === undefined || newest === row.id;
  const act = (name: string) => window.cmuxAcpmuxActions?.[name]?.({ rowId: row.id, rowIds: [row.id] });
  // What X and Send now do in the row's state; undefined: drawn, disabled (nothing to do yet).
  const takeBack = queuedNow
    ? promptId && unsteer
      ? () => unsteer(row).catch((): TakeBack => "failed")
      : undefined
    : retrying
      ? () => Promise.resolve(act("chat.editFailedPrompt")).then((): TakeBack => "back")
      : undefined;
  const sendNow = queuedNow
    ? promptId
      ? () => send(promptId, { op: "send_now" }).catch(() => false)
      : undefined
    : retrying
      ? () =>
          Promise.resolve(act("chat.retryPrompt"))
            .then(() => false)
            .catch(() => false)
      : undefined;
  return (
    <PendingActionsRow
      copyText={row.text?.trim() ? row.text : undefined}
      hoverActions={
        <>
          {queued?.retry}
          {queued?.fork}
          {(!queuedNow || (promptId && unsteer)) && (
            <button
              type="button"
              className="cv-user__take-back cv-iconbtn cv-iconbtn--compact"
              aria-label={t("composer.queueEditMessage")}
              title={t("composer.queueEditMessage")}
              disabled={busy || !takeBack}
              onClick={() => {
                if (!takeBack || inFlightFor.current === scopeKey) return;
                const target = scopeKey;
                const id = ++attempt.current;
                inFlightFor.current = target;
                setSendingFor(target);
                let reply: Promise<TakeBack>;
                try {
                  reply = Promise.resolve(takeBack());
                } catch (error) {
                  reply = Promise.reject(error);
                }
                void reply
                  .then(
                    (result) => {
                      if (!mounted.current || activeScope.current !== target || attempt.current !== id) return;
                      setKeptFor(result === "refused" ? target : undefined);
                    },
                    () => undefined,
                  )
                  .finally(() => {
                    if (inFlightFor.current === target && attempt.current === id) inFlightFor.current = undefined;
                    if (!mounted.current || attempt.current !== id) return;
                    setSendingFor((now) => (now === target ? undefined : now));
                  });
              }}
            >
              <Close size={ROW_ICON} />
            </button>
          )}
        </>
      }
      note={
        kept && (
          <span
            className="cv-user__kept"
            // tooltip-allow: in a narrow pane the note is cut to the row so Send now stays clear of it
            title={t("message.readAfterStep")}
          >
            {t("message.readAfterStep")}
          </span>
        )
      }
      action={
        offersSendNow && (
          // tooltip-allow: the explanation distinguishes stopping a step from ending the turn.
          <Tooltip className="ui-card" label={t("steer.sendNow")} detail={t("steer.sendNowHelp")} side="top">
            <button
              type="button"
              className="cv-user__send-now"
              disabled={busy || !sendNow}
              aria-busy={sendingNow || undefined}
              data-pending-state={queuedNow && !sendingNow ? "queued" : retrying ? "retrying" : "sending"}
              onClick={() => {
                if (!sendNow) return;
                if (queuedNow && promptId) {
                  void sendPromptNow(promptId, sendNow);
                  return;
                }
                if (inFlightFor.current === scopeKey) return;
                const target = scopeKey;
                const id = ++attempt.current;
                inFlightFor.current = target;
                setSendingFor(target);
                let reply: Promise<boolean>;
                try {
                  reply = Promise.resolve(sendNow());
                } catch (error) {
                  reply = Promise.reject(error);
                }
                void reply
                  .catch(() => false)
                  .finally(() => {
                    if (inFlightFor.current === target && attempt.current === id) inFlightFor.current = undefined;
                    if (!mounted.current || attempt.current !== id) return;
                    setSendingFor((now) => (now === target ? undefined : now));
                  });
              }}
            >
              {sendingNow ? t("steerQueue.state.sending") : t("steer.sendNow")}
            </button>
          </Tooltip>
        )
      }
    />
  );
}

/// Shared pending-prompt action row used by both waiting steers (`PendingSteer`) and transcript-rendered
/// queued prompts (`ComposerQueue`) so bubble-edge alignment, hover reveal, copy button and pending-state
/// markings follow one UI path.
export function PendingActionsRow({
  copyText,
  hoverActions,
  note,
  action,
}: {
  copyText?: string;
  hoverActions?: ReactNode;
  note?: ReactNode;
  action?: ReactNode;
}) {
  return (
    <div className="cv-user__pending" ref={markSteerPending}>
      <MessageFooterRow>
        {/* Copy, Retry, Fork and take-back/edit controls show on hover, in the sent row's order;
            Send now / Stop & send stays at the bubble's right edge (Leo, 2026-11-03). */}
        <span className="cv-user__queued-hover">
          {copyText && <MessageCopy text={copyText} />}
          {hoverActions}
        </span>
        {note}
        {action}
      </MessageFooterRow>
    </div>
  );
}

const steerMarks = new WeakMap<Element, number>();
/// While a waiting steer's controls are drawn, their prompt (`.cv-user`) carries `data-steer-pending`,
/// counted, set as the controls mount (before paint) and cleared as they unmount: conversation.css
/// lays the prompt's action row from it where it asked `.cv-user:has(.cv-user__pending)`, a rule
/// Chromium answered by restyling every prompt's row in the pane on each insert under it.
export function markSteerPending(controls: HTMLDivElement | null): (() => void) | undefined {
  const prompt = controls?.closest(".cv-user");
  if (!prompt) return;
  const count = steerMarks.get(prompt) ?? 0;
  steerMarks.set(prompt, count + 1);
  if (count === 0) prompt.setAttribute("data-steer-pending", "");
  return () => {
    const left = (steerMarks.get(prompt) ?? 1) - 1;
    if (left > 0) return void steerMarks.set(prompt, left);
    steerMarks.delete(prompt);
    prompt.removeAttribute("data-steer-pending");
  };
}

export function useSentNow(): typeof sentNowState {
  return useSyncExternalStore(subscribeSentNow, readSentNow, readSentNow);
}

function subscribeSentNow(listener: () => void): () => void {
  sentNowListeners.add(listener);
  return () => sentNowListeners.delete(listener);
}
const readSentNow = () => sentNowState;
function coverUntil(chat: string, at: number): void {
  if (at > (sentNowState.coveredAt.get(chat) ?? Number.NEGATIVE_INFINITY))
    publishSentNow({ ...sentNowState, coveredAt: new Map(sentNowState.coveredAt).set(chat, at) });
}
