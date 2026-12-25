/// <reference types="bun" />
import { compareModuleVersions, type CutoffVerdict, type FileCutoffComparison } from "./hasher";

export interface TypedDepGraph {
  /** target -> modules that import target as a runtime value (import { x }, export * from, dynamic import, etc.) */
  reverseValueEdges: Map<string, Set<string>>;
  /** target -> modules that import target ONLY as a type (import type, export type) */
  reverseTypeEdges: Map<string, Set<string>>;
}

export interface EarlyCutoffPlan {
  comparisons: FileCutoffComparison[];
  /** Files where raw bytes differed, but semanticHash matched (0 runtime, 0 type impact). */
  semanticCutoffFiles: string[];
  /** Files where implementation changed, but interfaceHash matched (type-only & downstream typechecks cut off). */
  interfaceCutoffFiles: string[];
  /** Files whose public interfaceHash changed (full downstream invalidation). */
  interfaceChangedFiles: string[];
  /** Modules that must be re-tested at runtime (includes value dependents of implementation changes). */
  runtimeInvalidatedModules: string[];
  /** Modules whose typechecking / API surface must be re-verified (cuts off on unchanged interfaceHash). */
  typeInvalidatedModules: string[];
  /** Modules saved from invalidation compared to naive file-level transitive closure. */
  savedTypecheckModules: string[];
  /** Modules saved from runtime invalidation via semantic-cutoff or type-only edge cutoff. */
  savedRuntimeModules: string[];
}

function reverseClosure(seeds: Iterable<string>, edges: Map<string, Set<string>>): Set<string> {
  const visited = new Set<string>();
  const queue: string[] = [];
  for (const s of seeds) {
    if (!visited.has(s)) {
      visited.add(s);
      queue.push(s);
    }
  }
  let head = 0;
  while (head < queue.length) {
    const cur = queue[head++]!;
    const parents = edges.get(cur);
    if (!parents) continue;
    for (const p of parents) {
      if (!visited.has(p)) {
        visited.add(p);
        queue.push(p);
      }
    }
  }
  return visited;
}

function mergeReverseEdges(graph: TypedDepGraph): Map<string, Set<string>> {
  const merged = new Map<string, Set<string>>();
  for (const [k, set] of graph.reverseValueEdges) {
    merged.set(k, new Set(set));
  }
  for (const [k, set] of graph.reverseTypeEdges) {
    let target = merged.get(k);
    if (!target) {
      target = new Set<string>();
      merged.set(k, target);
    }
    for (const v of set) target.add(v);
  }
  return merged;
}

/**
 * Salsa / Build Systems à la Carte Early-Cutoff Propagator:
 *
 * 1. `unchanged` / `semantic-cutoff` -> 0 runtime invalidation, 0 type invalidation.
 * 2. `interface-cutoff` -> invalidates self + runtime value dependents (for tests),
 *    but EARLY-CUTS OFF:
 *      - all `import type` / `export type` dependents (zero runtime or type impact!)
 *      - all downstream typecheck/API-surface dependents (only the changed file itself needs typechecking!).
 * 3. `interface-changed` -> invalidates both value and type-only transitive dependents.
 */
export function computeEarlyCutoffPlan(
  edits: Array<{ filePath: string; beforeText: string; afterText: string }>,
  graph: TypedDepGraph,
): EarlyCutoffPlan {
  const comparisons: FileCutoffComparison[] = [];
  const semanticCutoffFiles: string[] = [];
  const interfaceCutoffFiles: string[] = [];
  const interfaceChangedFiles: string[] = [];

  for (const edit of edits) {
    const cmp = compareModuleVersions(edit.filePath, edit.beforeText, edit.afterText);
    comparisons.push(cmp);
    const verdict: CutoffVerdict = cmp.verdict;
    if (verdict === "semantic-cutoff") {
      semanticCutoffFiles.push(edit.filePath);
    } else if (verdict === "interface-cutoff") {
      interfaceCutoffFiles.push(edit.filePath);
    } else if (verdict === "interface-changed") {
      interfaceChangedFiles.push(edit.filePath);
    }
  }

  const allReverseEdges = mergeReverseEdges(graph);
  const allEdited = edits.map((e) => e.filePath);
  const naiveClosure = reverseClosure(allEdited, allReverseEdges);

  // Runtime invalidation:
  // - interface-changed files propagate across ALL edges (value + type, since type changes can break compilation of tests)
  // - interface-cutoff files propagate across VALUE edges on first hop, then all edges from those value dependents.
  const runtimeInvalidated = reverseClosure(interfaceChangedFiles, allReverseEdges);
  const valueSeeds = new Set<string>();
  for (const f of interfaceCutoffFiles) {
    runtimeInvalidated.add(f);
    const valParents = graph.reverseValueEdges.get(f);
    if (valParents) {
      for (const p of valParents) valueSeeds.add(p);
    }
  }
  for (const m of reverseClosure(valueSeeds, allReverseEdges)) {
    runtimeInvalidated.add(m);
  }

  // Typecheck / API-surface invalidation (Salsa early-cutoff):
  // - interface-changed files invalidate full transitive reverse closure
  // - interface-cutoff files invalidate ONLY themselves (their .d.ts / public surface is unchanged -> downstream early-cutoff!)
  // - semantic-cutoff files invalidate NOTHING (0 modules!)
  const typeInvalidated = reverseClosure(interfaceChangedFiles, allReverseEdges);
  for (const f of interfaceCutoffFiles) {
    typeInvalidated.add(f);
  }

  const savedTypecheckModules = [...naiveClosure].filter((m) => !typeInvalidated.has(m)).sort();
  const savedRuntimeModules = [...naiveClosure].filter((m) => !runtimeInvalidated.has(m)).sort();

  return {
    comparisons,
    semanticCutoffFiles: semanticCutoffFiles.sort(),
    interfaceCutoffFiles: interfaceCutoffFiles.sort(),
    interfaceChangedFiles: interfaceChangedFiles.sort(),
    runtimeInvalidatedModules: [...runtimeInvalidated].sort(),
    typeInvalidatedModules: [...typeInvalidated].sort(),
    savedTypecheckModules,
    savedRuntimeModules,
  };
}
