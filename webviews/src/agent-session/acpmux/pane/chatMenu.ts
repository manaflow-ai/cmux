import type { Dispatch, RefObject, SetStateAction } from "react";
import { callNative } from "../callNative";
import type { HarnessTarget } from "../cmuxCommands";
import type { SaveDocument } from "../conversation/ArtifactPanel";
import { copyText } from "../conversation/clipboard";
import { switchForks } from "../conversation/messageMenu";
import type { TurnActions } from "../conversation/turnActions";
import type { AcpmuxDirectClient } from "../direct";
import type { HandoffStrings } from "../handoff/strings";
import type { archiveRow, markUnreadRow } from "../header/archiveRow";
import { chatDetailRow } from "../header/chatDetailRow";
import { guardedChatMenu, menuGroups, type ChatMenuItem } from "../header/chatHeaderToolsModel";
import { deleteChatRow } from "../header/chatRows";
import { copyRow } from "../header/copyRow";
import { forkMenuRows } from "../header/forkMenu";
import { wrapOutputRow } from "../header/transcriptViewRow";
import type { Translate } from "../i18n";
import { sessionLink } from "../links";
import type { AcpmuxSnapshot } from "../model";
import { hasNativeHost } from "../native";
import { shareRefused } from "../share/shareNudgeModel";

/// What AcpmuxPane's `chatMenu` reads from the pane (App.tsx builds it each time the menu is drawn).
export type ChatMenuDeps = {
  archive: ReturnType<typeof archiveRow>;
  canContinue: boolean;
  directClient: RefObject<AcpmuxDirectClient | undefined>;
  forkable: boolean;
  handoffLabels: HandoffStrings;
  handoffTargets: HarnessTarget[];
  ignoreFailure: (result: Promise<unknown>) => void;
  lastForkSeq: number | undefined;
  markUnread: ReturnType<typeof markUnreadRow>;
  quick: boolean;
  requestDelete: () => void;
  saveDocumentNatively: SaveDocument;
  setDisplayAnchor: Dispatch<SetStateAction<HTMLElement | null>>;
  setShareOpen: Dispatch<SetStateAction<boolean>>;
  snapshot: AcpmuxSnapshot;
  t: Translate;
  turnActions: TurnActions;
};

/// Whether chatMenuItems has rows whatever else the chat's state is: a tab's chat always has
/// Transcript view / Text & Width…, and Quick Chat's has Delete once it has a session. Only Quick Chat
/// before its session may have none, and then the header reads the rows to draw "..." disabled.
export function chatMenuHasRows(quick: boolean, sessionId: string | undefined): boolean {
  return !quick || !!sessionId;
}

/// The header's "..." menu for the pane's chat (AcpmuxPane's `chatMenu`): conversation-level actions only.
export function chatMenuItems(deps: ChatMenuDeps): ChatMenuItem[] {
  const {
    archive,
    canContinue,
    directClient,
    forkable,
    handoffLabels,
    handoffTargets,
    ignoreFailure,
    lastForkSeq,
    markUnread,
    quick,
    requestDelete,
    saveDocumentNatively,
    setDisplayAnchor,
    setShareOpen,
    snapshot,
    t,
    turnActions,
  } = deps;
  const link = snapshot.sessionId ? sessionLink(snapshot.sessionId) : undefined;
  const copy = copyRow(
    { link, rows: snapshot.rows },
    (text) => ignoreFailure(copyText(text)),
    t,
    () => window.cmuxAcpmuxBridge?.conversationMarkdown?.() ?? Promise.resolve(null),
    // The same Markdown through the host's save panel; a host without one copies it instead.
    () =>
      void (window.cmuxAcpmuxBridge?.conversationMarkdown?.() ?? Promise.resolve(null)).then(async (markdown) => {
        if (!markdown) return;
        const outcome = await saveDocumentNatively(markdown, snapshot.summary?.title ?? "", "markdown");
        if (outcome === "unavailable") ignoreFailure(copyText(markdown));
      }),
  );
  // Share… only where the app can share the chat (shareRefused): another machine's chat would
  // open a dialog the app refuses every step of.
  const share: ChatMenuItem | undefined =
    hasNativeHost() && !shareRefused(snapshot)
      ? { key: "share", label: t("share.menu"), icon: "action.share", onSelect: () => setShareOpen(true) }
      : undefined;
  // Fork immediately; Option-click or ⌘K opens destination choices (header/forkMenu.ts).
  const fork =
    forkable && lastForkSeq !== undefined ? forkMenuRows(lastForkSeq, () => turnActions.fork?.(lastForkSeq), t) : [];
  const continueIn: ChatMenuItem[] =
    snapshot.canHandoff && handoffTargets.length > 0
      ? [
          {
            key: "continue",
            label: handoffLabels.continueIn,
            icon: "agent.handoff",
            disabled: !canContinue,
            children: handoffTargets.map((target) => ({
              key: target.id,
              label: target.name,
              // In place where the chat can fork (`chat.switchModel`), no review; Continue In…'s
              // review only where it cannot.
              onSelect: () =>
                ignoreFailure(
                  callNative(switchForks(snapshot) ? "chat.switchModel" : "chat.handoff.prepare", {
                    harness: target.id,
                  }),
                ),
            })),
          },
        ]
      : [];
  const display = {
    key: "display",
    label: t("chatDisplay.menu"),
    onSelect: () =>
      setDisplayAnchor(
        Array.from(document.querySelectorAll<HTMLElement>(".acpmux-header-tools button")).find(
          (button) => button.getAttribute("aria-label") === t("chatMenu.open"),
        ) ?? document.querySelector<HTMLElement>(".acpmux-header-tools"),
      ),
  };
  // Messages, Normal, Thinking or Verbose for this chat, then Wrap lines (every command's output)
  // and Text & Width… under them in one submenu (header/chatDetailRow.ts).
  const transcriptView = chatDetailRow(snapshot.sessionId, t, [wrapOutputRow(t), display]);
  const transcriptRow: ChatMenuItem = transcriptView ?? { ...display, icon: "site.permission.localfonts" };
  const sessionId = snapshot.sessionId;
  const client = directClient.current;
  // A menu kept open across a chat switch never deletes the chat now shown.
  const sameChat = () =>
    client !== undefined && client === directClient.current && client.selectedSession === sessionId;
  const guarded = (row: ChatMenuItem | undefined): Exclude<ChatMenuItem, "separator">[] =>
    row ? guardedChatMenu([row], sameChat).filter((item) => item !== "separator") : [];
  const remove = sessionId ? guarded(deleteChatRow(requestDelete, t)) : [];
  // Quick Chat's panel is not a tab: only the chat's own actions.
  if (quick) return menuGroups([...fork, ...continueIn], [...(copy ? [copy] : []), transcriptRow], remove);
  return menuGroups(
    [...fork, ...continueIn],
    [...(share ? [share] : []), ...(copy ? [copy] : []), transcriptRow],
    [...(markUnread ? [markUnread] : []), ...(archive ? [archive] : []), ...remove],
  );
}
