// A session's status line (on a started chat's row, StartedSessionCard.tsx, and on its hover card),
// as Claude Code's PR rows read: the status first, its glyph and word in its colour (a running one
// the bare working spinner), then `· repo #N` in the dim colour, and every other pull request the
// chat opened on its own after it, never a "+N" count. Styled in startedSessions.css.
import { Icon } from "../icons/Icon";
import { NEEDS_YOU_ICON } from "../needsYou/NeedsYouMark";
import { useT, type StringKey } from "../i18n";
import { Spinner } from "../conversation/icons";
import type { SessionStatus, StartedPullRequests } from "./startedSessions";
import "./startedSessions.css";
import { pullRequestName } from "./sessionStatusLineModel";

/// Each status's word and glyph; running draws the bare working spinner instead.
const STATUS: Record<SessionStatus, { word: StringKey; glyph?: string }> = {
  waiting: { word: "home.needsInput", glyph: NEEDS_YOU_ICON },
  failed: { word: "subagents.state.failed", glyph: "status.error" },
  running: { word: "subagents.state.running" },
  unread: { word: "sidebar.markUnread", glyph: "status.dot" },
  done: { word: "subagents.state.completed", glyph: "status.complete" },
  ready: { word: "started.prReady", glyph: "git.pullrequest" },
  failing: { word: "started.checksFailed", glyph: "git.pullrequest" },
  open: { word: "header.prBadge.open", glyph: "git.pullrequest" },
  draft: { word: "header.prBadge.draft", glyph: "git.pullrequest" },
  merged: { word: "header.prBadge.merged", glyph: "git.pullrequest" },
  closed: { word: "header.prBadge.closed", glyph: "git.pullrequest" },
};

/// The status line. Without a status (a done chat on its row), only the pull request.
export function SessionStatusLine({
  status,
  pullRequests,
}: {
  status: SessionStatus | undefined;
  pullRequests?: StartedPullRequests | undefined;
}) {
  const t = useT();
  return (
    <span className="acpmux-session-status-line">
      {status && (
        <span className="acpmux-session-status" data-status={status}>
          {STATUS[status].glyph ? (
            <Icon name={STATUS[status].glyph!} size={12} />
          ) : (
            <Spinner size={12} className="acpmux-session-status-spinner" />
          )}
          {/* Running is the bare spinner, no word (Leo, 2026-11-23: "\"running\" doesn't need text"). */}
          {status === "running" ? (
            <span className="sr-only">{t(STATUS[status].word)}</span>
          ) : (
            <span>{t(STATUS[status].word)}</span>
          )}
        </span>
      )}
      {pullRequests && (
        <span className="acpmux-session-status-pr">
          <span>{pullRequestName(pullRequests)}</span>
          {pullRequests.others?.map((pr, index) => (
            // By place: a fork and its upstream can share `repo #N`.
            <span key={index} className="acpmux-session-status-pr-other">
              {pullRequestName(pr)}
            </span>
          ))}
        </span>
      )}
    </span>
  );
}
