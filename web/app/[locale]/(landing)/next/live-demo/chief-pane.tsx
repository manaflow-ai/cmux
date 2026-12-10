"use client";

import { useLayoutEffect, useRef, type ReactNode } from "react";
import { ArrowUp, Mic, Plus } from "./icons";

export type ChiefTable = {
  headers: [string, string, string];
  rows: [string, string, string][];
};

export type ChiefItem =
  | {
      id: string;
      kind: "incoming";
      avatar: "CH" | "CM";
      hideAvatar?: boolean;
      noTail?: boolean;
      senderLabel?: string;
      faded?: boolean;
      text?: string;
      linkText?: string;
      linkTargetWs?: string;
      afterLink?: string;
      bullets?: string[];
      table?: ChiefTable;
      footerText?: string;
    }
  | {
      id: string;
      kind: "outgoing";
      text: string;
      /** A screenshot sent with the message, drawn above its bubble. */
      attachment?: ReactNode;
      repliesLabel?: string;
      receipt?: string;
    }
  | {
      id: string;
      kind: "timestamp";
      label: string;
    }
  | {
      id: string;
      kind: "system";
      label: string;
    };

export const INITIAL_CHIEF_ITEMS: ChiefItem[] = [
  { id: "t-old", kind: "timestamp", label: "Yesterday 1:40 PM" },
  {
    id: "c0a",
    kind: "outgoing",
    text: "keep an eye on staging-eu deploys while I refactor the rate limiter",
    receipt: "Read 1:40 PM",
  },
  {
    id: "c0b",
    kind: "incoming",
    avatar: "CH",
    text: "Watching staging-eu and CI queues. I will ping you here if any migration or check fails.",
  },
  { id: "t0", kind: "timestamp", label: "Yesterday 4:12 PM" },
  {
    id: "c1",
    kind: "incoming",
    avatar: "CH",
    text: "Nightly CI failed on webkit-scroll.spec.ts. Started a read-only agent to bisect it.",
  },
  {
    id: "c2",
    kind: "outgoing",
    text: "can you also send a gemini agent to audit the checkout queries?",
  },
  {
    id: "c3",
    kind: "incoming",
    avatar: "CH",
    text: "On it. Running in ",
    linkText: "checkout-stripe-flow",
    linkTargetWs: "remove-chief-pets",
    afterLink: ". It profiles the Postgres plan and reports back here when done.",
  },
  { id: "t1", kind: "timestamp", label: "Yesterday 7:49 PM" },
  {
    id: "c5",
    kind: "incoming",
    avatar: "CM",
    senderLabel: "ci-bisect subagent",
    text: "Bisected webkit-scroll.spec.ts to commit 9f42a1b: sticky header height shifted by 1px on HiDPI displays. Opened a local fix branch and all 42 specs pass.",
  },
  {
    id: "c7",
    kind: "outgoing",
    text: "nice, hold off on pushing until Lucas reviews",
    receipt: "Read 7:49 PM",
  },
  {
    id: "c8",
    kind: "incoming",
    avatar: "CH",
    text: "Got it. Kept the branch local and marked it ready for Lucas to review.",
  },
  { id: "t2", kind: "timestamp", label: "Today 5:18 PM" },
  {
    id: "c9",
    kind: "outgoing",
    text: "what landed on main today?",
    repliesLabel: "2 Replies",
    receipt: "Read 5:19 PM",
  },
  {
    id: "c10",
    kind: "incoming",
    avatar: "CH",
    hideAvatar: true,
    noTail: true,
    text: "5 PRs merged into main today. All checks are green across API and web.",
  },
  {
    id: "c11",
    kind: "incoming",
    avatar: "CH",
    table: {
      headers: ["PR", "Merged", "Title"],
      rows: [
        ["#415", "17:12", "Idempotent Stripe webhook replay with advisory locks"],
        ["#412", "16:28", "Banker's rounding for multi-currency VAT invoices"],
        ["#409", "14:54", "Partial composite index on memberships(org_id)"],
        ["#406", "13:19", "Tighten bottom-sheet fling velocity threshold on iOS"],
        ["#403", "11:05", "Normalize Turborepo remote cache keys on PR branches"],
      ],
    },
  },
  {
    id: "c12",
    kind: "incoming",
    avatar: "CH",
    text: "PR #418 from Lucas is open with 14/14 checks green in ",
    linkText: "Fix rate limiter race",
    linkTargetWs: "greeting",
    afterLink: ". Say the word if you want an agent on anything else.",
  },
];

type Props = {
  items: ChiefItem[];
  typing: boolean;
  draft: string;
  onDraftChange: (text: string) => void;
  onSendMessage: (text: string) => void;
  onStopTyping?: () => void;
  onJumpToWorkspace: (wsId: string) => void;
  onUserInteract: () => void;
};

/** "Yesterday 1:40 PM" -> ["Yesterday", "1:40 PM"]: Home draws the day semibold and the time regular (RowDrawing.receiptParts). */
function splitCaption(label: string): [string, string] {
  const m = /^(.*?)\s*(\d{1,2}:\d{2}\s*[AP]M)$/.exec(label);
  return m ? [m[1], m[2]] : [label, ""];
}

function Caption({ label }: { label: string }) {
  const [bold, rest] = splitCaption(label);
  return (
    <>
      <b>{bold}</b>
      {rest ? ` ${rest}` : null}
    </>
  );
}

/**
 * Exact macOS Messages / cmux Chief hanging tail Bezier curves from CmuxMessagesLab BubblePath.tailPath.
 * ViewBox 0..16 x 0..9 maps (-16..-0, -3..+6) relative to the bubble's bottom corner.
 */
function ChiefBubbleTail({ outgoing }: { outgoing: boolean }) {
  return (
    <svg
      className={outgoing ? "cm-imsg-tail cm-imsg-tail-out" : "cm-imsg-tail cm-imsg-tail-in"}
      width="15"
      height="8.5"
      viewBox="0 0 16 9"
      fill="none"
      aria-hidden="true"
    >
      <path
        d={
          outgoing
            ? "M0 0L1.091 3C2.085 3.8 6.342 6.984 10.058 8.142C9.495 5.563 7.143 3 8.915 0.478Z"
            : "M0 0L0.363 3C1.929 3.761 6.015 7.248 10.011 8.335C9.418 5.299 6.98 3 9.641 0.481Z"
        }
        fill="currentColor"
      />
    </svg>
  );
}

/**
 * Pixel-matched cmux NEXT Chief iMessage-style view:
 * Centered CH avatar + Chief > pill | rich history scrolled to bottom on first frame |
 * structured table bubbles | grouped dark CH/CM bubbles with tails | outgoing Apple blue bubbles |
 * animated 3-dot typing indicator + stop square | zero-shift macOS Messages input bar.
 */
export function ChiefPane({
  items,
  typing,
  draft,
  onDraftChange,
  onSendMessage,
  onStopTyping,
  onJumpToWorkspace,
  onUserInteract,
}: Props) {
  const scrollRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);

  useLayoutEffect(() => {
    const el = scrollRef.current;
    if (el) el.scrollTop = el.scrollHeight;
  }, [items.length, typing]);

  const submit = () => {
    const trimmed = draft.trim();
    if (!trimmed) return;
    onUserInteract();
    onSendMessage(trimmed);
    inputRef.current?.focus({ preventScroll: true });
  };

  return (
    <section className="cm-pane cm-chief-pane" aria-label="Chief assistant">
      <div className="cm-chief-head">
        <span className="cm-chief-head-av" aria-hidden="true">
          CH
        </span>
        <span className="cm-chief-head-pill">
          <span>Chief</span>
          <svg width="8" height="8" viewBox="0 0 10 10" fill="none" aria-hidden="true" className="cm-chief-head-chev">
            <path
              d="M3.5 1.8 6.9 5 3.5 8.2"
              stroke="rgba(255, 255, 255, 0.42)"
              strokeWidth="1.6"
              strokeLinecap="round"
              strokeLinejoin="round"
            />
          </svg>
        </span>
      </div>

      <div ref={scrollRef} className="cm-chief-scroll">
        {items.map((item) => {
          if (item.kind === "timestamp") {
            return (
              <div key={item.id} className="cm-chief-ts">
                <Caption label={item.label} />
              </div>
            );
          }
          if (item.kind === "system") {
            return (
              <div key={item.id} className="cm-chief-sys">
                {item.label}
              </div>
            );
          }
          if (item.kind === "outgoing") {
            return (
              <div key={item.id} className="cm-chief-out-wrap">
                {item.attachment && <div className="cm-chief-attach">{item.attachment}</div>}
                <div className="cm-chief-bubble-out">
                  {item.text}
                  <ChiefBubbleTail outgoing />
                </div>
                {item.repliesLabel && <div className="cm-chief-replies">{item.repliesLabel}</div>}
                {item.receipt && (
                  <div className="cm-chief-receipt">
                    <Caption label={item.receipt} />
                  </div>
                )}
              </div>
            );
          }
          return (
            <div key={item.id} className={`cm-chief-in-row${item.faded ? " faded" : ""}${item.table ? " has-table" : ""}`}>
              {item.hideAvatar || item.table ? (
                <span className="cm-chief-av-spacer" aria-hidden="true" />
              ) : (
                <span className="cm-chief-av" aria-hidden="true">
                  {item.avatar}
                </span>
              )}
              <div className="cm-chief-in-col">
                {item.senderLabel && <div className="cm-chief-sender">{item.senderLabel}</div>}
                {item.table ? (
                  <div className="cm-chief-table-card">
                    <div className="cm-chief-table-head">
                      <span>{item.table.headers[0]}</span>
                      <span>{item.table.headers[1]}</span>
                      <span>{item.table.headers[2]}</span>
                    </div>
                    {item.table.rows.map((row) => (
                      <div key={row[0]} className="cm-chief-table-row">
                        <span className="cm-chief-t-num">{row[0]}</span>
                        <span className="cm-chief-t-time">{row[1]}</span>
                        <span className="cm-chief-t-title">{row[2]}</span>
                      </div>
                    ))}
                  </div>
                ) : (
                  <div className={`cm-chief-bubble-in${item.noTail ? " no-tail" : ""}`}>
                    {item.text && (
                      <p className="cm-chief-p">
                        {item.text}
                        {item.linkText && item.linkTargetWs && (
                          <button
                            type="button"
                            className="cm-chief-link"
                            data-tour={`chief-link-${item.linkTargetWs}`}
                            onClick={() => {
                              onUserInteract();
                              onJumpToWorkspace(item.linkTargetWs!);
                            }}
                          >
                            {item.linkText}
                          </button>
                        )}
                        {item.afterLink}
                      </p>
                    )}
                    {item.bullets && (
                      <ul className="cm-chief-ul">
                        {item.bullets.map((b, i) => (
                          <li key={i}>{b}</li>
                        ))}
                      </ul>
                    )}
                    {item.footerText && <p className="cm-chief-p cm-chief-p-gap">{item.footerText}</p>}
                    {!item.noTail && <ChiefBubbleTail outgoing={false} />}
                  </div>
                )}
              </div>
            </div>
          );
        })}

        {typing && (
          <div className="cm-chief-typing-row" aria-label="Chief is typing">
            <div className="cm-chief-typing-bubble">
              <span />
              <span />
              <span />
            </div>
          </div>
        )}
      </div>

      <form
        className="cm-chief-composer"
        onSubmit={(e) => {
          e.preventDefault();
          submit();
        }}
      >
        <button
          type="button"
          className="cm-chief-plus"
          aria-label="Attach context"
          onClick={() => {
            onUserInteract();
            inputRef.current?.focus({ preventScroll: true });
          }}
        >
          <Plus size={16} strokeWidth={1.7} />
        </button>

        <div
          className="cm-chief-pill"
          data-tour="chief-input"
          onMouseDown={(e) => {
            if (e.target !== inputRef.current) {
              e.preventDefault();
              inputRef.current?.focus({ preventScroll: true });
            }
          }}
        >
          <input
            ref={inputRef}
            type="text"
            value={draft}
            onChange={(e) => {
              onUserInteract();
              onDraftChange(e.target.value);
            }}
            placeholder="Message"
            className="cm-chief-input"
            aria-label="Message Chief"
            autoComplete="off"
          />
          {draft.trim() ? (
            <button
              type="submit"
              className="cm-chief-send"
              data-tour="chief-send"
              aria-label="Send message to Chief"
            >
              <ArrowUp size={12} strokeWidth={2.2} />
            </button>
          ) : (
            <span className="cm-chief-mic" aria-hidden="true">
              <Mic size={13} strokeWidth={1.8} />
            </span>
          )}
        </div>

        {typing ? (
          <button
            type="button"
            className="cm-chief-stop"
            aria-label="Stop Chief"
            onClick={() => {
              onUserInteract();
              onStopTyping?.();
            }}
          >
            <span className="cm-chief-stop-sq" aria-hidden="true" />
          </button>
        ) : (
          <span className="cm-chief-emoji" aria-hidden="true">
            <svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65">
              <circle cx="12" cy="12" r="9" />
              <path d="M8.5 14.4c1 1.6 2.2 2.2 3.5 2.2s2.5-.6 3.5-2.2" strokeLinecap="round" />
              <circle cx="9" cy="10" r="1" fill="currentColor" stroke="none" />
              <circle cx="15" cy="10" r="1" fill="currentColor" stroke="none" />
            </svg>
          </span>
        )}
      </form>
    </section>
  );
}
