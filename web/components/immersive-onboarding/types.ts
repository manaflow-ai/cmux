import type { AgentCursorTarget } from "./AgentCursor";

export type OnboardingStage =
  | "splash"
  | "tour"
  | "agents"
  | "permissions"
  | "importData"
  | "makeYours"
  | "welcome";

export type TourBeat = "chat" | "shortcuts" | "browser" | "jumpBack";

export interface DemoRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface SafeInsets {
  top: number;
  bottom: number;
  left: number;
  right: number;
}

export type WorkspaceId = "chief" | "webapp" | "checkout-api" | "docs-site";

export type Beat1Phase =
  | "idle"
  | "new-tab"
  | "typing"
  | "submitted"
  | "thinking"
  | "read-theme"
  | "edit-theme"
  | "edit-header"
  | "run-tests"
  | "worked"
  | "streaming"
  | "done";

export type Beat3Phase =
  | "idle"
  | "type-brow"
  | "mention-brow"
  | "type-brow-prompt"
  | "brow-working"
  | "brow-done"
  | "type-comp"
  | "mention-comp"
  | "type-comp-prompt"
  | "calc-open"
  | "calc-typing"
  | "calc-done";

export interface CalcState {
  visible: boolean;
  expression: string;
  display: string;
  pressedKey: string | null;
  activeOp: string | null;
}

export interface SimWindowState {
  visible: boolean;
  mode: "splash" | "tour" | "makeYours";
  activeWorkspace: WorkspaceId;
  // Beat 1
  beat1Phase: Beat1Phase;
  beat1ComposerText: string;
  beat1StreamProgress: number;
  // Beat 2
  splitRightOpen: boolean;
  browserOpen: boolean;
  browserUrl: string;
  browserInput: string;
  browserVisited: boolean;
  splitDownOpen: boolean;
  terminalOpen: boolean;
  // Beat 3
  beat3Phase: Beat3Phase;
  beat3ComposerText: string;
  beat3MentionOpen: "browser" | "computer" | null;
  beat3MentionTag: "Browser Use" | "Computer Use" | null;
  cursor: AgentCursorTarget;
  calc: CalcState;
  // Beat 4
  checkoutNotified: boolean;
  checkoutRingShakeId: number;
  // Shortcut HUD
  shortcutHud: { keys: string; label: string; id: number } | null;
}

export interface SimulatedWindowHandle {
  /** Query real CSS center point (relative to SimulatedCmuxWindow) of an element inside the Beat 3 localhost:5173 iframe */
  getWebappElementPoint: (elementId: string) => { x: number; y: number } | null;
  /** Get the viewport box of the Beat 3 localhost:5173 iframe relative to SimulatedCmuxWindow */
  getWebappFrameRect: () => { x: number; y: number; width: number; height: number } | null;
  /** Invoke one of the real window.__cu* demo hooks inside the localhost:5173 iframe */
  runWebappHook: (hook: string, ...args: unknown[]) => void;
  /** Exact center point (relative to SimulatedCmuxWindow) of a macOS Tahoe Calculator key */
  getCalcKeyPoint: (keyId: string) => { x: number; y: number } | null;
}
