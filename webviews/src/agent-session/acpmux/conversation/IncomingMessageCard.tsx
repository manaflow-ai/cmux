// Another agent's message to this chat (incomingMessage.ts): one quiet disclosure line among the tool rows, never the person's bubble and never a card cut short (Leo, 2026-10-29: "why did you guys ellipsis everything with no way to expand what
// WAS SAID TO SEE" ... "LEARN FROM CLAUDE CODE").
// The line is the shared DisclosureRow (subagents/DisclosureRow.tsx): sender's harness mark (small bot if none), sender's name, first line muted (messagePreview), chevron. A sub-session family's sender reads with its relation: "Parent · coordinator". A sender on another machine adds that machine, muted ("review-lane · studio-mac").
// Opened, a panel holds the WHOLE message as Markdown (no sender name again; Leo, 2026-10-29), with PR, issue and file references linked, the original prompt (cmux's or Claude Code's envelope) behind Details, its images, and the reply editor. Opening/closing holds the line on its pixel (useAnchoredCollapse.ts, foldAnchor.ts). Open state lasts while the page does (incomingOpened.ts), so the virtualized transcript and the row estimator keep it; Find opens a message holding its match without the hold.
// The sender's name is its own control: a click opens the sender's chat beside this one, or its tab (id from the message, else the listed chat with its name); hover highlights the name alone (Leo, 2026-10-29: "Just click the left name thing."). The rest of the line opens the message.
// The mark is the listed chat's harness, else the message's `fromHarness`, else a small bot, never guessed from the name (a Codex lane called `claude-…` drew Claude's; cmux#30247).
// Reply, at the line's end, answers in place via AcpmuxDirectClient.reply in the message's thread; an open reply and its draft last while the page does, and closing keeps the draft.
// Text cleanup (Leo 2026-10-21: "just... idk make it all look nicer"): signature ("[lane] …") dropped, a PR written twice shows once (messageRefs.ts), commit SHAs in quiet monospace, another machine's files drawn with its name and a lock (chips/messageScope.ts).
import {
  useCallback,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { useHoverMarquee } from "../../../ui/hoverMarquee";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useT, type StringKey, usePaneLanguage } from "../i18n";
import { intl } from "../../../ui/intl";
import type { PromptImage } from "../model";
import { messagePreview, unsigned, type IncomingMessage, type IncomingRelation } from "./incomingMessage";
import { dedupeReferences } from "./messageRefs";
import { PromptEditor, SentImages, SentVideoTiles } from "./UserBubble";
import type { SentVideo } from "./sentVideos";
import { FindReveal, foldFind } from "./chatFind";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { Bot, ChevronRight, TerminalSquare } from "./icons";
import { Markdown } from "./Markdown";
import { CardCopy } from "./CardCopy";
import { ClampedText } from "./ClampedText";
import { useReceivedLook } from "./receivedLook";
import { hasAgentMark, MonogramMark, SessionMark } from "../../shared/AgentMark";
import { useMachineChats, useSenderChat, useSenderIdentity, useSenderPlace } from "../subagents/subsessions";
import { Menu, MenuButton, MenuGroup, MenuItem, MenuPopup, MenuSeparator } from "../../../ui/Menu";
import { copyTextResult } from "./clipboard";
import { AgentIdentity } from "../subagents/AgentIdentity";
import { SubagentNavContext, SubagentPaneContext } from "../subagents/subagentGroupModel";
import { agentTone } from "../subagents/agentTones";
import { useAgentAvatar } from "../agentAvatar";
import { useChiefFace } from "../chiefFace";
import { DisclosureRow } from "../subagents/DisclosureRow";
import { AgentTag } from "./AgentTag";
import "../subagents/AgentCard.css";
import { MessageScopeContext, type MessageScope } from "../chips/messageScope";
import { mentionedRepository } from "../../../githubReferences";
import { useAnchoredCollapse } from "./useAnchoredCollapse";
import { laneNotice } from "./laneReport";
import "./AgentMessageRow.css";
import "./LaneNoticeBatch.css";
import { useDisclosure } from "./useDisclosure";
import { useTranscriptDisclosure } from "./transcriptDisclosureModel";
import { useTranscriptReadOnly } from "./readOnly";
import { Face } from "../multiplayer/Faces";
import { FileAttachment, type FileAttachmentInfo } from "../FileAttachment";
import { isGuest, type Participant } from "../multiplayer/participants";
import { useMessageLineLook } from "./messageLineLook";
import type { AgentNotice } from "./agentNotice";
import { NoticeMark } from "./NoticeMark";
import { SEVERITY_LABEL } from "./noticeMarkModel";
import { noticeRepeatClock } from "./noticeRowModel";
import { noticeMarkdown, openedNoticeText, titleParts } from "./agentNotice";
import { useNoticeBodyLook, useNoticeLook, type NoticeLook } from "./noticeLook";
import { openSessionAttributes } from "./menuParts";
import { useSessionRef } from "./sessionRefModel";
import { useSessionHover } from "../started/useSessionHover";
import { resolveSessionRef, senderRef, sessionRefsResolve, whenIdle } from "./sessionRefs";
import { AgentMessageRow } from "./AgentMessageRow";
import { UnverifiedMark } from "./UnverifiedMark";
import { senderHarness, senderAbout, senderLabel, senderMarkHarness } from "./incomingMessageCardModel";

/// A family sender's label: relation before name ("Parent · coordinator").
const RELATION_LABEL: Record<IncomingRelation, StringKey> = {
  parent: "message.from.parent",
  subsession: "message.from.subsession",
  ancestor: "message.from.ancestor",
  descendant: "message.from.descendant",
};

/// Harness logo size in the sender's glyph slot (see SenderName).
const SENDER_LOGO_SIZE = 12;

/// The sender's mark alone: avatar, Chief's face, else harness mark, else the neutral agent glyph in a stable tone.
export function SenderMark({ message }: { message: IncomingMessage }) {
  const chief = useChiefFace(message.chief);
  // cmux's own notice (agentNotice.ts `system`) is no chat: a chat named `cmux` never stands in.
  const sender = useSenderChat(
    message.chief || message.program || message.notice?.system || message.lineOrigin === "subagent"
      ? ""
      : (message.lookup ?? message.name),
    message.lineOrigin === "subagent" ? undefined : message.sessionId,
  );
  const avatar = useAgentAvatar(sender.sessionId);
  const named = senderHarness(sender.harness, message.harness);
  // A harness with no mark draws its model's maker's logo before the neutral sparkle; an app persona's own mark still wins.
  const harness = senderMarkHarness(named, sender.run?.model ?? message.model);
  const picture = message.chief ? chief?.src : avatar;
  // The icon the sender's chat set (acpmux `icon`) draws before its harness mark, as in its tab and list rows.
  if (!picture && !message.chief && !message.app && sender.icon)
    return <SessionMark icon={sender.icon} agent={harness} size={SENDER_LOGO_SIZE} />;
  // A sender naming its app ("Grok bot › Ada", u20190) wears that app's mark, else its monogram.
  if (!picture && !message.chief && message.app && !hasAgentMark(named)) {
    return hasAgentMark(message.app) ? (
      <AgentIdentity harness={message.app} size={SENDER_LOGO_SIZE} fallbackNode={<Bot size={16} />} />
    ) : (
      <MonogramMark name={message.app} size={SENDER_LOGO_SIZE + 2} />
    );
  }
  return picture ? (
    <img className="cv-agent-avatar" src={picture} alt="" width={16} height={16} />
  ) : message.chief && chief?.text ? (
    <span className="cv-chief-text-avatar" aria-hidden="true">
      {chief.text}
    </span>
  ) : (
    // No harness mark: the robot in a stable per-sender tone. A logo fills its box while the envelope and bot leave margin in 16px, so at 12px a logo's ink matches the stroke glyphs' (~12px) (transcript-icon-column.test.ts).
    <AgentIdentity
      harness={harness}
      tone={agentTone(sender.sessionId ?? message.sessionId ?? message.name)}
      size={SENDER_LOGO_SIZE}
      // The sparkle fills more of its grid than the bot: at 14px its ink is the logos' (about 12px).
      glyphSize={14}
      fallbackNode={<Bot size={16} />}
    />
  );
}

/// A received message's mark in the message row's icon column (AgentMessageRow.tsx); its tooltip is what the sender runs on.
export function ReceivedMark({ message }: { message: IncomingMessage }) {
  const sender = useSenderChat(
    message.chief || message.program || message.notice?.system ? "" : message.name,
    message.sessionId,
  );
  const about = message.chief
    ? undefined
    : senderAbout(senderHarness(sender.harness, message.harness), sender.run, message);
  return (
    <span className="cv-received__mark" aria-hidden="true" title={about}>
      <SenderMark message={message} />
    </span>
  );
}

/// A notice's title: what it is about, cut first when short, then the outcome (`(exit 2)`) and the count of merged notices, always shown whole (Leo, 2026-11-08: "why was there a yellow warning symbol?": the cut hid the exit).
function NoticeTitle({ notice }: { notice: AgentNotice }) {
  const t = useT();
  const { lead, end } = titleParts(notice.title);
  return (
    <>
      <span className="cv-notice__lead">{lead}</span>
      {end && <span className="cv-notice__end">{` ${end}`}</span>}
      {notice.repeats && notice.repeats > 1 ? (
        <span className="cv-notice__more cv-notice__repeats" data-find-skip="">
          {t("inbox.noticeRepeats", { n: notice.repeats, time: noticeRepeatClock(notice.lastAt) })}
        </span>
      ) : null}
      {notice.more ? (
        <span className="cv-notice__more" data-find-skip="">
          +{notice.more}
        </span>
      ) : null}
    </>
  );
}

/// The sender's name on a received line: the recorded session's own (senderIdentity.ts), as its preview and session card show, not the message's fallback (a raw `acp:<id>` without `fromName`). Chiefs, app personas and people name themselves. A given name (`acpmux rename @ Mango --handle`) wins.
function useSenderSessionName(message: IncomingMessage, person: boolean): string {
  const session = !person && !message.chief && !message.app ? message.sessionId : undefined;
  const identity = useSenderIdentity({
    name: session ? message.name : "",
    ...(session && { sessionId: session }),
    ...(session && message.displayName && { displayName: message.displayName }),
  });
  return session ? identity.name : (message.displayName ?? message.name);
}

/// The sender's mark and name at a received line's start (and PendingMessagesCard.tsx's sender head): the name opens the sender's chat when there is one.
export function SenderName(props: {
  message: IncomingMessage;
  onOpen(sessionId: string): void;
  /// A tool's notice: its severity mark in the icon column (not in the `tag` look), and the machine after the name.
  toolNotice?: AgentNotice;
  look?: NoticeLook;
}) {
  return <SenderChip {...props} withMark />;
}

/// The sender's name chip (machine, unverified marker), plus its mark when `withMark`; AgentMessageRow.tsx draws the mark in its icon column itself.
export function SenderChip({
  message,
  onOpen,
  toolNotice,
  look = "mark",
  withMark = false,
}: {
  message: IncomingMessage;
  onOpen(sessionId: string): void;
  toolNotice?: AgentNotice;
  look?: NoticeLook;
  withMark?: boolean;
}) {
  const t = useT();
  // A cut name or machine ("m5pro-24…") scrolls once to show its end on hover (Leo, 2026-11-27: "it shows all the way, and when you hover it pushes to the left"; ui/hoverMarquee.ts). Each part is its own clipping box: chip label (or plain tag) and machine.
  const chipNode = useRef<HTMLSpanElement | null>(null);
  useHoverMarquee(chipNode, (node) => {
    const out: HTMLElement[] = [];
    const tags = node.querySelectorAll<HTMLElement>(".cv-agent-tag");
    for (let i = 0; i < tags.length; i += 1) {
      const tag = tags[i]!;
      out.push(tag.querySelector<HTMLElement>(".cv-agent-tag__label") ?? tag);
    }
    const hosts = node.querySelectorAll<HTMLElement>(".cv-received__host");
    for (let i = 0; i < hosts.length; i += 1) out.push(hosts[i]!);
    return out;
  });
  const language = usePaneLanguage();
  // A Chief's message names the Chief with its avatar (chiefFace.ts); its turn session is no listed chat and nothing to open. A program acpmux saw send it (incomingMessage.ts `senderProgram`) is a fleet tool, never a lane sharing its name.
  const chief = useChiefFace(message.chief);
  const sender = useSenderChat(
    message.chief || message.program || message.notice?.system || message.lineOrigin === "subagent"
      ? ""
      : (message.lookup ?? message.name),
    message.lineOrigin === "subagent" ? undefined : message.sessionId,
  );
  const recorded = useSenderSessionName(message, false);
  const name =
    (message.chief && chief?.name) ||
    (message.unverified && !message.name.trim()
      ? t("message.unverifiedSender")
      : // The chat's given name ("Mango", acpmux `displayName`) first.
        senderLabel((!message.app && sender.displayName) || recorded, sender.host));
  // Read only (a guest): the sender's chat is not the reader's to open.
  const readOnly = useTranscriptReadOnly();
  const subagentPaneNav = useContext(SubagentPaneContext);
  const subagentFallbackNav = useContext(SubagentNavContext);
  const subagentNav = subagentPaneNav ?? subagentFallbackNav;
  const subagentId = message.lineOrigin === "subagent" && !readOnly && subagentNav ? message.sessionId : undefined;
  const listed = message.chief || message.lineOrigin === "subagent" || readOnly ? undefined : sender.sessionId;
  const notice = laneNotice(message);
  let inboxNames = "";
  if (notice?.kind === "inbox") {
    const threads = notice.threads;
    if (threads && threads.length > 0) {
      const unique: string[] = [];
      let seen: Set<string> | undefined;
      for (let i = 0; i < threads.length; i += 1) {
        const senderName = threads[i]!.sender;
        if (!senderName) continue;
        if (unique.length === 0) {
          unique.push(senderName);
        } else if (unique.length === 1) {
          if (senderName !== unique[0]) unique.push(senderName);
        } else {
          if (!seen) seen = new Set(unique);
          if (!seen.has(senderName)) {
            seen.add(senderName);
            unique.push(senderName);
          }
        }
      }
      if (unique.length > 0) inboxNames = intl.ListFormat(language, { type: "conjunction" }).format(unique);
    }
  }
  // A sender the list cannot name (other machine, name shared by two chats) is asked of acpmux, as a `HOST/NAME` in a reply is (sessionRefs.ts), so the chip is always the session link (Leo, 2026-11-05: "i can't
  // click to go to these for some reason"). Chiefs, tool notices, app personas and sender batches are no one chat.
  const asks =
    !listed &&
    !message.chief &&
    !readOnly &&
    !toolNotice &&
    !message.app &&
    !message.program &&
    message.lineOrigin !== "subagent" &&
    !inboxNames &&
    (message.lookup ?? message.name).trim() !== "" &&
    sessionRefsResolve();
  // Use acpmux's record of the sender, never the line's text, which may carry a note ("(self-declared, unauthenticated)") that never matched (Leo, 2026-11-07). A line without a record still has the note stripped (senderRef).
  const query = asks ? senderRef(message.lookup ?? message.name) || undefined : undefined;
  const resolved = useSessionRef(query, false);
  useEffect(
    () => (query && resolved === undefined ? whenIdle(() => void resolveSessionRef(query)) : undefined),
    [query, resolved],
  );
  const sessionId = listed ?? resolved?.sessionId;
  // The opened chat shows its hover card like any chat reference; the card opens it as the name does.
  const { trigger: hover, card } = useSessionHover(sessionId ?? "", onOpen);
  // The tab opens on click, never after a round trip: by chat id once acpmux named it, else by the asked reference, which the new tab resolves and, if no machine has it, says so in place (direct.ts `resolveMissing`). Leo, 2026-11-07: "I expect to
  // see, okay, my right pane is going to either gain a new tab or, like, split".
  const openAsked = () => {
    if (!query) return;
    onOpen(resolved?.sessionId ?? query);
  };
  // cmux's own notice is named by what it is, never the app (Leo, 2026-11-12: "should this really
  // be labelled as \"cmux\"?"): a background task by its description, else "Background task";
  // anything else by nothing, so it has no chip.
  const system = message.notice?.system ? message.notice : undefined;
  const from = system
    ? message.name.trim() || (system.task ? t("notice.backgroundTask") : "")
    : inboxNames || (message.relation ? t(RELATION_LABEL[message.relation], { name }) : name);
  const icon =
    toolNotice && look !== "tag" ? <NoticeMark severity={toolNotice.severity} /> : <SenderMark message={message} />;
  const knownHost = toolNotice?.host ?? sender.host;
  // Line parts are fixed when drawn (transcript motion model): a machine the list names later never shifts the message. It stays in the name's tooltip (`openTitle`) and shows on the next draw.
  const [hostSlot] = useState(() => knownHost !== undefined);
  const host = hostSlot ? knownHost : undefined;
  // Harness, model and effort, for the name's facts card and the mark's tooltip.
  const about = message.chief
    ? undefined
    : senderAbout(senderHarness(sender.harness, message.harness), sender.run, message);
  // "Open chief-ui (studio-mac)": the chat opened and its machine.
  const openHost = sender.host ?? resolved?.host;
  const open = openHost ? t("subagents.openOnHost", { name, host: openHost }) : t("subagents.open", { name });
  return (
    // Its own part of the line: the name opens the sender's chat or nothing, never the message.
    <span ref={chipNode} className="cv-received__sender" data-own-click="">
      {withMark && (
        <span
          className="cv-received__mark"
          aria-hidden={toolNotice && look !== "tag" ? undefined : "true"}
          title={about}
        >
          {icon}
        </span>
      )}
      {subagentId ? (
        <AgentTag
          name={from}
          className="cv-received__from cv-received__from--open"
          about={about}
          ariaLabel={open}
          onClick={() => subagentNav!(subagentId)}
        />
      ) : sessionId ? (
        <AgentTag
          name={from}
          className="cv-received__from cv-received__from--open"
          about={about}
          ariaLabel={open}
          attributes={openSessionAttributes(sessionId, true)}
          hover={hover}
          onClick={() => (listed ? onOpen(listed) : openAsked())}
        />
      ) : query ? (
        // Still being asked, or no chat by that name: the click asks (or says so).
        <AgentTag
          name={from}
          className="cv-received__from cv-received__from--open"
          about={about}
          ariaLabel={open}
          onClick={openAsked}
        />
      ) : from ? (
        <AgentTag name={from} className="cv-received__from" title={about} />
      ) : null}
      {/* A sender acpmux could not verify (Leo, 2026-11-05: "why is it sending it as if it were
          me?"): the one subtle marker, never words in or beside its name. The message row draws
          its own (AgentMessageRow.tsx `unverified`). */}
      {withMark && message.unverified && <UnverifiedMark program={message.program} />}
      {/* The other machine the sender's chat runs on, on the line itself, not only in the name's
          tooltip (Leo, 2026-10-27, on a lane's message: "Is this, like, from another machine? But
          even if they're from another machine, what's going on here?"). This Mac's chats name none. */}
      {host &&
        (readOnly ? <span className="cv-received__host">{host}</span> : <MachineMenu host={host} onOpen={onOpen} />)}
      {message.edited && <span className="cv-received__host">{t("message.edited")}</span>}
      {sessionId && card}
    </span>
  );
}

/// The sender's machine as a control (Leo, 2026-11-03: "so what's
/// this depicting? session name, then machine? hm i wonder if there's anything interesting we can
/// click around wrt machines"): a menu of chats on that machine, each opening beside this one, and Copy machine name. Moving chats between machines is cmuxterm-hq#763. Only the label highlights, never the line.
function MachineMenu({ host, onOpen }: { host: string; onOpen(sessionId: string): void }) {
  const t = useT();
  const chats = useMachineChats(host);
  const title = t("machineMenu.chats", { machine: host });
  return (
    <Menu>
      <MenuButton className="cv-received__host" data-menu="sender-machine" title={title} aria-haspopup="menu">
        <span className="cv-received__host-name">{host}</span>
      </MenuButton>
      <MenuPopup side="bottom" align="start" className="acpmux-quick-menu cv-machine-menu" label={title}>
        {chats.length > 0 && (
          <>
            <MenuGroup label={title}>
              {chats.map((chat) => (
                <MenuItem key={chat.sessionId} className="acpmux-quick-item" onSelect={() => onOpen(chat.sessionId)}>
                  {chat.name}
                </MenuItem>
              ))}
            </MenuGroup>
            <MenuSeparator />
          </>
        )}
        <MenuItem className="acpmux-quick-item" onSelect={() => void copyTextResult(host)}>
          {t("machineMenu.copyName")}
        </MenuItem>
      </MenuPopup>
    </Menu>
  );
}

/// A person's name at a received line's start (a guest's held prompt, QueuedMessageCard.tsx): their face and name, "<name> (guest)" for a link guest. Not a chat.
function PersonName({ person }: { person: Participant }) {
  const t = useT();
  const from = isGuest(person) ? t("multiplayer.guestName", { name: person.name }) : person.name;
  return (
    <span className="cv-received__sender">
      <span className="cv-received__mark" aria-hidden="true">
        <Face person={person} />
      </span>
      <span className="cv-received__from">{from}</span>
    </span>
  );
}

/// Messages with an open reply and reply drafts (LRU-bounded).
const MAX_REPLY_ENTRIES = 128;
const replying = new Set<string>();
const replyDrafts = new Map<string, string>();
const cap = <T extends Set<string> | Map<string, string>>(c: T) =>
  c.size > MAX_REPLY_ENTRIES && c.delete(c.keys().next().value!);

export function IncomingMessageLine({
  id,
  message,
  messageAt,
  person,
  whole = false,
  files,
  images,
  videos,
  onOpen,
  onReply,
  actions,
  githubRepository,
  provenance,
}: {
  /// Where the message was sent from (SentFromLine.tsx), first under the opened message; the shut line stays one row of the shared metric (rowMetric.ts).
  provenance?: ReactNode;
  id: string;
  message: IncomingMessage;
  messageAt?: number;
  person?: Participant;
  whole?: boolean;
  /// Files the message sent (`inlineParts`), drawn as a sent prompt's.
  files?: readonly FileAttachmentInfo[];
  /// Images the message sent (direct.ts `promptImages`).
  images?: readonly PromptImage[];
  /// Videos the message sent (sentVideos.ts), tiles before the images.
  videos?: readonly SentVideo[];
  /// Opens the sender's chat by acpmux id (App.tsx `openSenderChat`, `chat.offer.open` with `sender`).
  onOpen(sessionId: string): void;
  /// Sends a reply to the sender; rejects when not sent.
  onReply?(message: IncomingMessage, text: string): Promise<void>;
  /// The message's hover row (MessageActions.tsx ReceivedActions) and queue tag, at the line's end.
  actions?: ReactNode;
  /// The repository a bare `#123` names (MessageRow's).
  githubRepository?: string;
}) {
  const t = useT();
  // Read only (a guest): nobody replies.
  const readOnly = useTranscriptReadOnly();
  // A person's message (drawn whole) is never a lane notice: no look hides text the owner approves.
  const notice = whole || person ? undefined : laneNotice(message);
  // A tool's notice (agentNotice.ts): title is the line, body and links the panel.
  const agentNotice = whole || person ? undefined : message.notice;
  const look = useNoticeLook();
  const bodyLook = useNoticeBodyLook();
  const session = useContext(PromptMarksSession);
  const key = `${session ?? ""}\u0000${id}`;
  // Open state lasts while the page does (incomingOpened.ts); the row estimator reads it. One store (useDisclosure.ts): a click is one transition of the transcript's owner.
  const { open: opened, set: show } = useDisclosure({ message: id, sessionId: session });
  const open = whole || opened;
  const lineLook = useMessageLineLook();
  const inPlace = useReceivedLook() === "card";
  const rawId = useId();
  // The prompt as the agent got it (cmux's envelope) sits behind Details, open or closed per chat and row, so it survives virtualization.
  const [details, setDetails] = useTranscriptDisclosure(`message-details:${id}`);
  // Only the reader's own clicks play the motion, not Find opening a message.
  const [played] = useState(createPlayedFlag);
  const {
    present: envelopePresent,
    bodyProps: envelopeBodyProps,
    headerRef: envelopeHeaderRef,
    toggle: envelopeToggle,
  } = useAnchoredCollapse({
    open: details,
    onOpenChange: setDetails,
    animates: () => !notice && played.read(),
    fadeIn: false,
  });
  // Find in Chat opens a closed message holding its match, as a folded thought opens; a match only in the envelope (Find searches the whole prompt) opens Details too.
  const reveal = useContext(FindReveal);
  const needle = reveal && reveal.rowId === id ? reveal.needle : "";
  const inText = Boolean(
    needle &&
    foldFind(
      agentNotice
        ? `${agentNotice.title}\n${message.text}`
        : (notice?.body ?? (whole ? message.text : unsigned(message.text, message.name))),
    ).includes(needle),
  );
  const inRaw = Boolean(needle && !inText && foldFind(message.raw).includes(needle));
  const showRef = useRef(show);
  useLayoutEffect(() => {
    showRef.current = show;
  }, [show]);
  useLayoutEffect(() => {
    if (!inText && !inRaw) return;
    played.set(false);
    showRef.current(true);
    if (inRaw) setDetails(true);
    reveal?.repaint();
  }, [inText, inRaw, reveal, played, setDetails]);
  // A lane's report holds its own Details (laneReport.ts `detailsText`), only what its card does not
  // already show: its prompt as sent is the card's words again ("[name] headline · turn 2, idle"),
  // so with none left there are no Details (Leo: "idk what this output is supposed to be trying to do").
  const raw =
    notice?.kind === "report"
      ? notice.details
      : (notice?.details ?? (message.raw.trim() === message.text ? undefined : message.raw));
  // A Chief's message names the Chief (chiefFace.ts): its name and avatar as the sidebar shows them.
  // Its turn session is no chat of the list, so no listed chat with its name stands in for it.
  const chief = useChiefFace(message.chief);
  // A person is never a chat: their name never finds one.
  const sender = useSenderChat(
    person || message.chief || message.program || message.notice?.system ? "" : message.name,
    person ? undefined : message.sessionId,
  );
  // The session's own name, as SenderName shows it: a peer's `<machine>/<name>` reads `<name>` in the toggle and reply editor labels, the machine shown beside it.
  const recorded = useSenderSessionName(message, Boolean(person));
  const name =
    (message.chief && chief?.name) || senderLabel((!message.app && sender.displayName) || recorded, sender.host);
  const place = useSenderPlace(sender.sessionId);
  // Words without a signature that only repeats the name (incomingMessage.ts strips it on every path; older or queued records may keep it). A title-only notice with no links would repeat its title in the panel.
  const titleAgain = agentNotice !== undefined && bodyLook !== "wrap" && !message.text && !agentNotice.links.length;
  // A notice: its text (`openedNoticeText`), then its links.
  const text = agentNotice
    ? noticeMarkdown(openedNoticeText(agentNotice, message.text, bodyLook), agentNotice.links)
    : (notice?.body ?? (whole ? message.text : unsigned(message.text, message.name)));
  // The sender's machine, when not this one (a relayed peer message names none).
  const host = message.remote ? (place?.host ?? "") : place?.host;
  const repository = githubRepository ?? mentionedRepository(text);
  const body = useMemo(() => (whole ? text : dedupeReferences(text, repository)), [whole, text, repository]);
  const scope = useMemo<MessageScope>(() => (host === undefined ? {} : { host }), [host]);
  const preview = useMemo(
    () => agentNotice?.title ?? notice?.preview ?? message.preview ?? messagePreview(body),
    [agentNotice, body, notice, message.preview],
  );
  // A sub-session family's sender says who it is to this chat.
  const from = person
    ? isGuest(person)
      ? t("multiplayer.guestName", { name: person.name })
      : person.name
    : message.relation
      ? t(RELATION_LABEL[message.relation], { name })
      : name;
  // Replying needs a chat and the message id: acpmux's `agent_message`.
  const replies = !readOnly && onReply !== undefined && message.sessionId !== undefined && message.msgId !== undefined;
  const [reply, setReplyState] = useState<"closed" | "open" | "sent" | "failed">(() =>
    replying.has(key) ? "open" : "closed",
  );
  const setReply = (next: typeof reply) => {
    replying.delete(key);
    if (next === "open" || next === "failed") cap(replying.add(key));
    setReplyState(next);
  };
  const replyButton = useRef<HTMLButtonElement>(null);
  const replyFocusFrame = useRef<number | null>(null);
  const replyFocusStopVis = useRef<(() => void) | null>(null);
  const cancelReplyFocus = useCallback(() => {
    if (replyFocusFrame.current !== null) {
      cancelAnimationFrame(replyFocusFrame.current);
      replyFocusFrame.current = null;
    }
    replyFocusStopVis.current?.();
    replyFocusStopVis.current = null;
  }, []);
  useEffect(() => cancelReplyFocus, [cancelReplyFocus]);
  // Focus the editor when opened, not on re-render.
  const [focusEditor, setFocusEditor] = useState(false);
  const closeReply = (next: "closed" | "sent") => {
    setReply(next);
    cancelReplyFocus();
    const doc = replyButton.current?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
    if (isPageHidden(doc)) return;
    if (doc && typeof doc.addEventListener === "function") {
      replyFocusStopVis.current = onPageVisibilityChange((hidden) => {
        if (hidden) cancelReplyFocus();
      }, doc);
    }
    // The editor unmounts holding focus; return it to Reply.
    replyFocusFrame.current = requestAnimationFrame(() => {
      replyFocusFrame.current = null;
      replyFocusStopVis.current?.();
      replyFocusStopVis.current = null;
      if (!isPageHidden(doc)) replyButton.current?.focus();
    });
  };
  const editing = reply === "open" || reply === "failed";
  // Reply opens the message too, so the editor sits under what it answers.
  const startReply = () => {
    played.set(true);
    setFocusEditor(true);
    show(true);
    setReply("open");
  };
  // The reader's toggle plays the fold; closing the message closes its reply too, draft kept.
  const toggled = (next: boolean) => {
    played.set(true);
    if (!next && editing) setReply("closed");
    show(next);
  };
  // Card, corner, images and files. In the `card` look (`clamped`), cut at whole lines past eight with Show more (ClampedText.tsx).
  const markdown = text ? (
    <Markdown
      githubRepository={repository}
      allowBareFallback={Boolean(githubRepository)}
      commits="quiet"
      thumbnails={host === undefined}
      messageAt={messageAt}
    >
      {body}
    </Markdown>
  ) : agentNotice ? null : (
    // A notice's text is at least its title (`openedNoticeText`), never "No message text".
    t("message.noText")
  );
  const wordsOf = (clamped: boolean) => (
    <>
      {/* The sender's words, as written, from the card's corner. */}
      {/* A notice's title once: the panel's text starts with it when it is a title alone. */}
      <CardCopy
        text={agentNotice && !text.startsWith(agentNotice.title) ? `${agentNotice.title}\n\n${text}`.trim() : text}
      />
      {/* The chips read whose files these are (chips/messageScope.ts). */}
      <MessageScopeContext.Provider value={scope}>
        {clamped ? (
          <ClampedText className="cv-received__text selectable" expanded={open} onExpand={toggled} watch={body}>
            {markdown}
          </ClampedText>
        ) : (
          // A repeated notice title adds no Find match: Find counts the title once, on the line (`data-find-keep`).
          <div className="cv-received__text selectable" data-find-skip={titleAgain ? "" : undefined}>
            {markdown}
          </div>
        )}
      </MessageScopeContext.Provider>
      {(Boolean(images?.length) || Boolean(videos?.length)) && (
        <SentImages
          images={images ?? []}
          className="cv-message__images"
          leading={videos?.length ? <SentVideoTiles videos={videos} /> : null}
        />
      )}
      {files && files.length > 0 && (
        <div className="cv-user__files cv-message__files">
          {files.map((file, index) => (
            <FileAttachment key={index} file={file} />
          ))}
        </div>
      )}
    </>
  );
  // Below: the prompt as the agent got it (behind Details), and the reply.
  const below = (
    <>
      {provenance}
      {raw !== undefined && (
        <div className="cv-received__details">
          <button
            ref={envelopeHeaderRef}
            type="button"
            className="cv-received__more"
            aria-expanded={details}
            aria-controls={details ? rawId : undefined}
            onClick={(event) => {
              if (envelopeToggle(event)) played.set(true);
            }}
          >
            {t("message.details")}
            <ChevronRight size={12} className={`cv-rotor${details ? " is-open" : ""}`} />
          </button>
          {envelopePresent && (
            <div id={rawId} {...envelopeBodyProps}>
              <pre className="cv-tool-output selectable">{raw}</pre>
            </div>
          )}
        </div>
      )}
      {replies && editing && (
        <div className="cv-message__reply">
          <PromptEditor
            initial={replyDrafts.get(key) ?? ""}
            canSend
            label={t("message.replyTo", { name })}
            // UserBubble's own prop (focuses via ref on mount), not the DOM attribute: the reader clicked to open this editor and types next.
            // oxlint-disable-next-line jsx-a11y/no-autofocus
            autoFocus={focusEditor}
            onChange={(text) => {
              replyDrafts.delete(key);
              if (text) cap(replyDrafts.set(key, text));
            }}
            // Cancel drops the draft; closing the message keeps it.
            onCancel={() => {
              replyDrafts.delete(key);
              closeReply("closed");
            }}
            onSend={async (text) => {
              if (!onReply) return;
              try {
                await onReply(message, text);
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
    </>
  );
  const hover = (
    <span className="cv-received__hover">
      {replies && !editing && (
        <button ref={replyButton} type="button" className="cv-received__reply" onClick={startReply}>
          {t("message.reply")}
        </button>
      )}
      {actions}
    </span>
  );
  // Another agent's message is the shared row (AgentMessageRow.tsx): sender name after its family mark, first line, and a card opening to the whole message (Leo, 2026-11-07: "They should look basically
  // the same as the other ones"). The `card` look (receivedLook.ts) keeps the card shut, words whole to eight lines with Show more. Notices, lane reports and held messages keep their own line.
  if (!agentNotice && !notice && !person)
    return (
      <AgentMessageRow
        direction="received"
        keepsPreviewOpen
        className="cv-received"
        // Find counts the message text (chatFind.ts rowText), not the summary line: chip, machine and first line add no matches (cmux#37653 review).
        lineAttributes={{ "data-find-skip": "" }}
        icon={<ReceivedMark message={message} />}
        // Sender named first, as every received line reads (cmux#25002, #32711); the family mark says which way it went.
        sentence={"\u0000"}
        previewClassName="cv-received__preview"
        name={from}
        nameSlot={<SenderChip message={message} onOpen={onOpen} />}
        unverified={message.unverified === true}
        program={message.program}
        preview={preview || t("message.noText")}
        label={t("message.collapsedLabel", { from, preview: preview || t("message.noText") })}
        open={open}
        onToggle={() => toggled(!open)}
        animates={inPlace ? undefined : () => played.read()}
        actions={hover}
        peek={inPlace ? wordsOf(true) : undefined}
        body={wordsOf(inPlace)}
        under={below}
      />
    );
  return (
    <DisclosureRow
      className={
        agentNotice
          ? `cv-received cv-notice is-${agentNotice.severity} look-${look} body-${bodyLook}`
          : notice
            ? "cv-received cv-lane-notice"
            : "cv-received"
      }
      open={open}
      onOpenChange={toggled}
      animates={() => !notice && played.read()}
      leading={
        person ? (
          <PersonName person={person} />
        ) : (
          <SenderName message={message} onOpen={onOpen} toolNotice={agentNotice} look={look} />
        )
      }
      lineClassName="cv-agent-activity-row"
      toggleLabel={t("message.collapsedLabel", { from, preview: preview || t("message.noText") })}
      label={
        // Find counts the panel's text, not the line's first-line copy. In `single` look (messageLineLook.ts) the first line follows the sender. A notice's title is the row's text and stays on the line, highlighted here despite the skip (chatFind.ts `findSkipped`).
        lineLook === "single" || agentNotice ? (
          <span
            className={`cv-received__preview${agentNotice ? " cv-notice__title" : ""}`}
            data-find-skip={agentNotice ? undefined : ""}
            data-find-keep={agentNotice ? "" : undefined}
            // A notice's title is one Find run: a match may span command and exit.
            data-find-join={agentNotice ? "" : undefined}
          >
            {agentNotice && look === "tag" && agentNotice.severity !== "info" && (
              <span className="cv-notice__tag" data-severity={agentNotice.severity} data-find-skip="">
                {t(SEVERITY_LABEL[agentNotice.severity])}
              </span>
            )}
            {agentNotice ? <NoticeTitle notice={agentNotice} /> : preview || t("message.noText")}
          </span>
        ) : null
      }
      below={lineLook === "stacked" && !open && !agentNotice ? preview || t("message.noText") : undefined}
      // Opens at once, only height moving, as the card always did; closing fades.
      fadeIn={false}
      // One hover/focus slot over the preview's tail: the chevron never moves, ending every line at the same place (conversation.css).
      actions={hover}
    >
      {wordsOf(false)}
      {below}
    </DisclosureRow>
  );
}

/// A Claude Code task notification in a prompt: its summary, drawn like BackgroundTaskNote's shell end.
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

function createPlayedFlag() {
  let value = false;
  return {
    read() {
      return value;
    },
    set(next: boolean) {
      value = next;
    },
  };
}
