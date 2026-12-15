/// Find visits non-overlapping matches in order. An end at a boundary belongs
/// to the preceding node, and the next start skips over any empty nodes.
export function joinedFindCursor<T extends { textContent: string | null }>(nodes: readonly T[]) {
  let index = 0;
  let start = 0;
  return (at: number, end: boolean): [T, number] => {
    while (index + 1 < nodes.length) {
      const next = start + (nodes[index]!.textContent?.length ?? 0);
      if (at < next || (end && at === next)) break;
      start = next;
      index++;
    }
    return [nodes[index]!, at - start];
  };
}
