"use client";

import { ChatPane } from "../live-demo/chat-pane";
import { MODEL_CATALOG, type ChatMessage } from "../live-demo/interactive-data";
import { CmuxMacCalculator } from "./cmux-ui-kit";
import { Macro3DStage, useScenePlayer, type SceneSpec } from "./scene-player";

type CalcMacroFrame = {
  targetBtnId: string;
  expr: string;
  display: string;
  opLit?: string;
  hovering: boolean;
  pressing: boolean;
  rippleKey: number;
  sec: number;
  done: boolean;
};

const OPUS_MODEL = MODEL_CATALOG[0];

const USER_MSG: ChatMessage = {
  id: "cu-u1",
  role: "user",
  mention: { kind: "computer-use" },
  text: "open Calculator and click 9 + 10",
};

export const COMPUTER_USE_SCENE_SPEC: SceneSpec<CalcMacroFrame> = {
  id: "computer-use",
  title: "Computer Use",
  width: 1140,
  height: 500,
  staticStepIndex: 9,
  steps: [
    {
      id: "hover-9",
      durationMs: 360,
      state: { targetBtnId: "9", expr: "", display: "0", hovering: true, pressing: false, rippleKey: 0, sec: 1, done: false },
    },
    {
      id: "press-9",
      durationMs: 260,
      state: { targetBtnId: "9", expr: "", display: "9", hovering: false, pressing: true, rippleKey: 1, sec: 1, done: false },
    },
    {
      id: "hover-add",
      durationMs: 340,
      state: { targetBtnId: "add", expr: "", display: "9", hovering: true, pressing: false, rippleKey: 1, sec: 2, done: false },
    },
    {
      id: "press-add",
      durationMs: 260,
      state: { targetBtnId: "add", expr: "9+", display: "9", opLit: "add", hovering: false, pressing: true, rippleKey: 2, sec: 2, done: false },
    },
    {
      id: "hover-1",
      durationMs: 340,
      state: { targetBtnId: "1", expr: "9+", display: "9", opLit: "add", hovering: true, pressing: false, rippleKey: 2, sec: 2, done: false },
    },
    {
      id: "press-1",
      durationMs: 240,
      state: { targetBtnId: "1", expr: "9+", display: "1", hovering: false, pressing: true, rippleKey: 3, sec: 3, done: false },
    },
    {
      id: "hover-0",
      durationMs: 320,
      state: { targetBtnId: "0", expr: "9+", display: "1", hovering: true, pressing: false, rippleKey: 3, sec: 3, done: false },
    },
    {
      id: "press-0",
      durationMs: 260,
      state: { targetBtnId: "0", expr: "9+", display: "10", hovering: false, pressing: true, rippleKey: 4, sec: 3, done: false },
    },
    {
      id: "press-eq",
      durationMs: 340,
      state: { targetBtnId: "eq", expr: "9+10", display: "19", hovering: false, pressing: true, rippleKey: 5, sec: 4, done: true },
    },
    {
      id: "hold-done",
      durationMs: 3000,
      state: { targetBtnId: "eq", expr: "9+10", display: "19", hovering: false, pressing: false, rippleKey: 5, sec: 4, done: true },
    },
  ],
};

const noop = () => {};

/**
 * 3D macro snippet pairing the real cmux NEXT ChatPane (@Computer Use) with
 * a lifted macOS Tahoe Calculator driven by the cmux kite cursor.
 */
export function ComputerUseScene({ label }: { label: string }) {
  const player = useScenePlayer(COMPUTER_USE_SCENE_SPEC);
  const frame = player.step.state;

  const messages: ChatMessage[] = [
    USER_MSG,
    frame.done
      ? {
          id: "cu-a1",
          role: "assistant",
          workedLabel: "Worked for 4s",
          text: "Calculator returned 19 in the background without moving your cursor.",
        }
      : {
          id: "cu-w1",
          role: "assistant",
          text: "",
          workingLabel: `Working for ${frame.sec}s`,
          workingActivity: "Click 9 + 10 = in macOS Calculator",
        },
  ];

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={COMPUTER_USE_SCENE_SPEC.width}
      height={COMPUTER_USE_SCENE_SPEC.height}
      label={label}
      tone="dark"
      focalPoint="56% 50%"
      camera={{
        perspective: 1240,
        rotateX: 10,
        rotateY: -7,
        rotateZ: 1.6,
        scale: 1.02,
        translateX: 0,
        translateY: 4,
      }}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="mc-cu-stage" inert>
        <div className="cmux-demo mc-real-host mc-cu-real-host" data-ready="1">
          <div className="cm-window mc-real-win mc-cu-real-win">
            <ChatPane
              tabTitle="Calculator: 9 + 10"
              messages={messages}
              selectedModel={OPUS_MODEL}
              reasoning="Medium"
              fastMode={false}
              permissionMode="bypass"
              modelPickerOpen={false}
              showRightSplit={false}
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
        </div>

        <div className="mc-cu-calc-lift">
          <CmuxMacCalculator
            expr={frame.expr}
            display={frame.display}
            targetBtnId={frame.targetBtnId}
            hovering={frame.hovering}
            pressing={frame.pressing}
            litOp={frame.opLit}
            rippleKey={frame.rippleKey}
            className="mc-cu-calc-macro"
          />
        </div>
      </div>
    </Macro3DStage>
  );
}
