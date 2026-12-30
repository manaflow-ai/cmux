// The summary's subagent order: build the parent index once, then walk it without rescanning
// all agents at each level. A malformed self-parent or cycle still leaves every agent visible.
// Source ranks and sibling order stay the summary's own (needs input first, then newest).
export type AgentLineage = { id: string; parent: string | null; startedAt: number };
type Ranked<T> = { agent: T; rank: number; index: number };

export function orderedSubagents<T extends AgentLineage>(
  agents: readonly T[],
  rank: (agent: T) => number,
): { agent: T; depth: number }[] {
  if (agents.length === 0) return [];
  const known = new Set<string>();
  for (let i = 0; i < agents.length; i += 1) known.add(agents[i]!.id);
  const children = new Map<string | null, Ranked<T>[]>();
  const nodes: Ranked<T>[] = [];
  for (let index = 0; index < agents.length; index += 1) {
    const agent = agents[index]!;
    const node = { agent, rank: rank(agent), index };
    nodes.push(node);
    const parent = agent.parent && agent.parent !== agent.id && known.has(agent.parent) ? agent.parent : null;
    const bucket = children.get(parent);
    if (bucket) bucket.push(node);
    else children.set(parent, [node]);
  }

  const compare = (a: Ranked<T>, b: Ranked<T>) =>
    a.rank - b.rank || b.agent.startedAt - a.agent.startedAt || a.index - b.index;
  for (const bucket of children.values()) {
    if (bucket.length > 1) bucket.sort(compare);
  }

  const out: { agent: T; depth: number }[] = [];
  const seen = new Set<string>();
  // Iterative preorder traverses a long delegation chain without growing the call stack.
  const append = (roots: readonly Ranked<T>[], depth: number) => {
    const stack: { node: Ranked<T>; depth: number }[] = [];
    for (let i = roots.length - 1; i >= 0; i--) stack.push({ node: roots[i]!, depth });
    while (stack.length) {
      const item = stack.pop()!;
      const agent = item.node.agent;
      if (seen.has(agent.id)) continue;
      seen.add(agent.id);
      out.push({ agent, depth: item.depth });
      const next = children.get(agent.id);
      if (next) {
        for (let i = next.length - 1; i >= 0; i--) stack.push({ node: next[i]!, depth: item.depth + 1 });
      }
    }
  };
  const roots = children.get(null);
  if (roots) append(roots, 0);
  // A parent cycle has no top-level member. Only sort and promote survivors when a cycle left
  // agents unseen (acyclic trees finish in one pass with zero extra sort).
  if (seen.size < known.size) {
    const remaining: Ranked<T>[] = [];
    for (let i = 0; i < nodes.length; i += 1) {
      const node = nodes[i]!;
      if (!seen.has(node.agent.id)) remaining.push(node);
    }
    if (remaining.length > 1) remaining.sort(compare);
    for (let i = 0; i < remaining.length; i += 1) {
      const node = remaining[i]!;
      if (!seen.has(node.agent.id)) append([node], 0);
    }
  }
  return out;
}
