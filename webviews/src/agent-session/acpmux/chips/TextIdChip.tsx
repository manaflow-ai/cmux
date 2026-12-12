// A hex word or an agent name in a reply, drawn as what the chat's known ids say it is (Rust
// cmux-github-refs `ids.rs`, githubRefsStore.ts `textIds`): a commit links to GitHub, a helper or
// session the chat's tool results named is an agent chip that opens it, and anything else is text.
// Leo 2026-12-10, of "went to helper e1719a86" drawn as a GitHub commit: "this shouldn't be linked
// to the github then. linking to helpers maybe can be special? idk".
import { useContext, useEffect } from "react";
import { ReferenceScopeContext } from "../conversation/bareReferences";
import { textIds } from "../../../githubRefsStore";
import { GitHubMark } from "../conversation/icons";
import { UrlChip } from "./LinkChips";
import { Icon } from "../icons/Icon";
import { SubsessionContext } from "../subagents/subsessions";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import { resolveSessionRef, sessionRefsResolve, whenIdle } from "../conversation/sessionRefs";
import { useSessionRef } from "../conversation/sessionRefModel";
import { openSessionAttributes } from "../conversation/menuParts";
import { useSessionHover } from "../started/useSessionHover";

/// How much text before an id the store reads for the words that say what it is ("merged as").
const BEFORE = 48;

/// How an agent chip draws (AgentIdChip.gallery.tsx shows each): `glyph` (chosen) an agent mark
/// and the id in a quiet pill; `mono` the id alone in code type, dotted underline; `tag` the pill
/// tinted with the agent accent.
export type AgentIdLook = "glyph" | "mono" | "tag";

/// The id `written` at `start` in `text` as the chat reads it. `commitHref`: the commit link when
/// the store says commit but names no repository (the caller's, from the reply). `label`: what the
/// chip shows (a long SHA shortened). `quiet`: an agent message's SHA look (`cv-sha`).
export function TextIdChip({
  text,
  start,
  written,
  label,
  commitHref,
  quiet = false,
}: {
  text: string;
  start: number;
  written: string;
  label?: string;
  commitHref?: (repository?: string) => string | undefined;
  quiet?: boolean;
}) {
  const scope = useContext(ReferenceScopeContext);
  const from = Math.max(0, start - BEFORE);
  const window = text.slice(from, start) + written;
  const found = textIds(scope?.evidence.chat, window).find(
    (id) => id.start === start - from && id.end === window.length,
  );
  const shown = label ?? written;
  if (!found) return <>{written}</>;
  if (found.kind === "agent") return <AgentIdChip id={found.agent} label={written} />;
  const href = commitHref?.(found.repository);
  if (!href) return quiet ? <span className="cv-sha">{shown}</span> : <>{written}</>;
  if (quiet)
    return (
      <a className="cv-sha" href={href} rel="noreferrer">
        {shown}
      </a>
    );
  return (
    <UrlChip href={href} icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}>
      {shown}
    </UrlChip>
  );
}

/// A helper or session the chat named: a pill with the agent mark that opens it when the session
/// list or acpmux knows it (resolved once the page is idle, once per id for the page), and that
/// stays a quiet, unlinked pill when it does not (an in-process helper has no chat to open).
export function AgentIdChip({ id, label, look = "glyph" }: { id: string; label: string; look?: AgentIdLook }) {
  const subsessions = useContext(SubsessionContext);
  const readOnly = useTranscriptReadOnly();
  const open = subsessions?.openSender ?? subsessions?.open;
  const live = !readOnly && open !== undefined && sessionRefsResolve();
  const query = live ? id : undefined;
  const target = useSessionRef(query, true);
  const pending = query !== undefined && target === undefined;
  useEffect(() => (pending && query ? whenIdle(() => void resolveSessionRef(query)) : undefined), [pending, query]);
  const { trigger, card } = useSessionHover(target?.sessionId ?? "", open);
  const body = (
    <>
      {look !== "mono" && <Icon name="agent.chat" size={13} className="cv-agent-id__mark" />}
      <span className="cv-agent-id__text">{label}</span>
    </>
  );
  if (!target || !open)
    return (
      <span className="cv-agent-id" data-look={look} data-agent-id={id} title={id === label ? undefined : id}>
        {body}
      </span>
    );
  return (
    <>
      <button
        {...trigger}
        type="button"
        className="cv-agent-id is-open"
        data-look={look}
        data-agent-id={id}
        data-session-ref=""
        {...openSessionAttributes(target.sessionId, subsessions?.openSender !== undefined)}
        onClick={() => open(target.sessionId)}
      >
        {body}
      </button>
      {card}
    </>
  );
}
