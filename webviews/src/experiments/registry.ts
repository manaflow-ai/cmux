// Every experiment in the webviews, by id. A lane adds its `<name>.experiment.ts` here (one import
// and one list item).
// Removing an experiment (its winner shipped as the plain code path) removes its line.
import { diffTreeDisclosure, treeNameFade } from "../agent-session/acpmux/changes/treeMotion.experiment";
import { sessionReplay } from "../agent-session/acpmux/replay/replay.experiment";
import { steerQueueExperiment } from "../agent-session/acpmux/steerQueue/steerQueue.experiment";
import { statusIslandExperiment } from "../agent-session/acpmux/statusIsland/statusIsland.experiment";
import { chiefDock } from "../agent-session/acpmux/chiefDock.experiment";
import { chiefPlans } from "../pages/home-channels/chiefPlans.experiment";
import { newTabComposerTrailingGap } from "../agent-session/acpmux/newtab/composerGap.experiment";
import { newTabIconColumn } from "../agent-session/acpmux/newtab/iconColumn.experiment";
import { homeCardGlow } from "../agent-session/acpmux/newtab/homeCardGlow.experiment";
import { hoverActions } from "../ui/hoverActions.experiment";
import { pastePlaceholderLook } from "../agent-session/acpmux/composer/pastePlaceholder.experiment";
import { attachStripSize } from "../agent-session/acpmux/composer/attachStrip.experiment";
import { toolErrorLook } from "../agent-session/acpmux/conversation/toolError.experiment";
import { forumCallLook } from "../agent-session/acpmux/conversation/forumCall.experiment";
import { tableActionsPlace } from "../agent-session/acpmux/conversation/tableActions.experiment";
import { expandRowLook } from "../agent-session/acpmux/conversation/expandRow.experiment";
import { backgroundReactionLook } from "../agent-session/acpmux/conversation/backgroundReaction.experiment";
import { backgroundTurnLook } from "../agent-session/acpmux/conversation/backgroundTurnLook.experiment";
import { cloudStartLook, cloudStartQuietLook } from "../agent-session/acpmux/cloudStart.experiment";
import { cloudStartComposerLook } from "../agent-session/acpmux/cloudStartComposer.experiment";
import { composerFooterFacts } from "../agent-session/acpmux/composerFooterFacts.experiment";
import { composerMachineAtRest } from "../agent-session/acpmux/composerMachineAtRest.experiment";
import { cloudStartJustGo } from "../agent-session/acpmux/cloudStartJustGo.experiment";
import { sendDrawsFirst } from "../agent-session/acpmux/sendDrawsFirst.experiment";
import { waitSpinnerDelay } from "../agent-session/acpmux/waitSpinnerDelay.experiment";
import { cloudProgressLook } from "../pages/cloud-progress/cloudProgress.experiment";
import { startRecoveryLook } from "../agent-session/acpmux/startRecovery.experiment";
import { cloudStartAskLook } from "../agent-session/acpmux/cloudStartAsk.experiment";
import { chatgptSignedInLook } from "../pages/shared/signIn/chatgptSignedIn.experiment";
import { agentStartLook } from "../agent-session/acpmux/conversation/agentStart.experiment";
import { composerUnpop } from "../agent-session/acpmux/conversation/unpop.experiment";
import { liveLineTokens } from "../agent-session/acpmux/conversation/liveLineTokens.experiment";
import { compactingLine } from "../agent-session/acpmux/conversation/compactingLine.experiment";
import { liveLineTimes } from "../agent-session/acpmux/conversation/liveLineTimes.experiment";
import { liveTurnClock } from "../agent-session/acpmux/conversation/liveTurnClock.experiment";
import { runScroll } from "../agent-session/acpmux/conversation/runScroll.experiment";
import { chatRenderPipeline } from "../agent-session/acpmux/chatRenderPipeline.experiment";
import { compoundMotion } from "../agent-session/acpmux/conversation/compoundMotion.experiment";
import { thumbMotion } from "../agent-session/acpmux/conversation/thumbMotion.experiment";
import { oneRowPerCall } from "../agent-session/acpmux/conversation/oneRowPerCall.experiment";
import { backgroundHintRoom } from "../agent-session/acpmux/conversation/backgroundHintRoom.experiment";
import { threadMinimapLayout } from "../agent-session/acpmux/threadMinimap/layout.experiment";
import { threadMinimapHeight } from "../agent-session/acpmux/threadMinimap/height.experiment";
import { threadMinimapGutter } from "../agent-session/acpmux/threadMinimap/gutter.experiment";
import { threadMinimapRestTick } from "../agent-session/acpmux/threadMinimap/restTick.experiment";
import { threadMinimapLit } from "../agent-session/acpmux/threadMinimap/lit.experiment";
import { threadMinimapMark } from "../agent-session/acpmux/threadMinimap/mark.experiment";
import { threadMinimapWave } from "../agent-session/acpmux/threadMinimap/wave.experiment";
import { threadMinimapIncoming } from "../agent-session/acpmux/threadMinimap/incoming.experiment";
import { threadMinimapReplies } from "../agent-session/acpmux/threadMinimap/replies.experiment";
import { threadMinimapCard } from "../agent-session/acpmux/threadMinimap/card.experiment";
import { chatMinimapPlaceholder } from "../agent-session/acpmux/chatMinimap/placeholder.experiment";
import { codeActionsLook } from "../agent-session/acpmux/conversation/codeActions.experiment";
import { startedSessionCards } from "../agent-session/acpmux/started/startedSessions.experiment";
import { agentDotGrid } from "../agent-session/acpmux/dotGrid/agentDotGrid.experiment";
import { finishedTaskLook } from "../agent-session/acpmux/conversation/taskLine.experiment";
import { claudeTurnFold } from "../agent-session/acpmux/conversation/claudeTurnFold.experiment";
import { turnEndFoldLook } from "../agent-session/acpmux/conversation/turnEndFoldLook.experiment";
import { commandLabelLook } from "../agent-session/acpmux/conversation/commandLabel.experiment";
import { liveTurnWork } from "../agent-session/acpmux/conversation/liveTurnWork.experiment";
import { jumpUpButton } from "../agent-session/acpmux/jumpUp.experiment";
import { turnFoldReplies } from "../agent-session/acpmux/conversation/turnFoldReplies.experiment";
import { turnFoldSteered } from "../agent-session/acpmux/conversation/turnFoldSteered.experiment";
import { waitingMessagesOrder } from "../agent-session/acpmux/conversation/waitingMessagesOrder.experiment";
import { sinceLook } from "../agent-session/acpmux/conversation/sinceLook.experiment";
import { workedLine } from "../agent-session/acpmux/conversation/workedLine.experiment";
import { toolRowWords } from "../agent-session/acpmux/conversation/toolRowWords.experiment";
import { workedForMessages } from "../agent-session/acpmux/conversation/workedForMessages.experiment";
import { bareWorkedTurns } from "../agent-session/acpmux/conversation/bareWorkedTurns.experiment";
import { turnErrorCard } from "../agent-session/acpmux/conversation/turnErrorCard.experiment";
import { settingsAskCard } from "../agent-session/acpmux/conversation/settingsAskCard.experiment";
import { capacityWaitLook } from "../agent-session/acpmux/conversation/capacityWait.experiment";
import { pausedMachineResume } from "../agent-session/acpmux/pausedMachine.experiment";
import { cloudLastSeenLook } from "../agent-session/acpmux/cloudLastSeen.experiment";
import { stoppedTurnLook } from "../agent-session/acpmux/conversation/stoppedTurn.experiment";
import { chromiumGlassUnderlay } from "../ui/glass/chromiumUnderlay.experiment";
import { floatingMaterial } from "../ui/glass/floatingMaterial.experiment";
import { dialogCorner } from "../ui/dialogCorner.experiment";
import { glassEngine } from "../ui/glass/engine/glassEngine.experiment";
import { hoverLook } from "../ui/hoverLook.experiment";
import { textRollLook } from "../ui/motion/textRoll.experiment";
import { questionPreviewLayout } from "../agent-session/acpmux/question/previewLayout.experiment";
import { trayPanelLook, trayRowLook, trayStopLook } from "../agent-session/acpmux/subagents/trayPanel.experiment";
import { trayMotionLook } from "../agent-session/acpmux/subagents/trayMotion.experiment";
import { composerHatLook } from "../agent-session/acpmux/subagents/composerHat.experiment";
import { hatCountMotion } from "../agent-session/acpmux/subagents/hatCount.experiment";
import { hatQuestionsLook } from "../agent-session/acpmux/question/hatQuestions.experiment";
import { hatDoneLook } from "../agent-session/acpmux/subagents/hatParts.experiment";
import { hatOpenLook } from "../agent-session/acpmux/subagents/hatOpen.experiment";
import { subagentForkChipsLook } from "../agent-session/acpmux/subagents/subagentForkChips.experiment";
import { hatHeaderLook } from "../agent-session/acpmux/subagents/hatHeader.experiment";
import { hatLineLook } from "../agent-session/acpmux/subagents/hatLine.experiment";
import { goalHatPlace } from "../agent-session/acpmux/goalHat.experiment";
import { customizeBarPlace } from "../agent-session/acpmux/customizeBar/customizeBar.experiment";
import { trayHeadLook } from "../agent-session/acpmux/subagents/trayHead.experiment";
import { trayFoldHeadLook } from "../agent-session/acpmux/subagents/trayFoldHead.experiment";
import { trayKindLineLook } from "../agent-session/acpmux/subagents/trayKindLine.experiment";
import { trayHeadClockLook } from "../agent-session/acpmux/subagents/trayHeadClock.experiment";
import { startedLineCrowd } from "../agent-session/acpmux/subagents/startedLineCrowd.experiment";
import { trayHeadHeightLook } from "../agent-session/acpmux/subagents/trayHeadHeight.experiment";
import { trayHeadKindsLook } from "../agent-session/acpmux/subagents/trayHeadKinds.experiment";
import { trayOpenLook } from "../agent-session/acpmux/subagents/trayOpen.experiment";
import { failedLineLook } from "../agent-session/acpmux/subagents/failedLine.experiment";
import { trayLatestLook } from "../agent-session/acpmux/subagents/trayLatest.experiment";
import { hatStepLook } from "../agent-session/acpmux/subagents/hatStep.experiment";
import { doneReportLook } from "../agent-session/acpmux/subagents/doneReport.experiment";
import { traySurfaceLook } from "../agent-session/acpmux/subagents/traySurface.experiment";
import { chatSwitchMotion } from "../agent-session/acpmux/chatSwitch.experiment";
import { holdToApprove, holdToApproveDuration } from "../agent-session/acpmux/permissions/holdToApprove.experiment";
import { liveBackground } from "../ui/liveBackground/liveBackground.experiment";
import { composerPlusCommands } from "../agent-session/acpmux/composerPlusCommands.experiment";
import { composerPlusReturnHint } from "../agent-session/acpmux/composerPlusReturnHint.experiment";
import { promptSuggestionLook } from "../agent-session/acpmux/promptSuggestionLook.experiment";
import { composerControlsAnchor } from "../agent-session/acpmux/composerControlsAnchor.experiment";
import { cmuxLinkLook } from "../agent-session/acpmux/chips/cmuxLinkLook.experiment";
import { sentPasteJoin } from "../agent-session/acpmux/conversation/sentPasteJoin.experiment";
import { sentMessageLook } from "../agent-session/acpmux/conversation/sentMessageLook.experiment";
import { readingLook } from "../agent-session/acpmux/readingLook.experiment";
import { highContrastLook } from "../agent-session/acpmux/highContrastLook.experiment";
import { contextRingLook } from "../agent-session/acpmux/contextRingLook.experiment";
import { shortcutKeycaps } from "../agent-session/acpmux/shortcutKeycaps.experiment";
import { glassToolbarLook } from "../agent-session/acpmux/header/glassToolbar.experiment";
import { contextRingMotion } from "../agent-session/acpmux/contextRingMotion.experiment";
import { planUsageLook } from "../agent-session/acpmux/planUsageLook.experiment";
import { emojiShortcodeLook } from "../agent-session/acpmux/emojiShortcodeLook.experiment";
import { sendStopMorph } from "../agent-session/acpmux/composer/sendStopMorph.experiment";
import { stopPresence } from "../agent-session/acpmux/composer/stopPresence.experiment";
import { sendMenuLook } from "../agent-session/acpmux/composer/sendMenuLook.experiment";
import { fileKindIcon } from "../agent-session/acpmux/chips/fileKindIcon.experiment";
import { followMotion } from "../agent-session/acpmux/conversation/followMotion.experiment";
import { timeHoverWording } from "../agent-session/acpmux/conversation/timeHoverWording.experiment";
import { timeHoverDate } from "../agent-session/acpmux/conversation/timeHoverDate.experiment";
import { fieldGrowthMotion } from "../agent-session/acpmux/composer/fieldGrowth.experiment";
import { composerDockMotion } from "../agent-session/acpmux/composer/dockMotion.experiment";
import { teamAudit } from "../agent-session/acpmux/teamAudit/teamAudit.experiment";
import { teamDirectory } from "../agent-session/acpmux/teamDirectory/teamDirectory.experiment";
import { jumpPairLook } from "../agent-session/acpmux/jumpPair.experiment";
import { transcriptScrollPacer } from "../agent-session/acpmux/transcriptScrollPacer.experiment";
import { menuStyleV2 } from "../ui/menuStyleV2.experiment";
import { menuRowStates } from "../ui/menuRowStates.experiment";
import { jumpLatestPlace } from "../agent-session/acpmux/jumpPlace.experiment";
import { hatPillPlace } from "../agent-session/acpmux/hatPillPlace.experiment";
import { dockBand } from "../agent-session/acpmux/dockBand.experiment";
import { draftFoot } from "../agent-session/acpmux/draftFoot.experiment";
import { composerPlace } from "../agent-session/acpmux/composerPlace.experiment";
import { outcomeAsk } from "../agent-session/acpmux/outcomeAsk.experiment";
import { composerV2Look } from "../agent-session/acpmux/composerV2.experiment";
import { composerShellLook } from "../agent-session/acpmux/composer/shellLook.experiment";
import { composerFooterControls } from "../agent-session/acpmux/composer/footerControls.experiment";
import { composerEmptyHeight } from "../agent-session/acpmux/composer/emptyHeight.experiment";
import { toastsV2 } from "../ui/toastsV2.experiment";
import { toastGlass } from "../ui/toastGlass.experiment";
import { findGlass } from "../ui/findGlass.experiment";
import { diffViewedProgress } from "../diff-viewer/viewedProgress.experiment";
import { composerOutcomeHints } from "../agent-session/acpmux/composerOutcomeHints.experiment";
import type { Experiment } from "./experiment";

export const EXPERIMENTS: readonly Experiment[] = [
  diffTreeDisclosure,
  treeNameFade,
  diffViewedProgress,
  sessionReplay,
  steerQueueExperiment,
  statusIslandExperiment,
  chiefDock,
  chiefPlans,
  hoverActions,
  startedSessionCards,
  agentDotGrid,
  fileKindIcon,
  followMotion,
  finishedTaskLook,
  claudeTurnFold,
  turnEndFoldLook,
  commandLabelLook,
  liveTurnWork,
  jumpUpButton,
  turnFoldReplies,
  turnFoldSteered,
  waitingMessagesOrder,
  workedLine,
  toolRowWords,
  sinceLook,
  workedForMessages,
  bareWorkedTurns,
  threadMinimapLayout,
  threadMinimapHeight,
  threadMinimapGutter,
  threadMinimapRestTick,
  newTabComposerTrailingGap,
  newTabIconColumn,
  homeCardGlow,
  threadMinimapLit,
  threadMinimapMark,
  threadMinimapWave,
  threadMinimapIncoming,
  threadMinimapReplies,
  threadMinimapCard,
  chatMinimapPlaceholder,
  codeActionsLook,
  turnErrorCard,
  settingsAskCard,
  capacityWaitLook,
  pausedMachineResume,
  cloudLastSeenLook,
  stoppedTurnLook,
  timeHoverWording,
  timeHoverDate,
  chromiumGlassUnderlay,
  floatingMaterial,
  dialogCorner,
  glassEngine,
  hoverLook,
  questionPreviewLayout,
  toolErrorLook,
  forumCallLook,
  tableActionsPlace,
  expandRowLook,
  backgroundReactionLook,
  backgroundTurnLook,
  cloudStartLook,
  cloudStartQuietLook,
  cloudProgressLook,
  cloudStartAskLook,
  chatgptSignedInLook,
  startRecoveryLook,
  agentStartLook,
  composerUnpop,
  liveLineTokens,
  compactingLine,
  liveLineTimes,
  liveTurnClock,
  runScroll,
  chatRenderPipeline,
  compoundMotion,
  thumbMotion,
  oneRowPerCall,
  backgroundHintRoom,
  trayPanelLook,
  trayRowLook,
  trayStopLook,
  trayMotionLook,
  composerHatLook,
  hatCountMotion,
  textRollLook,
  hatQuestionsLook,
  hatOpenLook,
  subagentForkChipsLook,
  hatHeaderLook,
  hatLineLook,
  goalHatPlace,
  customizeBarPlace,
  hatDoneLook,
  trayHeadLook,
  trayFoldHeadLook,
  trayHeadKindsLook,
  trayKindLineLook,
  trayHeadClockLook,
  startedLineCrowd,
  trayHeadHeightLook,
  trayOpenLook,
  failedLineLook,
  trayLatestLook,
  hatStepLook,
  doneReportLook,
  traySurfaceLook,
  chatSwitchMotion,
  liveBackground,
  composerPlusCommands,
  composerPlusReturnHint,
  promptSuggestionLook,
  composerControlsAnchor,
  cloudStartComposerLook,
  composerFooterFacts,
  composerMachineAtRest,
  cloudStartJustGo,
  sendDrawsFirst,
  waitSpinnerDelay,
  cmuxLinkLook,
  sentPasteJoin,
  sentMessageLook,
  readingLook,
  highContrastLook,
  contextRingLook,
  contextRingMotion,
  planUsageLook,
  emojiShortcodeLook,
  pastePlaceholderLook,
  attachStripSize,
  sendStopMorph,
  stopPresence,
  sendMenuLook,
  fieldGrowthMotion,
  composerDockMotion,
  teamAudit,
  teamDirectory,
  jumpPairLook,
  transcriptScrollPacer,
  shortcutKeycaps,
  holdToApprove,
  holdToApproveDuration,
  jumpLatestPlace,
  hatPillPlace,
  dockBand,
  draftFoot,
  composerPlace,
  outcomeAsk,
  glassToolbarLook,
  composerV2Look,
  composerShellLook,
  composerFooterControls,
  composerEmptyHeight,
  menuStyleV2,
  menuRowStates,
  toastsV2,
  toastGlass,
  findGlass,
  composerOutcomeHints,
];

export function experimentById(id: string): Experiment | undefined {
  return EXPERIMENTS.find((experiment) => experiment.id === id);
}
