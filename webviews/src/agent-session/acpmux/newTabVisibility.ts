export function shouldShowNewTab({
  hasNewTab,
  hasSandboxView,
  sandboxDraftMoved,
  cloudLeftPage,
  newTabGeneration,
  newTabStartPage,
  sessionSelectionState,
  sessionId,
  rowCount,
  deferredSwitch,
  handshaken,
  hostError,
}: {
  hasNewTab: boolean;
  hasSandboxView: boolean;
  sandboxDraftMoved: boolean;
  cloudLeftPage: number | undefined;
  newTabGeneration: number;
  newTabStartPage: number | undefined;
  sessionSelectionState: string | undefined;
  sessionId: string | undefined;
  rowCount: number;
  deferredSwitch: boolean;
  handshaken: boolean;
  hostError: unknown;
}): boolean {
  return (
    hasNewTab &&
    !hasSandboxView &&
    !sandboxDraftMoved &&
    cloudLeftPage !== newTabGeneration &&
    (newTabStartPage === newTabGeneration ||
      ((sessionSelectionState === "pending" || !sessionId) && rowCount === 0) ||
      deferredSwitch) &&
    (handshaken || hostError === undefined)
  );
}
