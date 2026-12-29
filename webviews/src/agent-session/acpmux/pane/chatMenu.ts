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
/// Optional fields remain accepted for App.tsx compatibility; their underlying commands stay
/// reachable via their own surfaces (tab chrome, header buttons, Where chip, Composer `+`, ⌘K).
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
  paneView?: string | null;
  accessGrants?: unknown;
  avatar?: unknown;
  chatMachine?: unknown;
  checkpointLabels?: unknown;
  checkpoints?: unknown;
  inspectorOpener?: unknown;
  localCwd?: string | undefined;
  moveChatToMachine?: unknown;
  moveTargets?: unknown;
  moves?: unknown;
  newBrowser?: unknown;
  newTerminal?: unknown;
  notices?: unknown;
  offloadChat?: unknown;
  onOtherMachine?: unknown;
  openBackgroundPanel?: unknown;
  openInstructions?: unknown;
  readSendAgain?: unknown;
  runHeaderAction?: unknown;
  setReplaying?: unknown;
  setSteering?: unknown;
  sideChat?: unknown;
  stopWaiter?: unknown;
  summary?: AcpmuxSnapshot["summary"];
  toggleInspector?: unknown;
};

/// Whether chatMenuItems has rows whatever else the chat's state is: a tab's chat always has
/// Transcript view / Text & Width, and Quick Chat's has Delete once it has a session. Only Quick
/// Chat before its session may have none, and then the header reads the rows to draw "..." disabled.
export function chatMenuHasRows(quick: boolean, sessionId: string | undefined): boolean {
  return !quick || !!sessionId;
}

/// The header's "..." menu for the pane's chat (AcpmuxPane's `chatMenu`): conversation-level
/// actions only (at most 8 rows in 3 groups). Tab chrome, machine lifecycle, header buttons, and
/// developer/debug tools live in their own surfaces and ⌘K.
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
  // Fork immediately; Option-click or ⌘K opens destination choices.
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
  // Share… only where the app can share the chat (shareRefused): another machine's chat would
  // open a dialog the app refuses every step of.
  const share: ChatMenuItem | undefined =
    hasNativeHost() && !shareRefused(snapshot)
      ? { key: "share", label: t("share.menu"), icon: "action.share", onSelect: () => setShareOpen(true) }
      : undefined;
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
  const display = {
    key: "display",
    label: t("chatDisplay.menu"),
    onSelect: () => {
      const targetLabel = t("chatMenu.open");
      const buttons = document.querySelectorAll<HTMLElement>(".acpmux-header-tools button");
      let found: HTMLElement | null = null;
      for (let i = 0; i < buttons.length; i += 1) {
        const button = buttons[i]!;
        if (button.getAttribute("aria-label") === targetLabel) {
          found = button;
          break;
        }
      }
      setDisplayAnchor(found ?? document.querySelector<HTMLElement>(".acpmux-header-tools"));
    },
  };
  // Messages, Normal, Thinking or Verbose for this chat, then Wrap lines and Text & Width… in one submenu.
  const transcriptView: ChatMenuItem = chatDetailRow(snapshot.sessionId, t, [wrapOutputRow(t), display]) ?? {
    ...display,
    icon: "site.permission.localfonts",
  };
  const sessionId = snapshot.sessionId;
  const client = directClient.current;
  // A menu kept open across a chat switch never deletes the chat now shown.
  const sameChat = () =>
    client !== undefined && client === directClient.current && client.selectedSession === sessionId;
  const guarded = (row: ChatMenuItem | undefined): Exclude<ChatMenuItem, "separator">[] =>
    row ? guardedChatMenu([row], sameChat).filter((item) => item !== "separator") : [];
  const remove = sessionId ? guarded(deleteChatRow(requestDelete, t)) : [];

  const firstGroup: ChatMenuItem[] = [];
  for (let i = 0; i < fork.length; i += 1) firstGroup.push(fork[i]!);
  for (let i = 0; i < continueIn.length; i += 1) firstGroup.push(continueIn[i]!);

  // Quick Chat's panel is not a tab: only the chat's own actions (no Share, Mark as Unread, or Archive).
  if (quick) {
    const secondGroup: ChatMenuItem[] = copy ? [copy, transcriptView] : [transcriptView];
    return menuGroups(firstGroup, secondGroup, remove);
  }

  const secondGroup: ChatMenuItem[] = [];
  if (share) secondGroup.push(share);
  if (copy) secondGroup.push(copy);
  secondGroup.push(transcriptView);

  const thirdGroup: ChatMenuItem[] = [];
  if (markUnread) thirdGroup.push(markUnread);
  if (archive) thirdGroup.push(archive);
  for (let i = 0; i < remove.length; i += 1) thirdGroup.push(remove[i]!);

  return menuGroups(firstGroup, secondGroup, thirdGroup);
}
