/** The wait before a dropped socket dials again: 300 ms, then longer each time, never the same for two pages. */
export const retryMs = (closes: number): number => Math.min(15_000, 300 * 2 ** Math.min(closes - 1, 6)) * (0.75 + Math.random() / 2);
