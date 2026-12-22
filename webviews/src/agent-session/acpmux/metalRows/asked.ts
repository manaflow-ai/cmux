// Whether the app asks for this transcript's drawn rows (its Metal transcript is on, in a DEBUG or
// bench build): `data-metal-rows="page"` on the document, which the app sets before the page loads or
// while it runs, then sends `cmux-metal-rows`. The same event with a detail is a press in the app.
export const METAL_ROWS_EVENT = "cmux-metal-rows";

export type MetalPress = { id: string; action: string };

export const metalRowsAsked = (): boolean => globalThis.document?.documentElement.dataset.metalRows === "page";

export function subscribeMetalRows(listener: () => void): () => void {
  window.addEventListener(METAL_ROWS_EVENT, listener);
  return () => window.removeEventListener(METAL_ROWS_EVENT, listener);
}

export function onMetalPress(run: (press: MetalPress) => void): () => void {
  const listener = (event: Event) => {
    const detail = (event as CustomEvent<unknown>).detail as Partial<MetalPress> | null | undefined;
    if (typeof detail?.id === "string" && typeof detail.action === "string")
      run({ id: detail.id, action: detail.action });
  };
  window.addEventListener(METAL_ROWS_EVENT, listener);
  return () => window.removeEventListener(METAL_ROWS_EVENT, listener);
}
