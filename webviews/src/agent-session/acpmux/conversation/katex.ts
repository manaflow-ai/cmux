// KaTeX with its stylesheet and its fonts, loaded once by the first equation: one the page draws (Math.tsx), or one it reads
// for the app's Metal transcript (metalRows/equations.ts).
import { installMathCopy } from "./mathCopy";
import type { KaTeX } from "./mathModel";

let katex: KaTeX | null = null;
const listeners = new Set<() => void>();
let loading: Promise<void> | null = null;

/** KaTeX once its chunk has run. */
export const loadedKaTeX = (): KaTeX | null => katex;

export function loadKaTeX(): Promise<void> {
  loading ??= Promise.all([import("katex"), import("./katexStyle")])
    .then(([module]) => {
      katex = module.default;
      installMathCopy();
      for (const listener of listeners) listener();
    })
    .catch(() => {
      // A chunk that failed to load is fetched again by the next equation drawn.
      loading = null;
    });
  return loading;
}

/** Loads it, and runs `listener` once it is there. */
export function subscribeKaTeX(listener: () => void): () => void {
  void loadKaTeX();
  listeners.add(listener);
  return () => listeners.delete(listener);
}
