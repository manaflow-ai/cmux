// A row that applies only while another key's switch is on: drawn dimmed and inert while it is off.
import { useSettingsSelector } from "./context";
import { valueOf } from "./store";

/** Row key -> the toggle key it depends on. AutoCloud's share of this Mac means nothing while
 * AutoCloud (`cloud.autoCloud`, default off) is off (Leo, 2026-11-29: the slider sits next to it). */
export const ROW_GATES: Readonly<Record<string, string>> = {
  "autocloud.localShare": "cloud.autoCloud",
};

/** Whether `key`'s gate switch is off now (false for a row with no gate). */
export function useGatedOff(key: string): boolean {
  const gate = ROW_GATES[key];
  return useSettingsSelector((state) => gate !== undefined && valueOf(state, gate) !== true);
}
