import { CLOUD_GITHUB_AUTH_MODE_KEY, CLOUD_USE_MY_GITHUB_LOGIN_KEY } from "../components/cloudGitHubSync";
import { DEFAULT_MACHINE_SIZE_KEY } from "./defaultMachineSize";
import { WORK_STYLE_KEY } from "./menuChoices";
import type { EditorProps } from "./types";
import { isVisualChoiceKey } from "./visualChoiceKeys";

// Its own .ts file, not Editor.tsx's export: a component file that also exports a helper loses Fast
// Refresh (scripts/check-refresh-exports.mjs). Editor draws these keys with their own editors.
export const ACCENT_KEY = "appearance.accent";
export const MODE_KEY = "appearance.mode";
export const LIQUID_GLASS_KEY = "appearance.liquidGlass";

/**
 * The face a row's editor has before it is used (EditorFace.tsx), for the kinds Editor draws as the
 * plain switch or menu: "switch" for a toggle, "menu" for a choice; null for every other editor,
 * which draws itself.
 */
export function editorFace(row: EditorProps["row"]): "switch" | "menu" | null {
  if (row.kind === "toggle")
    return row.key === LIQUID_GLASS_KEY || row.key === CLOUD_USE_MY_GITHUB_LOGIN_KEY ? null : "switch";
  if (row.kind === "choice")
    return row.key === ACCENT_KEY ||
      row.key === WORK_STYLE_KEY ||
      row.key === MODE_KEY ||
      isVisualChoiceKey(row.key) ||
      row.key === DEFAULT_MACHINE_SIZE_KEY ||
      row.key === CLOUD_GITHUB_AUTH_MODE_KEY
      ? null
      : "menu";
  return null;
}
