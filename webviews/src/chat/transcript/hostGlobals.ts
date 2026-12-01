// The page-side action table the chat transcript calls before it posts to the app (callNative.ts).
// The acpmux agent pane installed it; the pane is gone, so nothing installs it now and every call
// falls through to the app's message handler.
// TODO(engine): the cmux engine connection (lane E) installs its page actions here, or the callers
// move to an injected client.

export type HostAction = (params: Record<string, unknown>) => Promise<unknown>;

declare global {
  interface Window {
    cmuxAcpmuxActions?: Record<string, HostAction>;
  }
}
