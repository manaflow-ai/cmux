// A block's lines coloured as its card on the page is, by the pane's worker pool and under the card's own cache key,
// with no card mounted. Loaded at the app's first ask (ink.ts), so the rows alone load none of Pierre.
import {
  getFiletypeFromFileName,
  getSingularPatch,
  type DiffRendererInstance,
  type FileRendererInstance,
  type ThemedDiffResult,
  type ThemedFileResult,
} from "@pierre/diffs";
import { codeCacheKey } from "../conversation/codeCacheKey";
import { paneHighlightPool, type HighlightLineDiffType } from "../conversation/highlightPool";
import { highlightWorkerFailed } from "../conversation/highlightWorkerState";
import { isHighlighted } from "../shikiLanguages";

/** A line as Shiki read it: its words in elements with their colours as CSS variables. */
export type Coloured = ThemedFileResult["code"][number] | undefined;
type Pool = NonNullable<ReturnType<typeof paneHighlightPool>>;

/** What the pool answers: a card, or one ask of the app's. */
type Asker<Result> = {
  readonly __id: string;
  onHighlightSuccess: (item: unknown, result: Result) => void;
  onHighlightError: () => void;
};

let jobs = 0;

/** What `start` has the pool answer; undefined for no answer, or once `signal` ends the wait for one. */
const answer = <Result>(
  pool: Pool,
  signal: AbortSignal,
  start: (asker: Asker<Result>) => void,
) =>
  new Promise<Result | undefined>((done) => {
    jobs += 1;
    const asker = {
      __id: `metal-ink-${jobs}`,
      onHighlightSuccess: (_item: unknown, result: Result) => done(result),
      onHighlightError: () => done(undefined),
    };
    const stop = () => {
      done(undefined);
      pool.cleanUpTasks(asker as unknown as FileRendererInstance & DiffRendererInstance);
    };
    signal.addEventListener("abort", stop, { once: true });
    start(asker);
  });

function poolFor(kind: HighlightLineDiffType, lang: string): Pool | undefined {
  if (!isHighlighted(lang) || highlightWorkerFailed()) return undefined;
  const pool = paneHighlightPool(kind, lang);
  return pool?.isWorkingPool() ? pool : undefined;
}

/** The lines of a fence (usePierreCode.ts); undefined when they are drawn plain. */
export async function colourCode(code: string, lang: string, signal: AbortSignal): Promise<Coloured[] | undefined> {
  const pool = poolFor("word-alt", lang);
  if (!pool) return undefined;
  const file = { name: "metal-ink", contents: code, lang: lang as never, cacheKey: codeCacheKey(code, lang) };
  const result =
    pool.getFileResultCache(file)?.result ??
    (await answer<ThemedFileResult>(pool, signal, (asker) => pool.highlightFileAST(asker, file)));
  return result?.code;
}

/** The changed and unchanged lines of `text`, one patch for each edit of a file (EditDiffHunks.tsx), in its order. */
export async function colourPatches(text: string, signal: AbortSignal): Promise<Coloured[] | undefined> {
  const name = /^(?:--- a|\+\+\+ b)\/(.*)$/m.exec(text)?.[1] ?? "";
  const lang = getFiletypeFromFileName(name);
  const pool = poolFor("none", lang);
  if (!pool) return undefined;
  const read = async (patch: string) => {
    const from = patch.indexOf("\n@@ ") + 1;
    // An edit that changed no line.
    if (from === 0) return [];
    const diff = { ...getSingularPatch(patch), cacheKey: `diff:${codeCacheKey(patch, lang)}` };
    const result =
      pool.getDiffResultCache(diff)?.result ??
      (await answer<ThemedDiffResult>(pool, signal, (asker) => pool.highlightDiffAST(asker, diff)));
    return inOrder(patch.slice(from), result?.code);
  };
  return (await Promise.all(text.split(/^(?=diff --git )/m).map(read))).flat();
}

/** The lines of `hunks`, each from its side's tree: an unchanged line is in both. */
function inOrder(hunks: string, sides: ThemedDiffResult["code"] | undefined): Coloured[] {
  const lines: Coloured[] = [];
  let removed = 0;
  let added = 0;
  for (const line of hunks.split("\n")) {
    const mark = line[0];
    if (mark === "-") lines.push(sides?.deletionLines[removed++]);
    else if (mark === "+") lines.push(sides?.additionLines[added++]);
    else if (mark === " ") {
      lines.push(sides?.additionLines[added++]);
      removed += 1;
    }
  }
  return lines;
}
