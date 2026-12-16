import React from "react";

/// The saved-history handoff marker lives in the composer footer, where it cannot cover transcript text.
/// The root `data-chat-load` phase controls its opacity in composerHistoryLoad.css.
export function ComposerHistoryLoadDot() {
  return <span className="acpmux-composer-history-load-dot" aria-hidden="true" />;
}
