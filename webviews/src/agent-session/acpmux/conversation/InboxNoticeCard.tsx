// acpmux's inbox notice (inboxNotice.ts) in the transcript: each thread is another agent's received line, drawn like IncomingMessageCard.tsx (Leo, 2026-10-31: "isn't this rendered pretty terribly? why do we have this like this? why is there so much additional text?").
// Line: newest sender's mark and name (opens its chat), thread label (`#N` or topic), "+N more". Shut, under it: the newest message's whole text, cut between lines past eight with Show more (ClampedText.tsx), so it reads in place, not via `acpmux session inbox --thread` (Leo, 2026-11-09: "if cmux-next could be the bridge between claude desktop and codex desktop, that'd be super cool. we should keep going further into the whole messaging system type situation").
// "+N more", the line or its chevron open the whole thread in the card, oldest first, each under sender and age, newest `THREAD_PAGE` until earlier ones are asked for. Messages: the notice's copy, else read from acpmux (`_acpmux/inbox_thread`, `chat.inbox.thread`) as the line first draws (inboxThreadRead.ts keeps it per page), without marking read. The notice's text for the agent never shows. The `drill` look (inboxThreadLook.ts) opens rows to drill into.
// Two or more threads (mergeInboxNotices) draw as one group: "N messages from M sessions", senders muted, a sibling of the tool rows (their box, the sender's mark as glyph), opening to the threads' lines; versions are inboxNoticeLook.ts's. Open state lasts while the page does (incomingOpened.ts; the row estimator in model.ts reads it). Opens on click, no fade.
import { useContext, useEffect, useId, useLayoutEffect, useState, type ReactNode, useRef } from "react";
import { usePaneLanguage, useT } from "../i18n";
import { intl } from "../../../ui/intl";
import { useMinuteClock } from "../clock";
import { shortAge } from "../sessionList";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { mentionedRepository } from "../../../githubReferences";
import { CardCopy } from "./CardCopy";
import { ClampedText } from "./ClampedText";
import { ExpandRow } from "./ExpandRow";
import { HEADER_TOGGLES_ATTRIBUTE } from "./headerToggle";
import { ChevronLeft } from "./icons";
import { FindReveal, foldFind } from "./chatFind";
import { ReceivedMark, SenderChip } from "./IncomingMessageCard";
import { AgentMessageRow } from "./AgentMessageRow";
import { messagePreview } from "./agentMessageRowModel";
import { MessageGroupHead } from "./MessageGroupHead";
import { groupSender } from "./messageGroupHeadModel";
import { setDigestOpened } from "./incomingOpened";
import { useDisclosure, useDisclosureRun } from "./useDisclosure";
import type { IncomingMessage } from "./incomingMessage";
import {
  inboxCounts,
  inboxThreadKey,
  senderKey,
  type InboxMessage,
  type InboxNotice,
  type InboxThread,
} from "./inboxNotice";
import { foldsThreads, useInboxNoticeLook } from "./inboxNoticeLook";
import { fitsLine, newestWholeKey, readForIds, setThreadRead, THREAD_PAGE, threadRead } from "./inboxThreadRead";
import { useInboxThreadLook } from "./inboxThreadLook";
import { NoticeMark } from "./NoticeMark";
import { noticeRepeatClock } from "./noticeRowModel";
import { useNoticeRowLook } from "./noticeRowLook";
import { Markdown } from "./Markdown";
import { inboxHover } from "./messageGroupHoverModel";
import { withoutRelayEnvelope } from "./relayEnvelope";
import { bareSender } from "./senderIdentity";
import { SentFromLine } from "./SentFromLine";
import { shownOfCut } from "./markdownCut";
import "./InboxNoticeCard.css";
import { signed } from "../../../ui/Typography";

/// Reads a thread's messages, oldest first (App.tsx `readInboxThread`, `chat.inbox.thread`).
export type ReadInboxThread = (threadId: string) => Promise<InboxMessage[]>;

/// The sender a thread's line names: the newest message's.
function newestSender(thread: InboxThread): string {
  return thread.messages?.at(-1)?.from || thread.from.at(-1) || "";
}

/// Key for asking for the newest sender's chat (`senderKey`), when acpmux recorded the sender.
function newestLookup(thread: InboxThread): string | undefined {
  const newest = thread.messages?.at(-1);
  const sender = newest ? newest.sender : thread.sender;
  return sender && senderKey(newestSender(thread), sender);
}

/// A message's sender and age ("lane-a · 5m"). Its own component, so only an opened thread follows the minute clock.
function MessageHead({ from, at }: { from: string; at?: number }) {
  const t = useT();
  const now = useMinuteClock();
  return (
    <div className="cv-inbox__from" data-find-skip="">
      {from}
      {at !== undefined && (
        <>
          {" · "}
          <time dateTime={new Date(at).toISOString()}>{shortAge(at, now, t)}</time>
        </>
      )}
    </div>
  );
}

/// One whole message: head if the thread has several, its Markdown, and where it says it came from.
function ThreadMessage({
  message,
  head,
  thread,
  repository,
  allowBareFallback,
  messageAt,
}: {
  message: InboxMessage;
  head: boolean;
  thread: InboxThread;
  repository?: string;
  allowBareFallback?: boolean;
  messageAt?: number;
}) {
  return (
    <section className="cv-inbox__message">
      {head && message.from && <MessageHead from={message.from} at={message.at} />}
      <Markdown
        githubRepository={repository}
        allowBareFallback={allowBareFallback}
        commits="quiet"
        messageAt={message.at ?? messageAt}
      >
        {message.text}
      </Markdown>
      {message.promptId && thread.sentFrom?.[message.promptId] && (
        <SentFromLine from={thread.sentFrom[message.promptId]!} />
      )}
    </section>
  );
}

/// The `drill` look's opened thread (inboxThreadLook.ts), like the Background tasks panel: back control and thread name over a row per message (sender, age, first line); a row opens its message whole.
function ThreadDrill({
  title,
  messages,
  thread,
  repository,
  allowBareFallback,
  messageAt,
  onClose,
}: {
  title: string;
  messages: InboxMessage[];
  thread: InboxThread;
  repository?: string;
  allowBareFallback?: boolean;
  messageAt?: number;
  onClose(): void;
}) {
  const t = useT();
  const [picked, setPicked] = useState<number>();
  const message = picked === undefined ? undefined : messages[picked];
  const back = message ? () => setPicked(undefined) : onClose;
  return (
    <div className="cv-inbox__drill">
      <div className="cv-inbox__drill-head">
        {/* `aria-expanded` here and on the rows: the transcript holds the line where it is drawn while
            the card changes under it (foldAnchor.ts `FOLD_TOGGLE`). */}
        <button type="button" className="cv-inbox__back" aria-label={t("inbox.back")} aria-expanded onClick={back}>
          <ChevronLeft size={14} />
        </button>
        <span className="cv-inbox__drill-title">{message ? message.from : title}</span>
      </div>
      {message ? (
        <ThreadMessage
          message={message}
          head={false}
          thread={thread}
          repository={repository}
          allowBareFallback={allowBareFallback}
          messageAt={messageAt}
        />
      ) : (
        <ul className="cv-inbox__rows">
          {messages.map((m, index) => (
            <li key={m.promptId ?? index}>
              <button type="button" className="cv-inbox__row" aria-expanded={false} onClick={() => setPicked(index)}>
                <MessageHead from={m.from} at={m.at} />
                <span className="cv-inbox__row-preview">{messagePreview(m.text)}</span>
              </button>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

/// One thread's received line: shut, the newest message under it cut to eight lines with Show more; opened, the whole thread.
function InboxThreadLine({
  rowId,
  thread,
  messageAt,
  onOpen,
  readThread,
  githubRepository,
  actions,
}: {
  rowId: string;
  thread: InboxThread;
  messageAt?: number;
  onOpen(sessionId: string): void;
  readThread?: ReadInboxThread;
  githubRepository?: string;
  actions?: ReactNode;
}) {
  const t = useT();
  const look = useInboxThreadLook();
  const rowLook = useNoticeRowLook();
  // A tool's notice (acpmux's `notice` part): one line with detector, severity and title.
  const notice = rowLook === "off" ? undefined : thread.notice;
  const session = useContext(PromptMarksSession);
  const id = inboxThreadKey(rowId, thread.threadId);
  const { open, set: show } = useDisclosure({ message: id, sessionId: session });
  const { open: whole, set: showWhole } = useDisclosure({
    message: newestWholeKey(id),
    sessionId: session,
  });
  const [shown, setShown] = useState(THREAD_PAGE);
  // The notice's copy, else acpmux's (new messages by id), read once per page (inboxThreadRead.ts). A read belongs to the ids it was for; a later notice (new ids) reads again.
  const own = thread.messages?.length ? thread.messages : undefined;
  const readFor = readForIds(thread.promptIds);
  const [read, setRead] = useState<{ for: string; messages?: InboxMessage[] }>();
  const cached = threadRead(session, id, readFor);
  const fetched =
    read?.for === readFor ? read : cached !== undefined ? { for: readFor, messages: cached ?? undefined } : undefined;
  const messages = own ?? fetched?.messages;
  // A preview-only notice (messages past acpmux's 4 KB, or an older acpmux) reads as it draws, so the newest shows whole unasked (Leo, 2026-11-09, reading a thread through `acpmux session inbox` in a shell). Only rows in view read. A notice holding the newest whole (`newest`, hub/inbox.rs) draws at once and reads the rest on open.
  const wanted = !own && (open || thread.newest === undefined);
  const hasRead = fetched !== undefined;
  useEffect(() => {
    if (!wanted || hasRead || !readThread) return;
    let live = true;
    readThread(thread.threadId).then(
      (all) => {
        if (!live) return;
        const ids = new Set(thread.promptIds);
        const mine = all.filter((m) => m.promptId !== undefined && ids.has(m.promptId));
        // Reader output (native `chat.inbox.thread` passes acpmux records through) is drawn without the broker's label or an older acpmux's name suffix.
        const drawn = (mine.length ? mine : all.slice(-thread.count)).map((m) => {
          const from = bareSender(m.from);
          return {
            ...m,
            from: from.name,
            text: withoutRelayEnvelope(m.text),
            ...(from.declared && m.unverified === undefined && { unverified: true as const }),
          };
        });
        // Nothing read keeps the preview; not asked again until new messages.
        setThreadRead(session, id, readFor, drawn.length > 0 ? drawn : null);
        setRead({ for: readFor, ...(drawn.length > 0 && { messages: drawn }) });
      },
      // Keep the preview: acpmux no longer holds the thread, or the chat is gone. The next draw asks again.
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [wanted, hasRead, readFor, readThread, thread, session, id]);
  const name = notice?.sender ?? newestSender(thread);
  const lookup = notice ? undefined : newestLookup(thread);
  const newest = messages?.at(-1);
  // Thread's session, else the sender record's (older acpmux names it only there), so the name opens its chat.
  // A notice's detector is no chat.
  const senderSession = notice ? undefined : (thread.fromSession ?? newest?.sender?.session ?? thread.sender?.session);
  const senderHarness = thread.fromHarness ?? newest?.harness;
  const senderUnverified = Boolean(thread.unverified || newest?.unverified);
  const sender: IncomingMessage = {
    name,
    ...(lookup && { lookup }),
    text: "",
    raw: "",
    ...(senderSession && { sessionId: senderSession }),
    ...(senderHarness && { harness: senderHarness }),
    ...(senderUnverified && { unverified: true as const }),
  };
  const all = messages?.map((m) => m.text).join("\n\n") ?? thread.newest ?? thread.preview;
  const repository = githubRepository ?? mentionedRepository(all);
  // Find opens the line holding the match (row text is all threads' messages).
  const reveal = useContext(FindReveal);
  const needle = reveal && reveal.rowId === rowId ? reveal.needle : "";
  const holds = Boolean(needle && foldFind(all).includes(needle));
  const openStateRef = useRef({ open, show });
  useLayoutEffect(() => {
    openStateRef.current = { open, show };
  });
  useLayoutEffect(() => {
    const state = openStateRef.current;
    if (!holds || state.open) return;
    state.show(true);
    reveal?.repaint();
  }, [holds, reveal]);
  // Several messages each show sender and time; a lone one is under its sender's line already.
  const heads = (messages?.length ?? 0) > 1;
  // Newest message: read whole, else the notice's preview. acpmux's preview is a cut first line (hub/inbox.rs): never draw a cut span (#39100).
  const wholePreview = thread.preview?.endsWith("…") ? shownOfCut(thread.preview) : thread.preview;
  const newestText = newest?.text ?? thread.newest ?? wholePreview;
  // A notice's line shows its title; the surge topic would repeat it.
  const label = !notice && thread.label && thread.label !== name ? thread.label : undefined;
  const earlier = messages ? Math.max(0, messages.length - shown) : 0;
  // The newest message's origin (`sender_claim`), under it as in an opened one.
  const newestPrompt = newest?.promptId ?? (thread.promptIds.length === 1 ? thread.promptIds[0] : undefined);
  const newestFrom = newestPrompt ? thread.sentFrom?.[newestPrompt] : undefined;
  // A short one-line message known whole reads on the line, keeping the one-line rows' pitch; longer reads in the card under it.
  const known = newest?.text ?? thread.newest;
  // A notice's line is its title alone; its chevron opens the whole text (Leo, 2026-11-25: "how can
  // we improve this?").
  const onLine = !notice && fitsLine(known);
  const preview = notice
    ? notice.title
    : onLine
      ? known.trim()
      : thread.preview || (newest ? messagePreview(newest.text) : "");
  const repeats =
    notice && notice.repeats > 1
      ? t("inbox.noticeRepeats", {
          n: notice.repeats,
          time: noticeRepeatClock(notice.lastAt ?? newest?.at ?? messageAt),
        })
      : undefined;
  const severityMark = notice && <NoticeMark severity={notice.severity} />;
  // The message row (AgentMessageRow.tsx) as a received message: sender's name after its family mark, then label and "+N more". Shut, the card holds the newest message (Leo, 2026-11-07: "why can't I see the full excerpt of its message?"); "+N more", the line or its chevron open the thread.
  return (
    <AgentMessageRow
      direction="received"
      className={notice ? "cv-received cv-inbox__thread cv-inbox__notice" : "cv-received cv-inbox__thread"}
      attributes={{ "data-notice-severity": notice?.severity, "data-notice-look": notice ? rowLook : undefined }}
      // Find counts the thread's messages, never the summary line (IncomingMessageCard.tsx).
      lineAttributes={{ "data-find-skip": "" }}
      icon={notice && rowLook !== "trailing" ? severityMark : <ReceivedMark message={sender} />}
      // Sender named once, first, as every received line reads (cmux#25002, #32711); the family mark shows direction.
      sentence={"\u0000"}
      previewClassName="cv-received__preview"
      name={name}
      nameSlot={
        notice ? (
          <span className="cv-inbox__detector" title={notice.host && t("inbox.noticeHost", { host: notice.host })}>
            {notice.sender}
          </span>
        ) : (
          <SenderChip message={sender} onOpen={onOpen} />
        )
      }
      unverified={sender.unverified === true}
      detail={
        <>
          {/* A thread keyed by its sender (`declared:NAME`) is labeled with that name: said once. */}
          {label && <span className="cv-inbox__label">{label}</span>}
          {notice && rowLook === "trailing" && <span className="cv-inbox__severity">{severityMark}</span>}
          {repeats ? (
            // Repeats of one condition fold; the count opens them, like "+N more".
            <button
              type="button"
              className="cv-inbox__more cv-inbox__repeats"
              aria-expanded={open}
              aria-label={t("inbox.showThread")}
              {...{ [HEADER_TOGGLES_ATTRIBUTE]: "" }}
            >
              {repeats}
            </button>
          ) : null}
          {!repeats && thread.count > 1 && (
            // The line's own toggle takes its click (headerToggle.ts), anchored like the line's.
            <button
              type="button"
              className="cv-inbox__more"
              aria-expanded={open}
              aria-label={t("inbox.showThread")}
              {...{ [HEADER_TOGGLES_ATTRIBUTE]: "" }}
            >
              {signed(t("tools.more", { n: thread.count - 1 }))}
            </button>
          )}
        </>
      }
      preview={preview}
      label={t("message.collapsedLabel", { from: name, preview: preview || t("message.noText") })}
      open={open}
      onToggle={() => show(!open)}
      actions={actions}
      keepsPreviewOpen={onLine}
      peek={
        onLine || notice ? undefined : (
          <>
            <CardCopy text={newestText} />
            <ClampedText
              className="cv-received__text cv-inbox__newest selectable"
              expanded={whole}
              onExpand={showWhole}
              watch={newestText}
            >
              {newestText ? (
                <Markdown
                  githubRepository={repository}
                  allowBareFallback={Boolean(githubRepository)}
                  commits="quiet"
                  messageAt={newest?.at ?? messageAt}
                >
                  {newestText}
                </Markdown>
              ) : null}
            </ClampedText>
            {newestFrom && <SentFromLine from={newestFrom} />}
          </>
        )
      }
      body={
        <>
          <CardCopy text={all} />
          {messages && look === "drill" ? (
            <ThreadDrill
              title={label ?? name}
              messages={messages}
              thread={thread}
              repository={repository}
              allowBareFallback={Boolean(githubRepository)}
              messageAt={messageAt}
              onClose={() => show(false)}
            />
          ) : (
            <div className="cv-received__text selectable">
              {earlier > 0 && (
                <ExpandRow
                  className="cv-inbox__earlier"
                  open={false}
                  label={t("inbox.earlier")}
                  onToggle={() => setShown(shown + THREAD_PAGE)}
                />
              )}
              {messages ? (
                messages
                  .slice(earlier)
                  .map((message, index) => (
                    <ThreadMessage
                      key={message.promptId ?? earlier + index}
                      message={message}
                      head={heads}
                      thread={thread}
                      repository={repository}
                      allowBareFallback={Boolean(githubRepository)}
                      messageAt={messageAt}
                    />
                  ))
              ) : newestText ? (
                <>
                  <Markdown
                    githubRepository={repository}
                    allowBareFallback={Boolean(githubRepository)}
                    commits="quiet"
                    messageAt={messageAt}
                  >
                    {newestText}
                  </Markdown>
                  {thread.promptIds.length === 1 && thread.sentFrom?.[thread.promptIds[0]!] && (
                    <SentFromLine from={thread.sentFrom[thread.promptIds[0]!]!} />
                  )}
                </>
              ) : null}
            </div>
          )}
        </>
      }
    />
  );
}

export function InboxNoticeCard({
  rowId,
  notice,
  messageAt,
  onOpen,
  readThread,
  githubRepository,
  actions,
}: {
  /// The row's id; keeps its lines and group open across remounts.
  rowId: string;
  notice: InboxNotice;
  messageAt?: number;
  /// Opens a sender's chat by its acpmux id.
  onOpen(sessionId: string): void;
  readThread?: ReadInboxThread;
  githubRepository?: string;
  actions?: ReactNode;
}) {
  const t = useT();
  const language = usePaneLanguage();
  const look = useInboxNoticeLook();
  const session = useContext(PromptMarksSession);
  const { open, set: show } = useDisclosure({ message: rowId, sessionId: session });
  const runDisclosure = useDisclosureRun();
  const bodyId = useId();
  const grouped = notice.threads.length > 1 && foldsThreads(look);
  // Find opens the group for a match in a thread; the thread's line opens itself.
  const reveal = useContext(FindReveal);
  const holdsMatch = grouped && Boolean(reveal && reveal.rowId === rowId);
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
  const lines = notice.threads.map((thread) => (
    <InboxThreadLine
      key={thread.threadId}
      rowId={rowId}
      thread={thread}
      messageAt={messageAt}
      onOpen={onOpen}
      readThread={readThread}
      githubRepository={githubRepository}
      actions={actions}
    />
  ));
  if (!grouped) {
    const card = look === "card" && notice.threads.length > 1;
    return <div className={card ? "cv-inbox cv-inbox--card" : "cv-inbox"}>{lines}</div>;
  }
  const { messages, senders } = inboxCounts(notice);
  const count =
    senders.length === 1
      ? t("message.waitingFromOne", { n: messages })
      : t("message.waitingFrom", { n: messages, sessions: senders.length });
  // One sender: its mark, from its newest thread (session and harness); several, even under one name (two sessions or harnesses: cmux#30821), the messages glyph.
  const lead =
    senders.length === 1
      ? groupSender(
          notice.threads.map((thread) => ({
            name: newestSender(thread) || senders[0]!,
            ...(newestLookup(thread) && { lookup: newestLookup(thread) }),
            text: "",
            raw: "",
            ...((thread.fromSession ?? thread.sender?.session) && {
              sessionId: thread.fromSession ?? thread.sender?.session,
            }),
            ...(thread.fromHarness && { harness: thread.fromHarness }),
          })),
        )
      : undefined;
  return (
    <div className="cv-inbox cv-inbox--group" data-look={look} data-open={open || undefined}>
      {/* Find counts the messages' words, not the head's names. */}
      <MessageGroupHead
        sender={lead && { ...lead, name: senders[0]! }}
        count={count}
        senders={intl.ListFormat(language, { type: "conjunction" }).format(senders)}
        open={open}
        bodyId={bodyId}
        onToggle={() => {
          // The head opens the group with every thread open (incomingOpened.ts), as one transition of the transcript's owner (useDisclosure.ts).
          runDisclosure(() =>
            setDigestOpened(
              session,
              rowId,
              notice.threads.map((thread) => inboxThreadKey(rowId, thread.threadId)),
              !open,
            ),
          );
        }}
        className="cv-inbox__head"
        messages={inboxHover(notice.threads)}
      />
      {open && (
        <div id={bodyId} className="cv-inbox__body">
          {lines}
        </div>
      )}
    </div>
  );
}
