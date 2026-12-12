// An agent reference in a reply (agentRefsModel.ts): a chip that opens the helper or chat it names,
// drawn as a started chat's name is (started/startedSessions.css). One this chat has none of stays
// quiet text in the SHA's look, linked to nothing.
import type { AgentRefKind } from "../../../githubRefsStore";
import { useAgentRefs, type AgentTarget } from "./agentRefsModel";

function Chip({ target, text }: { target: AgentTarget; text: string }) {
  return (
    <button
      type="button"
      className="acpmux-started-chip cv-agent-ref"
      data-agent-ref={target.kind}
      title={target.title}
      onClick={target.open}
    >
      {text}
    </button>
  );
}

/** `helper:<slug>`, `session:<slug>`, `bg:<slug>`. */
export function AgentRefChip({ kind, slug, text }: { kind: AgentRefKind; slug: string; text: string }) {
  const target = useAgentRefs().resolve(kind, slug);
  return target ? (
    <Chip target={target} text={text} />
  ) : (
    <span className="cv-sha cv-agent-ref" data-agent-ref={kind}>
      {text}
    </span>
  );
}

/** A bare hex run an agent's message wrote: its helper's chip when it is one of this chat's
 *  helpers' ids, else the commit link (`href`) or quiet text it would have been. */
/// `plain`: a reply's loose hex that names no helper here stays the plain text it was written as.
export function HexId({ id, text, href, plain = false }: { id: string; text: string; href: string; plain?: boolean }) {
  const target = useAgentRefs().byId(id);
  if (target) return <Chip target={target} text={text} />;
  if (plain && !href) return text;
  return href ? (
    <a className="cv-sha" href={href} rel="noreferrer">
      {text}
    </a>
  ) : (
    <span className="cv-sha">{text}</span>
  );
}
