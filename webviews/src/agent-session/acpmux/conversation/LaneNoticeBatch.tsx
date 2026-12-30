import { useContext, useId, useLayoutEffect, type ReactNode, useRef } from "react";
import type { AcpmuxRow } from "../model";
import { useT } from "../i18n";
import { TranscriptActivityRow } from "./TranscriptActivityRow";
import { MessageGroupHead } from "./MessageGroupHead";
import { groupSender } from "./messageGroupHeadModel";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { FindReveal } from "./chatFind";
import { useDisclosure } from "./useDisclosure";
import { messageRunSummary } from "./messageRuns";
import { NoticeMark } from "./NoticeMark";
import { useFold } from "./fold";
import { foldPlays } from "./transcriptView";
import { hoverMessages, shortSender } from "./messageGroupHoverModel";
import { senderName } from "./senderIdentity";
import "./LaneNoticeBatch.css";
import { foldSeverity } from "./laneNoticeBatchModel";

const ROW_ICON = rowIconSize(12);

/// A received message waits for the agent (in the waiting group, PendingMessagesCard.tsx).
const isWaiting = (row: AcpmuxRow) => row.kind === "queuedMessage" || row.steer === "waiting";

/// A sender's short name for the row's hover: its name after the last `/` ("gcp-agent-lane-1/ux-owner"
/// reads "ux-owner").
const senderShortName = (name: string) => shortSender(name);

function joinAria(first: string, second: string | undefined): string {
  if (first && second) return `${first}. ${second}`;
  return first || second || "";
}

/// Reports that arrived together keep their own message controls behind one disclosure.
export function LaneNoticeBatch({ row, renderMessage }: { row: AcpmuxRow; renderMessage(row: AcpmuxRow): ReactNode }) {
  const t = useT();
  const session = useContext(PromptMarksSession);
  const { open, set: show } = useDisclosure({ message: row.id, sessionId: session });
  const bodyId = useId();
  // The messages open and close with the transcript's fold (fold.ts), as a tool group's steps do; at
  // the very bottom the text above glides up with it (App.tsx `beginBottomStackFold`). Leo,
  // 2026-11-04: "how come there aren't animatiosn for expanding/collapsing tool calls anymore???"
  const { present: foldPresent, ref: foldRef } = useFold(open, foldPlays);
  const reveal = useContext(FindReveal);
  const match = reveal && (reveal.rowId === row.id || row.joined?.includes(reveal.matchRowId ?? reveal.rowId));
  const openStateRef = useRef({ open, show });
  useLayoutEffect(() => {
    openStateRef.current = { open, show };
  });
  useLayoutEffect(() => {
    const state = openStateRef.current;
    if (!match || state.open) return;
    state.show(true);
    reveal?.repaint();
  }, [match, reveal]);
  const batch = row.laneNoticeBatch;
  if (!batch) return null;
  let verdicts = "";
  let verdictTotal = 0;
  for (const verdict in batch.verdicts) {
    if (!Object.hasOwn(batch.verdicts, verdict)) continue;
    const count = batch.verdicts[verdict as keyof typeof batch.verdicts];
    verdictTotal += count ?? 0;
    const part = `${count} ${verdict}`;
    verdicts = verdicts ? `${verdicts}, ${part}` : part;
  }
  const seenNames = new Set<string>();
  let names = "";
  for (let i = 0; i < batch.threads.length; i += 1) {
    const name = senderName(batch.threads[i]!.sender);
    if (name && !seenNames.has(name)) {
      seenNames.add(name);
      names = names ? `${names}, ${name}` : name;
    }
  }
  // Delivered messages read "Received N messages", N the messages, with no session names at rest:
  // the senders' short names are its hover (Leo, 2026-11-02: "can't we simply just display most of
  // these as recieved x messages and all of them get revealed then we can expand the messages").
  const received = batch.kind === "inbox" && !batch.rows.some(isWaiting);
  // Tools' notices alone read "Received N notices"; mixed with messages, they count as messages.
  const folded = foldSeverity(batch.rows);
  // A report batch whose every report gave a verdict is a batch of reviews.
  const reviews = batch.kind === "report" && verdictTotal === batch.rows.length;
  const count =
    received && folded.allNotices
      ? batch.rows.length === 1
        ? t("notice.received.one")
        : t("notice.received.other", { n: batch.rows.length })
      : received
        ? messageRunSummary(t, { sent: 0, received: batch.rows.length, work: [], failed: 0, running: false, rows: [] })
        : batch.kind === "report"
          ? t(reviews ? "message.reviewsEnded" : "message.reportsEnded", { n: batch.rows.length })
          : t("message.inboxThreads", { n: batch.threads.length || batch.rows.length });
  const detail = batch.kind === "report" ? verdicts : names && t("message.inboxFrom", { names });
  let shortNames = "";
  if (received) {
    const seenShort = new Set<string>();
    for (let i = 0; i < batch.threads.length; i += 1) {
      const shortName = senderShortName(batch.threads[i]!.sender);
      if (shortName && !seenShort.has(shortName)) {
        seenShort.add(shortName);
        shortNames = shortNames ? `${shortNames}, ${shortName}` : shortName;
      }
    }
  }
  let inboxHead: ReactNode = null;
  if (batch.kind === "inbox") {
    const inboxMessages: (Extract<AcpmuxRow["incoming"], { kind: "message" }>["message"] | undefined)[] = [];
    const inboxCounts: (number | undefined)[] = [];
    const inboxAts: (number | undefined)[] = [];
    for (let i = 0; i < batch.rows.length; i += 1) {
      const member = batch.rows[i]!;
      inboxMessages.push(member.incoming?.kind === "message" ? member.incoming.message : undefined);
      inboxCounts.push(member.inboxThread?.count);
      inboxAts.push(member.at);
    }
    // Delivered messages from other sessions: a sibling of the tool rows (MessageGroupHead.tsx).
    inboxHead = (
      <MessageGroupHead
        sender={groupSender(inboxMessages)}
        count={count}
        senders={received ? undefined : names}
        hint={received ? shortNames : undefined}
        open={open}
        bodyId={bodyId}
        onToggle={() => show(!open)}
        className="cv-lane-batch__toggle"
        ariaLabel={joinAria(count, received ? shortNames : detail)}
        mark={folded.severity && <NoticeMark severity={folded.severity} />}
        // Its hover lists the messages, newest first, not a wall of names (MessageGroupHover.tsx).
        // A delivery that held only its thread's preview stands for the thread's whole count.
        messages={hoverMessages(inboxMessages, inboxCounts, inboxAts)}
      />
    );
  }
  return (
    <div className="cv-lane-batch" data-kind={batch.kind} data-open={open || undefined}>
      {inboxHead ?? (
        // Reports and reviews: their kind's glyph in the icon column, and the one trailing chevron
        // (cmux#28749 drew a disclosure chevron there too, two chevrons on one line).
        <TranscriptActivityRow
          icon={<Icon name={reviews ? "action.review" : "agent.chat"} size={ROW_ICON} row />}
          before={count}
          after={batch.kind === "report" && detail ? ` · ${detail}` : undefined}
          className="cv-lane-batch__toggle"
          ariaLabel={joinAria(count, detail)}
          expanded={open}
          attributes={{
            "aria-expanded": String(open),
            "aria-controls": open ? bodyId : undefined,
            "data-find-skip": "",
          }}
          onClick={() => show(!open)}
        />
      )}
      {foldPresent && (
        <div
          ref={foldRef}
          className="cv-fold cv-lane-batch__body"
          id={bodyId}
          aria-hidden={open ? undefined : true}
          inert={open ? undefined : true}
        >
          {batch.rows.map((member) => (
            <div key={member.id} data-row-id={member.id} data-find-member="">
              <FindReveal.Provider
                value={
                  match && (reveal?.matchRowId ?? reveal?.rowId) === member.id
                    ? { ...reveal!, rowId: member.id }
                    : undefined
                }
              >
                {renderMessage(member)}
              </FindReveal.Provider>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
