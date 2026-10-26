// Another agent's message to this chat is a compact one-line row among the tool rows: its harness
// mark, sender chip, first-line preview, timestamp and hover actions. The sender chip opens that
// chat (including a peer host), while the line's disclosure opens the complete Markdown message in
// place. Details, Reply, Copy, Retry and Pin stay attached to the original message row, and the
// opened state survives virtualization. A sub-session family's sender names its relation to this
// chat ("Parent · coordinator"). Signatures are removed, repeated PR references are deduped, and
// remote paths keep their machine scope. Runs of three or more received messages are projected into
// one transcript group by agentMessageFolding.ts; opening it restores the same one-line rows.
import {
  useContext,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { useT, type StringKey } from "../i18n";
import type { PromptImage } from "../model";
import { messagePreview, unsigned, type IncomingMessage, type IncomingRelation } from "./incomingMessage";
import { dedupeReferences } from "./messageRefs";
import { PromptEditor, SentImages } from "./UserBubble";
import { MessageTime } from "./MessageActions";
import { FindReveal } from "./chatFind";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { Bot, ChevronRight, TerminalSquare } from "./icons";
import { Markdown } from "./Markdown";
import { AgentMark, agentBrand } from "../../shared/AgentMark";
import { useSenderChat, useSenderPlace } from "../subagents/subsessions";
import { MessageScopeContext, type MessageScope } from "../chips/messageScope";
import { mentionedRepository } from "../../../githubReferences";
import { messageOpened, setMessageOpened } from "./incomingOpened";
import { AgentMessageRow } from "./AgentMessageRow";

/// A family sender's label, its relation before its name ("Parent · coordinator").
const RELATION_LABEL: Record<IncomingRelation, StringKey> = {
  parent: "message.from.parent",
  subsession: "message.from.subsession",
  ancestor: "message.from.ancestor",
  descendant: "message.from.descendant",
};

/// The messages whose reply is open, and the reply drafts, by the same key.
const replying = new Set<string>();
const replyDrafts = new Map<string, string>();

export function IncomingMessageLine({
  id,
  message,
  messageAt,
  images,
  onOpen,
  onReply,
  actions,
  githubRepository,
}: {
  /// The row's id, which keeps the line open across remounts.
  id: string;
  message: IncomingMessage;
  /// The containing transcript row's epoch timestamp, used to date bare UTC times.
  messageAt?: number;
  /// The images the message sent the agent (direct.ts `promptImages`).
  images?: readonly PromptImage[];
  /// Opens the sender's chat by its acpmux id (App.tsx `openSenderChat`, `chat.offer.open` with `sender`).
  onOpen(sessionId: string): void;
  /// Sends a reply to the message's sender; rejects when it was not sent.
  onReply?(message: IncomingMessage, text: string): Promise<void>;
  /// The message's hover row (MessageActions.tsx ReceivedActions), at the line's end.
  actions?: ReactNode;
  /// The repository a bare `#123` in the message names (MessageRow's).
  githubRepository?: string;
}) {
  const t = useT();
  const session = useContext(PromptMarksSession);
  const key = `${session ?? ""}\u0000${id}`;
  // Whether the person opened it lasts while the page does (incomingOpened.ts), and the row
  // estimator reads it.
  const [open, setOpen] = useState(() => messageOpened(session, id));
  const show = (next: boolean) => {
    setMessageOpened(session, id, next);
    setOpen(next);
  };
  const toggleButton = useRef<HTMLButtonElement>(null);
  const rawId = useId();
  // The prompt as the agent got it (cmux's envelope around the message) waits behind Details.
  const [details, setDetails] = useState(false);
  // Find in Chat opens a closed message that holds its match, as a folded thought opens; a match
  // only in the envelope (Find searches the whole prompt) opens Details too.
  const reveal = useContext(FindReveal);
  const needle = reveal && reveal.rowId === id ? reveal.needle : "";
  const inText = Boolean(needle && unsigned(message.text, message.name).toLocaleLowerCase().includes(needle));
  const inRaw = Boolean(needle && !inText && message.raw.toLocaleLowerCase().includes(needle));
  useLayoutEffect(() => {
    if (!inText && !inRaw) return;
    show(true);
    if (inRaw) setDetails(true);
    reveal?.repaint();
    // eslint-disable-next-line react-hooks/exhaustive-deps -- a new match opens, not a new callback
  }, [inText, inRaw, reveal]);
  const raw = message.raw.trim() === message.text ? undefined : message.raw;
  const sender = useSenderChat(message.name, message.sessionId);
  const sessionId = sender.sessionId;
  const place = useSenderPlace(sessionId);
  // The sender's words without a signature that only repeats its name (incomingMessage.ts reads
  // it on every path; a record from before that, or a queued one, may still have it).
  const text = unsigned(message.text, message.name);
  // The machine the sender's files are on, when it is another (a peer's relayed message names none).
  const host = message.remote ? (place?.host ?? "") : place?.host;
  const repository = githubRepository ?? mentionedRepository(text);
  const body = useMemo(() => dedupeReferences(text, repository), [text, repository]);
  const scope = useMemo<MessageScope>(() => (host === undefined ? {} : { host }), [host]);
  // "Open chief-ui (huge-blue)": the chat the chip opens, and the other machine it runs on.
  const openLabel = sender.host
    ? t("subagents.openOnHost", { name: message.name, host: sender.host })
    : t("subagents.open", { name: message.name });
  // A sub-session family's sender says who it is to this chat.
  const from = message.relation ? t(RELATION_LABEL[message.relation], { name: message.name }) : message.name;
  const preview = useMemo(() => messagePreview(body), [body]);
  const label = t("message.collapsedLabel", { from, preview: preview || t("message.noText") });
  // A reply needs a chat to go to and the message's id to answer: acpmux's `agent_message`.
  const replies = onReply !== undefined && message.sessionId !== undefined && message.msgId !== undefined;
  const [reply, setReplyState] = useState<"closed" | "open" | "sent" | "failed">(() =>
    replying.has(key) ? "open" : "closed",
  );
  const setReply = (next: typeof reply) => {
    if (next === "open" || next === "failed") replying.add(key);
    else replying.delete(key);
    setReplyState(next);
  };
  const replyButton = useRef<HTMLButtonElement>(null);
  // The editor takes the focus when the person opens it, not when the row draws again.
  const [focusEditor, setFocusEditor] = useState(false);
  const closeReply = (next: "closed" | "sent") => {
    setReply(next);
    // The editor unmounts with the focus in it: the Reply button takes it back.
    requestAnimationFrame(() => replyButton.current?.focus());
  };
  const editing = reply === "open" || reply === "failed";
  // Reply opens the message too, so the editor sits under what it answers.
  const startReply = () => {
    setFocusEditor(true);
    show(true);
    setReply("open");
  };
  // Closing the message closes its reply too, draft kept; the focus goes to the chevron, so it
  // is not lost with the editor.
  const toggle = () => {
    if (open && editing) {
      setReply("closed");
      requestAnimationFrame(() => toggleButton.current?.focus());
    }
    show(!open);
  };
  const card = (
    <div className="cv-received__body selectable">
      <MessageScopeContext.Provider value={scope}>
        <div className="cv-received__text">
          {text ? (
            <Markdown githubRepository={repository} commits="quiet" thumbnails={host === undefined} messageAt={messageAt}>
              {body}
            </Markdown>
          ) : (
            t("message.noText")
          )}
        </div>
      </MessageScopeContext.Provider>
    </div>
  );
  return (
    <AgentMessageRow
      direction="received"
      className="cv-received"
      icon={agentBrand(sender.harness) ? <AgentMark agent={sender.harness} size={14} /> : <Bot size={16} />}
      sentence="\u0000"
      name={from}
      nameTitle={openLabel}
      onOpenName={sessionId ? () => onOpen(sessionId) : undefined}
      openNameLabel={sessionId ? openLabel : undefined}
      preview={preview || t("message.noText")}
      label={label}
      open={open}
      onToggle={toggle}
      toggleRef={toggleButton}
      meta={messageAt !== undefined ? <MessageTime at={messageAt} className="cv-user__time cv-agentmsg__time" /> : undefined}
      actions={
        <>
          {replies && !editing && (
            <button ref={replyButton} type="button" className="cv-received__reply" onClick={startReply}>
              {t("message.reply")}
            </button>
          )}
          {actions}
        </>
      }
      body={card}
      under={
        <>
          {open && raw !== undefined && (
            <div className="cv-received__details">
              <button
                type="button"
                className="cv-received__more"
                aria-expanded={details}
                aria-controls={details ? rawId : undefined}
                onClick={() => setDetails((value) => !value)}
              >
                {t("message.details")}
                <ChevronRight size={12} strokeWidth={1.4} className={`cv-rotor${details ? " is-open" : ""}`} />
              </button>
              {details && <pre id={rawId} className="cv-tool-output selectable">{raw}</pre>}
            </div>
          )}
          {replies && editing && (
            <div className="cv-message__reply">
              <PromptEditor
                initial={replyDrafts.get(key) ?? ""}
                canSend
                label={t("message.replyTo", { name: message.name })}
                // The editor is opened by the person's click, so it takes focus on mount.
                // oxlint-disable-next-line jsx-a11y/no-autofocus
                autoFocus={focusEditor}
                onChange={(value) => {
                  if (value) replyDrafts.set(key, value);
                  else replyDrafts.delete(key);
                }}
                onCancel={() => {
                  replyDrafts.delete(key);
                  closeReply("closed");
                }}
                onSend={async (value) => {
                  if (!onReply) return;
                  try {
                    await onReply(message, value);
                    replyDrafts.delete(key);
                    closeReply("sent");
                  } catch {
                    setReply("failed");
                  }
                }}
              />
              {reply === "failed" && <output className="cv-message__note is-failed">{t("message.replyFailed")}</output>}
            </div>
          )}
          {reply === "sent" && <output className="cv-message__note cv-received__replied">{t("message.replied")}</output>}
          {images && images.length > 0 && <SentImages images={images} className="cv-message__images" />}
        </>
      }
    />
  );
}

/// A Claude Code task notification in a prompt: its summary, drawn as BackgroundTaskNote draws a
/// background shell's end.
export function IncomingNotice({ text }: { text: string }) {
  return (
    <div className="cv-tools">
      <div className="cv-tool cv-bgtask">
        <span className="cv-tool__icon">
          <TerminalSquare />
        </span>
        <span className="cv-tool__text">{text}</span>
      </div>
    </div>
  );
}
