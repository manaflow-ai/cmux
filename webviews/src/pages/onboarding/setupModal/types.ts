import type { ComputerUseState, ImportState, MakeItYoursState } from "../ops";

export type SetupModalStepId = "importData" | "mobileQR" | "permissions" | "workStyle" | "makeItYours";

export type ChromeStyleId = "flat" | "shell" | "connected-tab-sheet";

export interface SetupModalPayload {
  setupModal: true;
  tracksBackdropEdits?: boolean;
  safariHelperAvailable?: boolean;
  upgradingClassic: boolean;
  canSwitchToClassic: boolean;
  switchingToClassic: boolean;
  classicMessage?: string;
  classicRestoreProgress: {
    fraction: number;
    handled: number;
    total: number;
    restored?: boolean;
    notice?: string;
  } | null;
  step: SetupModalStepId;
  completedSteps: SetupModalStepId[];
  completedCount: number;
  totalSteps: number;
  isPeekingWorkspace: boolean;
  launchAtLogin: boolean;
  mobileQRURL: string;
  mobileQRDataURI: string | null;
  chromeStyle: ChromeStyleId;
  textSize: number | null;
  appearanceOpID?: string;
  importer: ImportState;
  computerUse: ComputerUseState;
  makeItYours: MakeItYoursState;
}

export interface SetupStepMeta {
  id: SetupModalStepId;
  railTitle: string;
  railSub: string;
  title: string;
  subtitle: string;
  supportsPeek?: boolean;
}

export const SETUP_STEPS: readonly SetupStepMeta[] = [
  {
    id: "workStyle",
    railTitle: "Work style",
    railSub: "Terminal or Chat",
    title: "Choose your work style",
    subtitle: "Choose what opens in new workspaces and tabs. Change it anytime in Settings under Work Style.",
  },
  {
    id: "makeItYours",
    railTitle: "Customize cmux",
    railSub: "Layout and background",
    title: "Customize cmux",
    subtitle: "Changes apply live to your workspace behind this dialog.",
    supportsPeek: true,
  },
  {
    id: "importData",
    railTitle: "Import browsers",
    railSub: "Bookmarks, history, logins",
    title: "Import browser data",
    subtitle: "Bring bookmarks, history, and sign-ins into cmux.",
  },
  {
    id: "mobileQR",
    railTitle: "cmux for iOS",
    railSub: "Sessions on your phone",
    title: "Get cmux on your phone",
    subtitle: "Check agent runs, reply to chats, and reach your workspaces from anywhere.",
  },
  {
    id: "permissions",
    railTitle: "Computer Use",
    railSub: "Accessibility and screen",
    title: "Enable Computer Use",
    subtitle: "Let agents see your screen, navigate windows, and click in your apps.",
  },
] as const;

export type SetupCallFn = (op: string, params?: Record<string, unknown>) => void;
