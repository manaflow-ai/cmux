// The messages other sessions sent that the agent has not read yet, as one collapsed group at the
// transcript's end (pendingMessages.ts). Closed, it is one tool row (MessageGroupHead.tsx): the
// sender's harness mark (several sessions: the messages glyph), how many messages from how many
// sessions, the senders muted and cut to the line, and the chevron on hover. Opened, its messages sit under it
// grouped by sender: the sender's mark and name (a click opens its chat), then each of its messages
// as its own received line, whole when opened, with its actions. Whether the group is open lasts
// while the page does (incomingOpened.ts), so it survives the virtualized list and new arrivals,
// and the row estimator reads it; Find opens it for a match in one of its messages. It opens at
// once, never fading in.
import { useContext, useId, useLayoutEffect, useMemo, type ReactNode, useRef } from "react";
import { usePaneLanguage, useT } from "../i18n";
import { intl } from "../../../ui/intl";
import type { AcpmuxRow } from "../model";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { FindReveal } from "./chatFind";
import { setDigestOpened } from "./incomingOpened";
import { useDisclosure, useDisclosureRun } from "./useDisclosure";
import { bySender } from "./pendingMessages";
import { SenderName } from "./IncomingMessageCard";
import { MessageGroupHead } from "./MessageGroupHead";
import { groupSender } from "./messageGroupHeadModel";
import { hoverMessages } from "./messageGroupHoverModel";
import { digestMembers } from "./digestMembers";
import "./PendingMessagesCard.css";

export function PendingMessagesCard({
  row,
  onOpen,
  renderMessage,
}: {
  row: AcpmuxRow;
  /// Opens a sender's chat by its acpmux id.
  onOpen(sessionId: string): void;
  /// Draws one of the group's messages as its own row draws it alone.
  renderMessage(message: AcpmuxRow): ReactNode;
}) {
  const t = useT();
  const language = usePaneLanguage();
  const session = useContext(PromptMarksSession);
  // One open-state store (useDisclosure.ts): a click is one transition of the transcript's owner.
  const { open, set: show } = useDisclosure({ message: row.id, sessionId: session });
  const runDisclosure = useDisclosureRun();
  const bodyId = useId();
  const rows = row.pendingMessages?.rows;
  const displayRows = row.pendingMessages?.displayRows ?? rows;
  const flat = row.pendingMessages?.flat === true;
  const senders = useMemo(
    () => (flat ? [{ key: "flat", rows: displayRows ? displayRows.slice() : [] }] : bySender(displayRows ?? [])),
    [displayRows, flat],
  );
  const sources = useMemo(() => bySender(rows ?? []), [rows]);
  const reveal = useContext(FindReveal);
  // Find names the group's row for a match in one of its messages: the group opens, and only the
  // message holding the match (`matchRowId`) is asked as its own row would be, so it opens too.
  const holdsMatch = Boolean(reveal && reveal.rowId === row.id);
  const openStateRef = useRef({ open, show });
  useLayoutEffect(() => {
    openStateRef.current = { open, show };
  });
  useLayoutEffect(() => {
    const state = openStateRef.current;
    if (!holdsMatch || state.open) return;
    state.show(true);
    reveal?.repaint();
  }, [holdsMatch, reveal]);
  if (!rows?.length) return null;
  const n = displayRows?.length ?? rows.length;
  // One message waiting is that message's own line, never a group of one: "1 message from 1 session"
  // over a row naming the same session said it twice (the coordinator, relaying Leo's capture).
  const only = n === 1 ? (displayRows ?? rows)[0] : undefined;
  if (only && only.incoming?.kind === "message")
    return (
      <div className="cv-pending cv-pending--one">
        <div data-row-id={only.id} data-find-member="">
          <FindReveal.Provider
            value={
              holdsMatch && reveal && (reveal.matchRowId === only.id || only.joined?.includes(reveal.matchRowId ?? ""))
                ? { ...reveal, rowId: only.id }
                : undefined
            }
          >
            {renderMessage(only)}
          </FindReveal.Provider>
        </div>
      </div>
    );
  const countSources = flat ? bySender(displayRows ?? []) : sources;
  const names = countSources.map((group) => {
    const first = group.rows[0]!;
    return first.incoming?.kind === "message" ? first.incoming.message.name : "";
  });
  const count =
    countSources.length === 1
      ? t("message.waitingFromOne", { n })
      : t("message.waitingFrom", { n, sessions: countSources.length });
  return (
    <div className="cv-pending" data-open={open || undefined}>
      {/* Find counts the messages' words, not the head's names. */}
      <div className="cv-pending__line" data-find-skip="">
        <MessageGroupHead
          sender={groupSender(
            countSources.map((group) => {
              const first = group.rows.at(-1);
              return first?.incoming?.kind === "message" ? first.incoming.message : undefined;
            }),
          )}
          count={count}
          senders={intl.ListFormat(language, { type: "conjunction" }).format(names)}
          open={open}
          bodyId={bodyId}
          onToggle={() => {
            // The head opens the group with every message in it open (incomingOpened.ts).
            runDisclosure(() => setDigestOpened(session, row.id, digestMembers(displayRows ?? rows), !open));
          }}
          className="cv-pending__toggle"
          iconClassName="cv-pending__icon"
          messages={hoverMessages(
            (displayRows ?? rows).map((member) =>
              member.incoming?.kind === "message" ? member.incoming.message : undefined,
            ),
            (displayRows ?? rows).map((member) => member.inboxThread?.count),
            (displayRows ?? rows).map((member) => member.at),
          )}
        />
      </div>
      {open && (
        <div id={bodyId} className="cv-pending__body">
          {senders.map((group) => {
            const first = group.rows[0]!;
            const message = first.incoming?.kind === "message" ? first.incoming.message : undefined;
            return (
              <section key={group.key} className={!flat && message ? "cv-pending__sender" : undefined}>
                {!flat && message && (
                  <div className="cv-pending__sender-head" data-find-skip="">
                    <SenderName message={message} onOpen={onOpen} />
                    {group.rows.length > 1 && <span className="cv-pending__sender-count">{group.rows.length}</span>}
                  </div>
                )}
                {group.rows.map((member) => (
                  // Each message is its own Find row: its matches are counted in it, and only the one
                  // holding the current match opens.
                  <div key={member.id} data-row-id={member.id} data-find-member="">
                    <FindReveal.Provider
                      value={
                        holdsMatch &&
                        reveal &&
                        (reveal.matchRowId === member.id || member.joined?.includes(reveal.matchRowId ?? ""))
                          ? { ...reveal, rowId: member.id }
                          : undefined
                      }
                    >
                      {renderMessage(member)}
                    </FindReveal.Provider>
                  </div>
                ))}
              </section>
            );
          })}
        </div>
      )}
    </div>
  );
}
