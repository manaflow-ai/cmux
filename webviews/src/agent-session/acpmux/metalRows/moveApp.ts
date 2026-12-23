// Metal only: the page's own transcript is out of sight under the app's and follows it (useAppReader.ts), so what still moves a
// transcript from the page (the prompt rail and its keys, a wheel or a scroll key over what the page draws) moves the app's. The
// row source takes the moves while the app alone draws the transcript (useAppMoves.ts); with none taken the page moves its own.
// It imports nothing: the list and the rail read it in every build.

/** The top of the page's row `rowId` goes `under` px below the view's. `ride`: over a glide when it is near, as the page rides
 * to a row it has drawn; else at once. `flash`: its bubble lights up for a moment (`highlightBubble`). */
export type RowMove = { rowId: string; under: number; ride?: "step" | "jump"; flash?: true };
/** The reader scrolls by `by` px, down for more of the chat's end; `glide`: eased, a notch of a mouse's wheel. */
export type ScrollMove = { by: number; glide?: true };
export type AppMove = RowMove | ScrollMove;

let taker: ((move: AppMove) => void) | undefined;

/** Has `take` make the moves until the stop it returns. */
export function takeMoves(take: (move: AppMove) => void): () => void {
  taker = take;
  return () => {
    if (taker === take) taker = undefined;
  };
}

/** Moves the app's transcript; false when the page's own is what the reader sees. */
export function moveApp(move: AppMove): boolean {
  taker?.(move);
  return taker !== undefined;
}
