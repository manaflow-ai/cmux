// Every experiment in the webviews, by id. A lane adds its `<name>.experiment.ts` here (one import
// and one list item).
// Removing an experiment (its winner shipped as the plain code path) removes its line.
import { diffTreeDisclosure, treeNameFade } from "../chat/transcript/changes/treeMotion.experiment";
import { sessionReplay } from "../chat/transcript/replay/replay.experiment";
import { steerQueueExperiment } from "../chat/transcript/steerQueue/steerQueue.experiment";
import { statusIslandExperiment } from "../chat/transcript/statusIsland/statusIsland.experiment";
import { chiefDock } from "../chat/transcript/chiefDock.experiment";
import { chiefPlans } from "../pages/home-channels/chiefPlans.experiment";
import { newTabComposerTrailingGap } from "../chat/transcript/newtab/composerGap.experiment";
import { newTabIconColumn } from "../chat/transcript/newtab/iconColumn.experiment";
import { homeCardGlow } from "../chat/transcript/newtab/homeCardGlow.experiment";
import { hoverActions } from "../ui/hoverActions.experiment";
import { pastePlaceholderLook } from "../chat/transcript/composer/pastePlaceholder.experiment";
import { attachStripSize } from "../chat/transcript/composer/attachStrip.experiment";
import { toolErrorLook } from "../chat/transcript/conversation/toolError.experiment";
import { forumCallLook } from "../chat/transcript/conversation/forumCall.experiment";
import { tableActionsPlace } from "../chat/transcript/conversation/tableActions.experiment";
import { expandRowLook } from "../chat/transcript/conversation/expandRow.experiment";
import { backgroundReactionLook } from "../chat/transcript/conversation/backgroundReaction.experiment";
import { backgroundTurnLook } from "../chat/transcript/conversation/backgroundTurnLook.experiment";
import { cloudStartLook, cloudStartQuietLook } from "../chat/transcript/cloudStart.experiment";
import { cloudStartComposerLook } from "../chat/transcript/cloudStartComposer.experiment";
import { composerFooterFacts } from "../chat/transcript/composerFooterFacts.experiment";
import { composerMachineAtRest } from "../chat/transcript/composerMachineAtRest.experiment";
import { cloudStartJustGo } from "../chat/transcript/cloudStartJustGo.experiment";
import { sendDrawsFirst } from "../chat/transcript/sendDrawsFirst.experiment";
import { waitSpinnerDelay } from "../chat/transcript/waitSpinnerDelay.experiment";
import { cloudProgressLook } from "../pages/cloud-progress/cloudProgress.experiment";
import { startRecoveryLook } from "../chat/transcript/startRecovery.experiment";
import { cloudStartAskLook } from "../chat/transcript/cloudStartAsk.experiment";
import { chatgptSignedInLook } from "../pages/shared/signIn/chatgptSignedIn.experiment";
import { agentStartLook } from "../chat/transcript/conversation/agentStart.experiment";
import { composerUnpop } from "../chat/transcript/conversation/unpop.experiment";
import { liveLineTokens } from "../chat/transcript/conversation/liveLineTokens.experiment";
import { compactingLine } from "../chat/transcript/conversation/compactingLine.experiment";
import { liveLineTimes } from "../chat/transcript/conversation/liveLineTimes.experiment";
import { liveTurnClock } from "../chat/transcript/conversation/liveTurnClock.experiment";
import { runScroll } from "../chat/transcript/conversation/runScroll.experiment";
import { chatRenderPipeline } from "../chat/transcript/chatRenderPipeline.experiment";
import { compoundMotion } from "../chat/transcript/conversation/compoundMotion.experiment";
import { thumbMotion } from "../chat/transcript/conversation/thumbMotion.experiment";
import { oneRowPerCall } from "../chat/transcript/conversation/oneRowPerCall.experiment";
import { backgroundHintRoom } from "../chat/transcript/conversation/backgroundHintRoom.experiment";
import { threadMinimapLayout } from "../chat/transcript/threadMinimap/layout.experiment";
import { threadMinimapHeight } from "../chat/transcript/threadMinimap/height.experiment";
import { threadMinimapGutter } from "../chat/transcript/threadMinimap/gutter.experiment";
import { threadMinimapRestTick } from "../chat/transcript/threadMinimap/restTick.experiment";
import { threadMinimapLit } from "../chat/transcript/threadMinimap/lit.experiment";
import { threadMinimapMark } from "../chat/transcript/threadMinimap/mark.experiment";
import { threadMinimapWave } from "../chat/transcript/threadMinimap/wave.experiment";
import { threadMinimapIncoming } from "../chat/transcript/threadMinimap/incoming.experiment";
import { threadMinimapReplies } from "../chat/transcript/threadMinimap/replies.experiment";
import { threadMinimapCard } from "../chat/transcript/threadMinimap/card.experiment";
import { chatMinimapPlaceholder } from "../chat/transcript/chatMinimap/placeholder.experiment";
import { codeActionsLook } from "../chat/transcript/conversation/codeActions.experiment";
import { startedSessionCards } from "../chat/transcript/started/startedSessions.experiment";
import { agentDotGrid } from "../chat/transcript/dotGrid/agentDotGrid.experiment";
import { finishedTaskLook } from "../chat/transcript/conversation/taskLine.experiment";
import { claudeTurnFold } from "../chat/transcript/conversation/claudeTurnFold.experiment";
import { turnEndFoldLook } from "../chat/transcript/conversation/turnEndFoldLook.experiment";
import { commandLabelLook } from "../chat/transcript/conversation/commandLabel.experiment";
import { liveTurnWork } from "../chat/transcript/conversation/liveTurnWork.experiment";
import { jumpUpButton } from "../chat/transcript/jumpUp.experiment";
import { turnFoldReplies } from "../chat/transcript/conversation/turnFoldReplies.experiment";
import { turnFoldSteered } from "../chat/transcript/conversation/turnFoldSteered.experiment";
import { waitingMessagesOrder } from "../chat/transcript/conversation/waitingMessagesOrder.experiment";
import { sinceLook } from "../chat/transcript/conversation/sinceLook.experiment";
import { workedLine } from "../chat/transcript/conversation/workedLine.experiment";
import { toolRowWords } from "../chat/transcript/conversation/toolRowWords.experiment";
import { workedForMessages } from "../chat/transcript/conversation/workedForMessages.experiment";
import { bareWorkedTurns } from "../chat/transcript/conversation/bareWorkedTurns.experiment";
import { turnErrorCard } from "../chat/transcript/conversation/turnErrorCard.experiment";
import { settingsAskCard } from "../chat/transcript/conversation/settingsAskCard.experiment";
import { capacityWaitLook } from "../chat/transcript/conversation/capacityWait.experiment";
import { pausedMachineResume } from "../chat/transcript/pausedMachine.experiment";
import { cloudLastSeenLook } from "../chat/transcript/cloudLastSeen.experiment";
import { stoppedTurnLook } from "../chat/transcript/conversation/stoppedTurn.experiment";
import { chromiumGlassUnderlay } from "../ui/glass/chromiumUnderlay.experiment";
import { floatingMaterial } from "../ui/glass/floatingMaterial.experiment";
import { dialogCorner } from "../ui/dialogCorner.experiment";
import { glassEngine } from "../ui/glass/engine/glassEngine.experiment";
import { hoverLook } from "../ui/hoverLook.experiment";
import { textRollLook } from "../ui/motion/textRoll.experiment";
import { questionPreviewLayout } from "../chat/transcript/question/previewLayout.experiment";
import { trayPanelLook, trayRowLook, trayStopLook } from "../chat/transcript/subagents/trayPanel.experiment";
import { trayMotionLook } from "../chat/transcript/subagents/trayMotion.experiment";
import { composerHatLook } from "../chat/transcript/subagents/composerHat.experiment";
import { hatCountMotion } from "../chat/transcript/subagents/hatCount.experiment";
import { hatQuestionsLook } from "../chat/transcript/question/hatQuestions.experiment";
import { hatDoneLook } from "../chat/transcript/subagents/hatParts.experiment";
import { hatOpenLook } from "../chat/transcript/subagents/hatOpen.experiment";
import { subagentForkChipsLook } from "../chat/transcript/subagents/subagentForkChips.experiment";
import { hatHeaderLook } from "../chat/transcript/subagents/hatHeader.experiment";
import { hatLineLook } from "../chat/transcript/subagents/hatLine.experiment";
import { goalHatPlace } from "../chat/transcript/goalHat.experiment";
import { customizeBarPlace } from "../chat/transcript/customizeBar/customizeBar.experiment";
import { trayHeadLook } from "../chat/transcript/subagents/trayHead.experiment";
import { trayFoldHeadLook } from "../chat/transcript/subagents/trayFoldHead.experiment";
import { trayKindLineLook } from "../chat/transcript/subagents/trayKindLine.experiment";
import { trayHeadClockLook } from "../chat/transcript/subagents/trayHeadClock.experiment";
import { startedLineCrowd } from "../chat/transcript/subagents/startedLineCrowd.experiment";
import { trayHeadHeightLook } from "../chat/transcript/subagents/trayHeadHeight.experiment";
import { trayHeadKindsLook } from "../chat/transcript/subagents/trayHeadKinds.experiment";
import { trayOpenLook } from "../chat/transcript/subagents/trayOpen.experiment";
import { failedLineLook } from "../chat/transcript/subagents/failedLine.experiment";
import { trayLatestLook } from "../chat/transcript/subagents/trayLatest.experiment";
import { hatStepLook } from "../chat/transcript/subagents/hatStep.experiment";
import { doneReportLook } from "../chat/transcript/subagents/doneReport.experiment";
import { traySurfaceLook } from "../chat/transcript/subagents/traySurface.experiment";
import { chatSwitchMotion } from "../chat/transcript/chatSwitch.experiment";
import { holdToApprove, holdToApproveDuration } from "../chat/transcript/permissions/holdToApprove.experiment";
import { liveBackground } from "../ui/liveBackground/liveBackground.experiment";
import { composerPlusCommands } from "../chat/transcript/composerPlusCommands.experiment";
import { composerPlusReturnHint } from "../chat/transcript/composerPlusReturnHint.experiment";
import { promptSuggestionLook } from "../chat/transcript/promptSuggestionLook.experiment";
import { composerControlsAnchor } from "../chat/transcript/composerControlsAnchor.experiment";
import { cmuxLinkLook } from "../chat/transcript/chips/cmuxLinkLook.experiment";
import { sentPasteJoin } from "../chat/transcript/conversation/sentPasteJoin.experiment";
import { sentMessageLook } from "../chat/transcript/conversation/sentMessageLook.experiment";
import { readingLook } from "../chat/transcript/readingLook.experiment";
import { highContrastLook } from "../chat/transcript/highContrastLook.experiment";
import { contextRingLook } from "../chat/transcript/contextRingLook.experiment";
import { shortcutKeycaps } from "../chat/transcript/shortcutKeycaps.experiment";
import { glassToolbarLook } from "../chat/transcript/header/glassToolbar.experiment";
import { contextRingMotion } from "../chat/transcript/contextRingMotion.experiment";
import { planUsageLook } from "../chat/transcript/planUsageLook.experiment";
import { emojiShortcodeLook } from "../chat/transcript/emojiShortcodeLook.experiment";
import { sendStopMorph } from "../chat/transcript/composer/sendStopMorph.experiment";
import { stopPresence } from "../chat/transcript/composer/stopPresence.experiment";
import { sendMenuLook } from "../chat/transcript/composer/sendMenuLook.experiment";
import { fileKindIcon } from "../chat/transcript/chips/fileKindIcon.experiment";
import { followMotion } from "../chat/transcript/conversation/followMotion.experiment";
import { timeHoverWording } from "../chat/transcript/conversation/timeHoverWording.experiment";
import { timeHoverDate } from "../chat/transcript/conversation/timeHoverDate.experiment";
import { fieldGrowthMotion } from "../chat/transcript/composer/fieldGrowth.experiment";
import { composerDockMotion } from "../chat/transcript/composer/dockMotion.experiment";
import { teamAudit } from "../chat/transcript/teamAudit/teamAudit.experiment";
import { teamDirectory } from "../chat/transcript/teamDirectory/teamDirectory.experiment";
import { jumpPairLook } from "../chat/transcript/jumpPair.experiment";
import { transcriptScrollPacer } from "../chat/transcript/transcriptScrollPacer.experiment";
import { menuStyleV2 } from "../ui/menuStyleV2.experiment";
import { menuRowStates } from "../ui/menuRowStates.experiment";
import { jumpLatestPlace } from "../chat/transcript/jumpPlace.experiment";
import { hatPillPlace } from "../chat/transcript/hatPillPlace.experiment";
import { dockBand } from "../chat/transcript/dockBand.experiment";
import { draftFoot } from "../chat/transcript/draftFoot.experiment";
import { composerPlace } from "../chat/transcript/composerPlace.experiment";
import { outcomeAsk } from "../chat/transcript/outcomeAsk.experiment";
import { composerV2Look } from "../chat/transcript/composerV2.experiment";
import { composerShellLook } from "../chat/transcript/composer/shellLook.experiment";
import { composerFooterControls } from "../chat/transcript/composer/footerControls.experiment";
import { composerEmptyHeight } from "../chat/transcript/composer/emptyHeight.experiment";
import { toastsV2 } from "../ui/toastsV2.experiment";
import { toastGlass } from "../ui/toastGlass.experiment";
import { findGlass } from "../ui/findGlass.experiment";
import { diffViewedProgress } from "../diff-viewer/viewedProgress.experiment";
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
];

export function experimentById(id: string): Experiment | undefined {
  return EXPERIMENTS.find((experiment) => experiment.id === id);
}
