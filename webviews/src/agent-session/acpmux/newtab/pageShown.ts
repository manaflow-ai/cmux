/// Whether a pane born as a New Tab draws the New Tab page rather than the chat view.
///
/// The page stands in while the pane has no chat: no session, or one still being picked, and no rows.
/// A harness switch the chat view is showing (a model of another family picked in the composer) is not
/// "no chat": `applySwitch` blanks the snapshot's session and rows until the new session attaches, and
/// reading that as an empty pane swapped the New Tab page in, then rebuilt the chat view fresh when the
/// session came (App `chatViewMount`), so the composer unloaded and its draft was lost (Leo 2026-12-08:
/// "the composer and new tab page keeps unloading when i pick between different model families").
export type NewTabPageInputs = {
  hasNewTab: boolean;
  hasSandboxView: boolean;
  sandboxDraftMoved: boolean;
  /// The New Tab visit a Cloud start left, and this visit's generation.
  leftCloudPage: boolean;
  /// A start from this visit's page owns the screen until it is accepted.
  startedFromPage: boolean;
  selectionPending: boolean;
  sessionId: string | undefined;
  rowCount: number;
  /// The chat view showed on the last render.
  chatViewShown: boolean;
  /// A harness switch the pane draws (`SwitchView.intent.shown`) is in flight.
  shownSwitch: boolean;
  handshaken: boolean;
  hostError: boolean;
};

export function newTabPageShown(inputs: NewTabPageInputs): boolean {
  if (!inputs.hasNewTab || inputs.hasSandboxView || inputs.sandboxDraftMoved || inputs.leftCloudPage) return false;
  if (!inputs.handshaken && inputs.hostError) return false;
  if (inputs.startedFromPage) return true;
  const noChat = (inputs.selectionPending || !inputs.sessionId) && inputs.rowCount === 0;
  // The chat on screen is moving to another harness: it stays the chat view.
  return noChat && !(inputs.chatViewShown && inputs.shownSwitch);
}
