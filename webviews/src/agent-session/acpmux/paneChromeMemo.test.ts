// The agent pane draws again on every streamed token: its snapshot is a new object each time
// (App.tsx `setSnapshot`). These parts of its chrome take no prop that changes with a token, so each is a
// memo boundary and a token draws none of them. Before, every token drew each of them and their
// subtrees again: 18.6 renders per token while the reader held still, scrolled up
// (bench/transcript-scroll-roundtrip.bench.ts, STREAM=1, HOLD line, "same props" rows).
import { expect, test } from "bun:test";
import { AutoResumeNotice } from "./AutoResumeNotice";
import { CloudEnvironmentEditor } from "./CloudEnvironmentEditor";
import { PlanScopeDriftNotice } from "./PlanScopeDriftNotice";
import { RulesNotice } from "./RulesNotice";
import { ToastLayer } from "./ToastLayer";
import { Counts } from "../../chat/transcript/changes/Counts";
import { SelectionReplyChip } from "../../chat/transcript/conversation/SelectionReply";
import { PaneFeatureTips } from "./featureTips";
import { FramesDock } from "./liveFrames/FramesDock";
import { LivePresenceStack, LiveTypingLine } from "./multiplayer/LivePresence";
import { NativeTranscript } from "./nativeTranscript/NativeTranscript";
import { AutoSizeDock } from "./place/PlaceMounts";
import { HatQuestions } from "./question/HatQuestions";
import { ThreadTitle } from "./header/ThreadTitle";
import { DeleteChatDialog } from "./header/DeleteChatDialog";
import { ComputerUsePreviewCard } from "./computerUse/ComputerUsePreviewCard";
import { PaneNotices } from "./PaneNotices";
import { HarnessHealthNotice } from "./HarnessHealthNotice";
import { MoveDock } from "./place/PlaceMounts";
import { ShareNudge } from "./share/ShareNudge";

const chrome = {
  AutoResumeNotice,
  CloudEnvironmentEditor,
  PlanScopeDriftNotice,
  RulesNotice,
  ToastLayer,
  Counts,
  SelectionReplyChip,
  PaneFeatureTips,
  FramesDock,
  LivePresenceStack,
  LiveTypingLine,
  NativeTranscript,
  AutoSizeDock,
  HatQuestions,
  // Handed only stable callbacks (pane/paneHeld.ts): before, 151 renders each per 149 tokens.
  ThreadTitle,
  DeleteChatDialog,
  ComputerUsePreviewCard,
  PaneNotices,
  HarnessHealthNotice,
  MoveDock,
  ShareNudge,
};

test("a streamed token draws none of the pane chrome that takes no token-changing prop", () => {
  const unmemoized = Object.entries(chrome)
    .filter(([, component]) => (component as { $$typeof?: symbol }).$$typeof !== Symbol.for("react.memo"))
    .map(([name]) => name);
  expect(unmemoized).toEqual([]);
});
