// Whether the app asks for this transcript's drawn rows (its Metal transcript is on, in a DEBUG or
// bench build): `data-metal-rows="page"` on the document, which the app sets before the page loads or
// while it runs, then sends `cmux-metal-rows`; `"page md"` when it draws a reply's parsed Markdown
// (md/schema.ts), else a reply is its source. The same event with a detail is a press in the app, `{id, action}`,
// or where its reader is, `{following}`.
export const METAL_ROWS_EVENT = "cmux-metal-rows";

export type MetalPress = { id: string; action: string };

const asked = (): string[] => globalThis.document?.documentElement.dataset.metalRows?.split(" ") ?? [];

export const metalRowsAsked = (): boolean => asked().includes("page");
export const metalMarkdownAsked = (): boolean => asked().includes("md");

let following: boolean | undefined;
const hear = (event: Event) => {
  const said = ((event as CustomEvent<unknown>).detail as { following?: unknown } | null | undefined)?.following;
  if (typeof said === "boolean") following = said;
};

/// Whether the app's transcript is at the chat's end and stays there; undefined until the app says.
export const appFollowing = (): boolean | undefined => following;

export function subscribeMetalRows(listener: () => void): () => void {
  // Adding it again is nothing: it is one function, heard before every listener after it.
  window.addEventListener(METAL_ROWS_EVENT, hear);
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
