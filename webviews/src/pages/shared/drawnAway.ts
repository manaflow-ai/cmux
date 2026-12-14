// A page the host keeps drawn out of sight (AgentPageDrawnParking.swift: a chat tab the pane stopped
// showing waits drawn off screen, so the switch back shows its last frame at once) reads "hidden":
// PageWebView+DrawnAway.swift's script makes `document.visibilityState` answer "hidden" and fires
// `visibilitychange`, so unread turns, animations and question keys act as for any hidden page. The
// engine still draws it, though, and the pane takes back whatever it last drew.
//
// So work that empties what the page draws while it is hidden (the transcript letting go of its rows,
// VirtualTranscript.tsx HIDDEN RELEASE; a grown page rebuilding its document, hiddenRebuild.ts) must wait
// for the engine itself to stop drawing it. Before, the parked chat let go of its rows and kept drawing:
// its last frame was the wallpaper and the composer over an empty transcript, the switch back showed that
// frame, then the rows came in once the host's "shown" script ran
// (https://github.com/manaflow-ai/cmux/issues/66573).

type DrawnAwayWindow = Window & { __cmuxDrawnAway?: { away?: boolean } };

/// The engine's own visibility, under the host's drawn-away answer.
function engineVisibility(doc: Document): DocumentVisibilityState | undefined {
  const view = doc.defaultView as (Window & typeof globalThis) | null;
  const getter = view && Object.getOwnPropertyDescriptor(view.Document.prototype, "visibilityState")?.get;
  return getter ? (getter.call(doc) as DocumentVisibilityState) : undefined;
}

/// Whether the host marked this page drawn away (hidden to its reader) while the engine still draws it.
export function drawnAway(doc: Document): boolean {
  const away = (doc.defaultView as DrawnAwayWindow | null)?.__cmuxDrawnAway?.away === true;
  return away && engineVisibility(doc) !== "hidden";
}

/// Whether what this page draws can be seen now or the moment its pane takes it back: it is shown, or
/// drawn away. A page this says false of draws no frame until it is shown again.
export function pageDrawn(doc: Document): boolean {
  return doc.visibilityState !== "hidden" || drawnAway(doc);
}
