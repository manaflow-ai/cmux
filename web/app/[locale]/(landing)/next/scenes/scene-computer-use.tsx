"use client";

import { ChatPane } from "../live-demo/chat-pane";
import { MODEL_CATALOG, type ChatMessage } from "../live-demo/interactive-data";
import { CmuxMacCalculator } from "./cmux-ui-kit";
import { Macro3DStage, useScenePlayer, type MacroCamera, type SceneSpec } from "./scene-player";
import { SceneSidebar } from "./scene-sidebar";

type CalcMacroFrame = {
  /** Where the macro camera looks during this step. */
  shot: MacroCamera;
  /** Calculator is open on the desktop (it launches a few seconds in). */
  shown: boolean;
  targetBtnId: string;
  expr: string;
  display: string;
  opLit?: string;
  hovering: boolean;
  pressing: boolean;
  rippleKey: number;
  sec: number;
  activity: string;
  done: boolean;
};

const OPUS_MODEL = MODEL_CATALOG[0];

// A macro shot: steep and close, centered on one point of the scene so it
// stays sharp while the rest falls off into blur.
const shot = (focusX: number, focusY: number, scale: number, turn = 0): MacroCamera => ({
  perspective: 900,
  rotateX: 19,
  rotateY: -12 + turn,
  rotateZ: -7 + turn / 2,
  scale,
  focusX,
  focusY,
});


// The recording's prompt, steps and answer (public/next/computer-use.mp4).
const USER_MSG: ChatMessage = {
  id: "cu-u1",
  role: "user",
  mention: { kind: "computer-use" },
  text: "open my calculator and click 9 + 10 and give result",
};
const LAUNCH = "Using Computer Use: launch app Calculator and 4 more steps";

const idle = { targetBtnId: "9", expr: "", display: "0", hovering: false, pressing: false, rippleKey: 0, done: false };

export const COMPUTER_USE_SCENE_SPEC: SceneSpec<CalcMacroFrame> = {
  id: "computer-use",
  title: "Computer Use",
  width: 1340,
  height: 500,
  staticStepIndex: 11,
  steps: [
    { id: "thinking", durationMs: 1100, state: { shot: shot(600, 115, 1.64), ...idle, shown: false, sec: 1, activity: "Thinking" } },
    { id: "launch", durationMs: 900, state: { shot: shot(320, 200, 1.6), ...idle, shown: false, sec: 3, activity: LAUNCH } },
    { id: "open", durationMs: 700, state: { shot: shot(915, 240, 1.26, 14), ...idle, shown: true, sec: 4, activity: LAUNCH } },
    { id: "hover-9", durationMs: 420, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, hovering: true, sec: 5, activity: LAUNCH } },
    { id: "press-9", durationMs: 300, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, display: "9", pressing: true, rippleKey: 1, sec: 5, activity: LAUNCH } },
    { id: "hover-add", durationMs: 380, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, targetBtnId: "add", display: "9", hovering: true, rippleKey: 1, sec: 6, activity: LAUNCH } },
    { id: "press-add", durationMs: 300, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, targetBtnId: "add", expr: "9+", display: "9", opLit: "add", pressing: true, rippleKey: 2, sec: 6, activity: LAUNCH } },
    { id: "hover-1", durationMs: 380, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, targetBtnId: "1", expr: "9+", display: "9", opLit: "add", hovering: true, rippleKey: 2, sec: 7, activity: LAUNCH } },
    { id: "press-1", durationMs: 280, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, targetBtnId: "1", expr: "9+", display: "1", pressing: true, rippleKey: 3, sec: 7, activity: LAUNCH } },
    { id: "hover-0", durationMs: 360, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, targetBtnId: "0", expr: "9+", display: "1", hovering: true, rippleKey: 3, sec: 8, activity: LAUNCH } },
    { id: "press-0", durationMs: 300, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, targetBtnId: "0", expr: "9+", display: "10", pressing: true, rippleKey: 4, sec: 8, activity: LAUNCH } },
    { id: "press-eq", durationMs: 420, state: { shot: shot(915, 240, 1.34, 14), ...idle, shown: true, targetBtnId: "eq", expr: "9+10", display: "19", pressing: true, rippleKey: 5, sec: 10, activity: LAUNCH, done: true } },
    { id: "hold-done", durationMs: 3400, state: { shot: shot(560, 210, 1.01, 6), ...idle, shown: true, targetBtnId: "eq", expr: "9+10", display: "19", rippleKey: 5, sec: 10, activity: LAUNCH, done: true } },
  ],
};

const noop = () => {};

/**
 * 3D macro snippet pairing the real cmux NEXT ChatPane (@Computer Use) with
 * a lifted macOS Tahoe Calculator driven by the cmux kite cursor.
 */
export function ComputerUseScene({ label, onEnd }: { label: string; onEnd?: () => void }) {
  const player = useScenePlayer(COMPUTER_USE_SCENE_SPEC, onEnd);
  const frame = player.step.state;

  const messages: ChatMessage[] = [
    USER_MSG,
    frame.done
      ? {
          id: "cu-a1",
          role: "assistant",
          workedLabel: `Worked for ${frame.sec}s`,
          text: "9 + 10 = 19. I opened Calculator, clicked 9 + 10 = and read the result, without touching your cursor.",
        }
      : {
          id: "cu-w1",
          role: "assistant",
          text: "",
          workingLabel: `Working for ${frame.sec}s`,
          workingActivity: frame.activity,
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
      camera={frame.shot}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="mc-cu-stage" inert>
        <div className="cmux-demo mc-real-host mc-cu-real-host" data-ready="1">
          <div className="cm-window mc-real-win has-sidebar mc-cu-real-win">
          <SceneSidebar id="cu-calc" title="Calculator: 9 + 10 result" />
            <ChatPane
              tabTitle={frame.sec > 1 ? "Calculator: 9 + 10 result" : "@computer-use open my calculator"}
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

        <div className={`mc-cu-calc-lift${frame.shown ? "" : " is-closed"}`}>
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
