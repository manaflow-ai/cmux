/// A transcript range includes both ends. Only Copy needs the IDs of unmounted rows.
export function transcriptSelection(bounds: { first: number; last: number } | undefined) {
  return {
    has: (index: number) => !!bounds && index >= bounds.first && index <= bounds.last,
    copyIds(rows: readonly { id: string }[], index: number): string[] {
      if (!bounds) return [rows[index]!.id];
      const ids: string[] = [];
      for (let at = bounds.first; at <= bounds.last; at++) ids.push(rows[at]!.id);
      return ids;
    },
  };
}
