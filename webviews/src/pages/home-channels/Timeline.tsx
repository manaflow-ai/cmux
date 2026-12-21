// The message timeline: a virtual window of rows (useTimelineWindow renders only the rows near the
// viewport, measured after render because messages differ in height), day lines (a label on the
// start edge and a hairline), message rows, thread rows (one titled row per thread, ThreadRow)
// and the running reply. Scrolling near the top asks the store for one older page. The keyboard's
// current message (j/k) is kept in view (useKeepInView).
import { WEB_SWAP_KEPT_SCROLL } from "../shared/webSwap";
import { useEffect, useMemo } from "react";
import type { Strings } from "../shared/i18n";
import { DraftRow, MessageRow } from "./MessageRow";
import { PENDING_PREFIX, type TimelineRow } from "./model";
import type { ThreadObject } from "./threads";
import { ThreadRow } from "./ThreadRow";
import type { HomeMessage, HomeParticipant } from "./types";
import { useKeepInView } from "./useKeepInView";
import { useTimelineWindow } from "./useTimelineWindow";
import { intl } from "../../ui/intl";
import { SHOWN_SCROLLER_ATTRIBUTE } from "../../scrollers";

const HOME_JUMP_TO_LATEST = "cmux-home-jump-to-latest";

export function requestHomeJumpToLatest(): void {
  window.dispatchEvent(new Event(HOME_JUMP_TO_LATEST));
}

export interface TimelineProps {
  conversation?: string;
  rows: TimelineRow[];
  people: ReadonlyMap<string, HomeParticipant>;
  me?: string;
  strings: Strings;
  loadingOlder: boolean;
  /** The message whose inline editor is open. */
  editing?: string;
  onLoadOlder(): void;
  onOpenThread?(root: string): void;
  onReact(message: HomeMessage, value: string): void;
  onEditStart?(message: HomeMessage): void;
  onEditEnd?(): void;
  onEdit?(message: HomeMessage, text: string): Promise<boolean>;
  onRetract?(message: HomeMessage): void;
  onReply?(message: HomeMessage): void;
  onCopyLink?(message: HomeMessage): void;
  /** The message a link opened. */
  highlight?: string;
  className?: string;
  /** What the empty timeline says. */
  empty?: string;
  /** The thread object of a root: given, thread roots show as one titled row (ThreadRow). */
  threadFor?(root: HomeMessage): ThreadObject;
  /** The thread the sheet shows. */
  openThread?: string;
  /** The keyboard's current message. */
  focused?: string;
  /** A pending message's state (my send the owner has not shown yet). */
  pendingState?(key: string): "sending" | "failed" | undefined;
  onRetry?(key: string): void;
  onDiscard?(key: string): void;
  stamp?(at: number): string;
  /** The main timeline responds to the Home page's End / Cmd+Down shortcut. */
  jumpShortcut?: boolean;
}

const estimate = (row: TimelineRow) =>
  row.kind === "day" || row.kind === "replies" ? 36 : row.kind === "new" ? 24 : row.head ? 48 : 24;

export function Timeline({
  conversation,
  rows,
  people,
  me,
  strings,
  loadingOlder,
  editing,
  onLoadOlder,
  onOpenThread,
  onReact,
  onEditStart,
  onEditEnd,
  onEdit,
  onRetract,
  onReply,
  onCopyLink,
  highlight,
  className,
  empty,
  threadFor,
  openThread,
  focused,
  pendingState,
  onRetry,
  onDiscard,
  stamp,
  jumpShortcut = false,
}: TimelineProps) {
  const timeFormat = useMemo(
    () => intl.DateTimeFormat(strings.language, { hour: "numeric", minute: "2-digit" }),
    [strings.language],
  );
  const dayFormat = useMemo(
    () => intl.DateTimeFormat(strings.language, { weekday: "long", month: "long", day: "numeric" }),
    [strings.language],
  );
  const sized = useMemo(
    () => {
      // A reverse loop, not findLastIndex: the webviews lib target is below es2023.
      let latestMessage = -1;
      for (let index = rows.length - 1; index >= 0; index -= 1) {
        if (rows[index]!.kind === "message") {
          latestMessage = index;
          break;
        }
      }
      return rows.map((row, index) => ({
        key: row.key,
        estimate: estimate(row),
        unread: row.kind === "message" && row.message.author !== me,
        latest: index === latestMessage,
      }));
    },
    [rows, me],
  );
  // Destructured: `scroller` alone is the ref; the rest are plain render values.
  const { items, total, scroller, measure, onScroll, behind, unreadCount, jumpToLatest } = useTimelineWindow(
    sized,
    conversation,
    highlight,
  );
  useKeepInView(scroller, focused);
  useEffect(() => {
    if (!jumpShortcut) return undefined;
    const listener = () => jumpToLatest();
    window.addEventListener(HOME_JUMP_TO_LATEST, listener);
    return () => window.removeEventListener(HOME_JUMP_TO_LATEST, listener);
  }, [jumpShortcut, jumpToLatest]);
  if (rows.length === 0)
    return <div className={`hc-timeline-empty ${className ?? ""}`}>{empty ?? strings.t("timeline.empty")}</div>;
  return (
    <div className={`hc-timeline-frame ${className ?? ""}`} data-timeline-behind={behind || undefined}>
      {loadingOlder && <div className="hc-older">{strings.t("timeline.loadingOlder")}</div>}
      <button
        type="button"
        className="hc-jump-latest"
        data-shown={behind ? "" : undefined}
        aria-label={
          unreadCount > 0 ? strings.format("unread.messages", String(unreadCount)) : strings.t("timeline.new")
        }
        title={strings.t("timeline.new")}
        tabIndex={behind ? 0 : -1}
        inert={!behind}
        onClick={jumpToLatest}
      >
        <HomeIconDown />
        {unreadCount > 0 && (
          <span className="hc-jump-latest-count">{unreadCount > 999 ? "999+" : unreadCount}</span>
        )}
      </button>
      <div
        ref={scroller}
        className="hc-timeline"
        // WEB-SWAP: it opens at its end, so a reload waits only while it is scrolled up (webSwap.ts).
        {...{ [WEB_SWAP_KEPT_SCROLL]: "end" }}
        onScroll={() => {
          if (onScroll()) onLoadOlder();
        }}
        role="log"
        aria-live="polite"
        {...{ [SHOWN_SCROLLER_ATTRIBUTE]: "" }}
      >
        <div className="hc-timeline-space" style={{ height: total }}>
          {/* visible-only-ok: `items` is the virtualizer's window (getVirtualItems), not the channel's messages. */}
          {items.map((item) => {
            const row = rows[item.index]!;
            return (
              <div
                key={item.key}
                data-key={item.key}
                ref={measure}
                className="hc-timeline-row"
                style={{ transform: `translateY(${item.start}px)` }}
              >
                {row.kind === "day" ? (
                  <div className="lg-day">
                    <span>{dayLabel(row.at, strings, dayFormat)}</span>
                  </div>
                ) : row.kind === "new" ? (
                  <div className="hc-new-line">
                    <span>{strings.t("timeline.new")}</span>
                  </div>
                ) : row.kind === "replies" ? (
                  <div className="hc-replies-line">
                    <span>
                      {row.count === 1
                        ? strings.t("thread.replies.one")
                        : strings.format("thread.replies.many", String(row.count))}
                    </span>
                  </div>
                ) : row.kind === "draft" ? (
                  <DraftRow draft={row.draft} head={row.head} people={people} strings={strings} />
                ) : row.thread && threadFor && onOpenThread && stamp ? (
                  <ThreadRow
                    thread={threadFor(row.message)}
                    summary={row.thread}
                    people={people}
                    strings={strings}
                    stamp={stamp}
                    open={openThread === row.message.id}
                    focused={focused === row.message.id}
                    highlighted={highlight === row.message.id}
                    onOpen={() => onOpenThread(row.message.id)}
                  />
                ) : (
                  <MessageRow
                    message={row.message}
                    head={row.head}
                    people={people}
                    me={me}
                    strings={strings}
                    timeFormat={timeFormat}
                    editing={row.message.id === editing}
                    onOpenThread={onOpenThread}
                    onReact={onReact}
                    onEditStart={onEditStart}
                    onEditEnd={onEditEnd}
                    onEdit={onEdit}
                    onRetract={onRetract}
                    onReply={onReply}
                    onCopyLink={onCopyLink}
                    depth={row.depth}
                    parent={row.parent}
                    highlighted={row.message.id === highlight}
                    focused={row.message.id === focused}
                    {...pendingProps(row.message, pendingState, onRetry, onDiscard)}
                  />
                )}
              </div>
            );
          })}
        </div>
      </div>
    </div>
  );
}

function HomeIconDown() {
  return (
    <svg className="hc-jump-latest-arrow" width="16" height="16" viewBox="0 0 20 20" fill="none" aria-hidden="true">
      <path
        d="M4 7.5 10 13.5l6-6"
        stroke="currentColor"
        strokeWidth="1.7"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function dayLabel(at: number, strings: Strings, format: Intl.DateTimeFormat): string {
  const day = new Date(at);
  const today = new Date();
  const yesterday = new Date(today.getFullYear(), today.getMonth(), today.getDate() - 1);
  const same = (a: Date, b: Date) =>
    a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
  if (same(day, today)) return strings.t("day.today");
  if (same(day, yesterday)) return strings.t("day.yesterday");
  return format.format(day);
}

function pendingProps(
  message: HomeMessage,
  state: TimelineProps["pendingState"],
  onRetry: TimelineProps["onRetry"],
  onDiscard: TimelineProps["onDiscard"],
) {
  if (!message.id.startsWith(PENDING_PREFIX) || !state) return {};
  const key = message.id.slice(PENDING_PREFIX.length);
  return {
    pending: state(key) ?? "sending",
    onRetry: () => onRetry?.(key),
    onDiscard: () => onDiscard?.(key),
  };
}
