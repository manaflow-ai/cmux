// What a chat's agent references open (Leo, 2026-12-12: "can we have a more canonical
// representation/reference schema for helpers and such in acpmux/cmux so it's less weird in
// conjunction with the gihub linking?"). A reply names a helper as `helper:<slug>`, a chat as
// `session:<slug>` and a background task as `bg:<slug>` (cmux-github-refs agent_refs.rs, the one
// grammar acpmux, the hooks and this linker share); a bare id the agent still writes (Claude's
// `a1400c2518e8625cc`) names its helper too. Each resolves against the open chat's own helpers and
// started chats, never another chat's: what nobody here has stays quiet text, never a GitHub link.
import { createContext, useContext } from "react";
import { agentSlug, type AgentRefKind } from "../../../githubRefsStore";
import type { Subagent } from "../subagents/subagentFold";
import type { StartedSession } from "../started/startedSessions";

/** An agent a reference names: its title (the chip's tooltip) and how to open it. */
export type AgentTarget = { kind: AgentRefKind; title: string; open(): void };

export type AgentRefs = {
  /** The agent `kind:slug` names, if this chat has it. */
  resolve(kind: AgentRefKind, slug: string): AgentTarget | undefined;
  /** The helper or chat a bare id (`a1400c2518e8625cc`, a 7+ prefix of one) names, if any. */
  byId(id: string): AgentTarget | undefined;
};

export const NO_AGENT_REFS: AgentRefs = { resolve: () => undefined, byId: () => undefined };
export const AgentRefsContext = createContext<AgentRefs>(NO_AGENT_REFS);
export const useAgentRefs = () => useContext(AgentRefsContext);

/** The shortest bare id that names an agent: git's shortest SHA, so the two never disagree on length. */
const MIN_ID = 7;

/** The references `helpers` (this chat's subagents) and `started` (the chats it started) answer. */
export function agentRefs(
  helpers: readonly Pick<Subagent, "id" | "name" | "task" | "agentId">[],
  started: readonly Pick<StartedSession, "sessionId" | "title" | "subsession">[],
  open: { helper(id: string): void; session(sessionId: string): void },
): AgentRefs {
  if (!helpers.length && !started.length) return NO_AGENT_REFS;
  const bySlug = new Map<string, AgentTarget | null>();
  const ids: [string, AgentTarget][] = [];
  // Two agents with one slug: which one is meant is not known, so neither links.
  const name = (key: string, target: AgentTarget) => bySlug.set(key, bySlug.has(key) ? null : target);
  for (const helper of helpers) {
    const title = helper.name || helper.task || helper.id;
    const target: AgentTarget = { kind: "helper", title, open: () => open.helper(helper.id) };
    const slug = agentSlug(title);
    if (slug) name(`helper:${slug}`, target);
    for (const id of [helper.agentId, helper.id]) {
      if (id && id.length >= MIN_ID) {
        name(`helper:${agentSlug(id)}`, target);
        ids.push([id.toLowerCase(), target]);
      }
    }
  }
  for (const child of started) {
    const target: AgentTarget = {
      kind: "session",
      title: child.title,
      open: () => open.session(child.sessionId),
    };
    const slug = agentSlug(child.title);
    for (const kind of child.subsession ? (["session", "helper"] as const) : (["session"] as const)) {
      if (slug) name(`${kind}:${slug}`, target);
      name(`${kind}:${agentSlug(child.sessionId)}`, target);
    }
    ids.push([child.sessionId.toLowerCase(), target]);
  }
  return {
    resolve: (kind, slug) => bySlug.get(`${kind}:${slug}`) ?? undefined,
    byId: (id) => {
      const lower = id.toLowerCase();
      if (lower.length < MIN_ID) return undefined;
      const hits = ids.filter(([full]) => full.startsWith(lower));
      return hits.length && hits.every(([, target]) => target === hits[0]![1]) ? hits[0]![1] : undefined;
    },
  };
}
