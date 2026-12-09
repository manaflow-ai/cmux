"use client";

import { BrowserPane } from "../live-demo/browser-pane";
import { ChatPane } from "../live-demo/chat-pane";
import { MODEL_CATALOG, type ChatMessage } from "../live-demo/interactive-data";
import { CmuxKiteCursor } from "./cmux-ui-kit";
import { Macro3DStage, useScenePlayer, type SceneSpec } from "./scene-player";

type BrowserRealFrame = {
  messages: ChatMessage[];
  cursorX: number;
  cursorY: number;
  pressing: boolean;
  rippleKey: number;
};

const OPUS_MODEL = MODEL_CATALOG[0];

const USER_MSG: ChatMessage = {
  id: "bu-u1",
  role: "user",
  mention: { kind: "browser-use" },
  text: "open PR #418 and verify CI checks",
};

export const BROWSER_USE_SCENE_SPEC: SceneSpec<BrowserRealFrame> = {
  id: "browser-use",
  title: "Browser Use",
  width: 1140,
  height: 500,
  staticStepIndex: 3,
  steps: [
    {
      id: "opening",
      durationMs: 1300,
      state: {
        messages: [
          USER_MSG,
          {
            id: "bu-w1",
            role: "assistant",
            text: "",
            workingLabel: "Working for 2s",
            workingActivity: "Open github.com/manaflow-ai/cmux/pull/418",
          },
        ],
        cursorX: 620,
        cursorY: 205,
        pressing: false,
        rippleKey: 0,
      },
    },
    {
      id: "hover-checks",
      durationMs: 1100,
      state: {
        messages: [
          USER_MSG,
          {
            id: "bu-w2",
            role: "assistant",
            text: "",
            workingLabel: "Working for 3s",
            workingActivity: "Inspect CI checks on PR #418",
          },
        ],
        cursorX: 735,
        cursorY: 262,
        pressing: false,
        rippleKey: 0,
      },
    },
    {
      id: "click-checks",
      durationMs: 600,
      state: {
        messages: [
          USER_MSG,
          {
            id: "bu-w3",
            role: "assistant",
            text: "",
            workingLabel: "Working for 4s",
            workingActivity: "Read check summary (14/14 passed)",
          },
        ],
        cursorX: 735,
        cursorY: 262,
        pressing: true,
        rippleKey: 1,
      },
    },
    {
      id: "done",
      durationMs: 3600,
      state: {
        messages: [
          USER_MSG,
          {
            id: "bu-a1",
            role: "assistant",
            workedLabel: "Worked for 4s",
            text: "PR #418 is approved with 14/14 checks green and no merge conflicts.",
          },
        ],
        cursorX: 770,
        cursorY: 314,
        pressing: false,
        rippleKey: 1,
      },
    },
  ],
};

const noop = () => {};

/**
 * 3D macro snippet using the real cmux NEXT ChatPane and BrowserPane split:
 * @Browser Use driving an embedded Chromium GitHub PR tab with the cmux kite cursor.
 */
export function BrowserUseScene({ label }: { label: string }) {
  const player = useScenePlayer(BROWSER_USE_SCENE_SPEC);
  const frame = player.step.state;

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={BROWSER_USE_SCENE_SPEC.width}
      height={BROWSER_USE_SCENE_SPEC.height}
      label={label}
      tone="dark"
      focalPoint="52% 48%"
      camera={{
        perspective: 1240,
        rotateX: 11,
        rotateY: 6,
        rotateZ: -1.8,
        scale: 1.02,
        translateX: 0,
        translateY: 4,
      }}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="cmux-demo mc-real-host mc-browser-real-host" data-ready="1" inert>
        <div className="cm-window mc-real-win mc-browser-real-win">
          <div className="mc-real-chat-col">
            <ChatPane
              tabTitle="PR #418 check"
              messages={frame.messages}
              selectedModel={OPUS_MODEL}
              reasoning="Low"
              fastMode={false}
              permissionMode="bypass"
              modelPickerOpen={false}
              showRightSplit
              onToggleModelPicker={noop}
              onCloseModelPicker={noop}
              onSelectModel={noop}
              onSelectReasoning={noop}
              onToggleFast={noop}
              onSelectPermission={noop}
              onSendMessage={noop}
              onResolvePermission={noop}
              onOpenNewTab={noop}
            />
          </div>
          <div className="cm-vdivider" />
          <div className="mc-real-browser-col">
            <BrowserPane
              activeTab="github-pr"
              onSelectTab={noop}
              onOpenNewTab={noop}
            />
          </div>
          <CmuxKiteCursor
            x={frame.cursorX}
            y={frame.cursorY}
            z={28}
            pressing={frame.pressing}
            rippleKey={frame.rippleKey}
          />
        </div>
      </div>
    </Macro3DStage>
  );
}
