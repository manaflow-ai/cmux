/// What bench/update-one.bench.ts waits for before it measures a surface: an element the pane draws
/// once that surface is up. A selector the pane stopped drawing times the whole bench out with no
/// row (2026-11-23 to 11-29: the new chat lost its home lists in #50569 and the bench still waited
/// for their inbox), so test/bench-update-one-surfaces.test.ts renders each against the product.
export type UpdateOneSurface = "home" | "chat";

export const UPDATE_ONE_READY: Record<UpdateOneSurface, string> = {
  /// A new chat: the plain new chat (EmptyState.tsx), the only screen a chat with no turns draws.
  home: "[data-plain-new-chat]",
  /// An open chat: the transcript's scroller (VirtualTranscript.tsx).
  chat: ".acpmux-scroll",
};
