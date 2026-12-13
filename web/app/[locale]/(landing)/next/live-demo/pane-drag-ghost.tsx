"use client";

import { GitHubMark, XMark } from "./brand-marks";
import type { ChatMessage } from "./interactive-data";
import { TabLeadingIcon } from "./pane-renderer";
import type { PaneTab } from "./pane-tree";

type Props = {
  tab: PaneTab;
  x: number;
  y: number;
};

const WELCOME_COLORS = [
  "#00d4ff",
  "#18b5fa",
  "#3096f5",
  "#4877f1",
  "#6058ef",
  "#6e49ee",
  "#7c3aed",
];

function formatAssistantText(msg: ChatMessage): string {
  const parts = [msg.text];
  if (msg.codeChip) parts.push(`Ran ${msg.codeChip}`);
  if (msg.afterChip) parts.push(msg.afterChip);
  return parts.join(" ").trim();
}

function pickPreviewPair(messages: ChatMessage[] | undefined): {
  user?: ChatMessage;
  assistant?: ChatMessage;
} {
  if (!messages || messages.length === 0) return {};
  let user: ChatMessage | undefined;
  let assistant: ChatMessage | undefined;
  for (let i = messages.length - 1; i >= 0; i -= 1) {
    const m = messages[i];
    if (!assistant && m.role === "assistant") assistant = m;
    else if (!user && m.role === "user") user = m;
    if (user && assistant) break;
  }
  return { user, assistant };
}

function TerminalGhostPreview({ tab }: { tab: PaneTab }) {
  if (tab.promptMode) {
    return (
      <div className="cm-ghost-mini-term">
        <span className="cm-ghost-tline dim">Last login: Tue Dec 8 18:58:41 on ttys000</span>
        <span className="cm-ghost-tline">
          <span className="cm-ghost-tprompt">dev@MacBook cmux % </span>
          {tab.typedCommand ?? ""}
          <span className="cm-ghost-tcursor" />
        </span>
      </div>
    );
  }
  return (
    <div className="cm-ghost-mini-term is-welcome">
      <span className="cm-ghost-tline">
        <span className="cm-ghost-tprompt">dev@MacBook cmux % </span>cmux welcome
      </span>
      <div className="cm-ghost-welcome-grid">
        <div className="cm-ghost-welcome-art">
          <span style={{ color: WELCOME_COLORS[0] }}>{"  ::"}</span>
          <span style={{ color: WELCOME_COLORS[1] }}>{"    ::::"}</span>
          <span style={{ color: WELCOME_COLORS[2] }}>{"      ::::::"}</span>
          <span style={{ color: WELCOME_COLORS[3] }}>{"        ::::::"}</span>
          <span style={{ color: WELCOME_COLORS[4] }}>{"      ::::::"}</span>
          <span style={{ color: WELCOME_COLORS[5] }}>{"    ::::"}</span>
          <span style={{ color: WELCOME_COLORS[6] }}>{"  ::"}</span>
        </div>
        <div className="cm-ghost-welcome-copy">
          <span className="cm-ghost-welcome-brand">
            <i style={{ color: WELCOME_COLORS[0] }}>c</i>
            <i style={{ color: WELCOME_COLORS[1] }}>m</i>
            <i style={{ color: WELCOME_COLORS[2] }}>u</i>
            <i style={{ color: WELCOME_COLORS[6] }}>x</i>
          </span>
          <span className="cm-ghost-welcome-sub">the open source terminal</span>
          <span className="cm-ghost-welcome-sub">built for coding agents</span>
        </div>
      </div>
      <div className="cm-ghost-welcome-links">
        <span><b>Docs</b><i>https://cmux.com/next/docs</i></span>
        <span><b>GitHub</b><i>https://github.com/manaflow-ai/cmux</i></span>
      </div>
      <span className="cm-ghost-tline">
        <span className="cm-ghost-tprompt">dev@MacBook cmux % </span>
        <span className="cm-ghost-tcursor" />
      </span>
    </div>
  );
}

function GitHubPrGhostPreview() {
  return (
    <div className="cm-ghost-mini-gh">
      <div className="cm-ghost-gh-top">
        <GitHubMark size={9} />
        <span>manaflow-ai / <b>cmux</b></span>
      </div>
      <div className="cm-ghost-gh-title">
        Atomic sliding-window quota checks in Redis pipeline <i>#418</i>
      </div>
      <div className="cm-ghost-gh-row">
        <span className="cm-ghost-open">Open</span>
        <span className="cm-ghost-gh-meta">lucas wants to merge 2 commits into main</span>
      </div>
      <div className="cm-ghost-card">
        <span className="cm-ghost-card-head"><b>lucas</b> commented 1 hour ago</span>
        <span className="cm-ghost-card-body">
          The sliding-window quota check ran zcount and zadd as separate Redis calls, letting
          concurrent workers exceed the burst limit.
        </span>
      </div>
    </div>
  );
}

function GitHubPullsGhostPreview() {
  const rows = [
    { num: "#418", title: "Atomic sliding-window quota checks", status: "open" },
    { num: "#415", title: "Idempotent Stripe webhook replay", status: "merged" },
    { num: "#412", title: "Banker's rounding for VAT invoices", status: "merged" },
  ];
  return (
    <div className="cm-ghost-mini-gh">
      <div className="cm-ghost-gh-top">
        <GitHubMark size={9} />
        <span>manaflow-ai / <b>cmux</b></span>
        <i className="cm-ghost-gh-count">1 Open · 3 Merged</i>
      </div>
      <div className="cm-ghost-pulls-list">
        {rows.map((r) => (
          <div key={r.num} className="cm-ghost-pulls-row">
            <span className={`cm-ghost-pr-dot ${r.status}`} />
            <span className="cm-ghost-pulls-title">{r.title}</span>
            <span className="cm-ghost-pulls-num">{r.num}</span>
          </div>
        ))}
      </div>
    </div>
  );
}

function XHomeGhostPreview() {
  return (
    <div className="cm-ghost-mini-x">
      <div className="cm-ghost-x-rail">
        <XMark size={9} />
        <span className="cm-ghost-x-dot on" />
        <span className="cm-ghost-x-dot" />
        <span className="cm-ghost-x-dot" />
      </div>
      <div className="cm-ghost-x-feed">
        <div className="cm-ghost-x-tabs">
          <span className="on">For you</span>
          <span>Following</span>
        </div>
        <div className="cm-ghost-x-post">
          <span className="cm-ghost-x-author"><b>cmux</b> @cmux · 2h</span>
          <span className="cm-ghost-x-text">
            Native Ghostty terminals, parallel agent chats, and Chromium tabs side by side in one
            Mac workspace.
          </span>
        </div>
        <div className="cm-ghost-x-post">
          <span className="cm-ghost-x-author"><b>Peter Steinberger</b> @steipete</span>
          <span className="cm-ghost-x-text">
            I&apos;m late to the party, but cmux is great. Current split: Codex Mac app for
            knowledge work; cmux + Codex CLI for coding.
          </span>
        </div>
      </div>
    </div>
  );
}

function BrowserGhostPreview({ tab }: { tab: PaneTab }) {
  const url =
    tab.browserUrl ??
    (tab.browserTab === "github-pr"
      ? "github.com/manaflow-ai/cmux/pull/418"
      : tab.browserTab === "x-home"
        ? "x.com"
        : "github.com/manaflow-ai/cmux/pulls");

  return (
    <div className="cm-ghost-browser-wrap">
      <div className="cm-ghost-omni">{url}</div>
      {tab.browserUrl ? (
        <div className="cm-ghost-url-card">
          <b>{tab.browserUrl}</b>
          <span>Open in cmux to browse live pages</span>
        </div>
      ) : tab.browserTab === "github-pr" ? (
        <GitHubPrGhostPreview />
      ) : tab.browserTab === "x-home" ? (
        <XHomeGhostPreview />
      ) : (
        <GitHubPullsGhostPreview />
      )}
    </div>
  );
}

function ChatGhostPreview({ tab }: { tab: PaneTab }) {
  const { user, assistant } = pickPreviewPair(tab.messages);
  return (
    <div className="cm-ghost-mini-chat">
      {user && <div className="cm-ghost-bubble-user">{user.text}</div>}
      {assistant?.workedLabel && (
        <div className="cm-ghost-worked">{assistant.workedLabel} ›</div>
      )}
      {assistant && (
        <div className="cm-ghost-reply">{formatAssistantText(assistant)}</div>
      )}
      <div className="cm-ghost-pill">+ Type / for commands</div>
    </div>
  );
}

function NewTabGhostPreview() {
  return (
    <div className="cm-ghost-mini-nt">
      <div className="cm-ghost-omni">Search or enter website name</div>
      <div className="cm-ghost-nt-body">
        <span className="cm-ghost-nt-meta">cmux · This Mac</span>
        <span className="cm-ghost-nt-box">Type a question, command, or URL</span>
      </div>
    </div>
  );
}

/**
 * cmux NEXT's TabDragGhostPanel at full cardness (TabDragGeometry.cardSize): a 264 pt glass card,
 * the tab drawn on the glass at its top-left 6 pt in, and the content thumbnail below it, 6 pt
 * from every edge, at the default 0.62 aspect. The pointer keeps its grab point on the tab.
 */
export function PaneDragGhost({ tab, x, y }: Props) {
  return (
    <div
      className="cm-drag-ghost"
      style={{ transform: `translate3d(${Math.round(x - 104)}px, ${Math.round(y - 20)}px, 0)` }}
      aria-hidden="true"
    >
      <div className="cm-drag-ghost-head">
        <TabLeadingIcon tab={tab} />
        <span className="cm-drag-ghost-title">{tab.title}</span>
      </div>

      <div className="cm-drag-ghost-body">
        {tab.kind === "browser" && <BrowserGhostPreview tab={tab} />}
        {tab.kind === "chat" && <ChatGhostPreview tab={tab} />}
        {tab.kind === "terminal" && <TerminalGhostPreview tab={tab} />}
        {tab.kind === "newtab" && <NewTabGhostPreview />}
      </div>
    </div>
  );
}
