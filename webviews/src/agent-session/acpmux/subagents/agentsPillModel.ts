import type { Subagent } from "./subagentFold";

/// A section's agents in its order, each nested agent moved right under the agent that spawned it
/// when that one is in the section too, with how deep it then sits. An agent whose parent is in
/// another section, or unknown, stays at the top level.
export function nestAgents(agents: readonly Subagent[]): { agent: Subagent; depth: number }[] {
  const len = agents.length;
  if (len === 0) return [];
  if (len === 1) return [{ agent: agents[0]!, depth: 0 }];
  const ids = new Set<string>();
  for (let i = 0; i < len; i += 1) ids.add(agents[i]!.id);
  const under = new Map<string | null, Subagent[]>();
  for (let i = 0; i < len; i += 1) {
    const agent = agents[i]!;
    const parent = agent.parent !== null && ids.has(agent.parent) ? agent.parent : null;
    const siblings = under.get(parent);
    if (siblings) siblings.push(agent);
    else under.set(parent, [agent]);
  }
  const rows: { agent: Subagent; depth: number }[] = [];
  const placed = new Set<string>();
  const visit = (parent: string | null, depth: number) => {
    const children = under.get(parent);
    if (!children) return;
    for (let i = 0; i < children.length; i += 1) {
      const agent = children[i]!;
      if (placed.has(agent.id)) continue;
      placed.add(agent.id);
      rows.push({ agent, depth });
      visit(agent.id, depth + 1);
    }
  };
  visit(null, 0);
  // A parent loop never reaches the top level: list those agents flat rather than drop them.
  if (placed.size < len) {
    for (let i = 0; i < len; i += 1) {
      const agent = agents[i]!;
      if (!placed.has(agent.id)) rows.push({ agent, depth: 0 });
    }
  }
  return rows;
}
