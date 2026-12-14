import { Spinner } from "./conversation/Spinner";

/// A quiet handoff marker for the saved history copy. The phase lives on the document root so the
/// same markup can be captured with the chat and drawn in the snapshot's shadow tree.
export function ChatLoadCue() {
  return (
    <output className="acpmux-chat-load-cue" aria-live="polite">
      <Spinner size={12} loading />
      <span className="acpmux-chat-load-cue__label" data-phase="loading">
        Loading history…
      </span>
      <span className="acpmux-chat-load-cue__label" data-phase="loaded" aria-hidden="true">
        Loaded
      </span>
    </output>
  );
}
