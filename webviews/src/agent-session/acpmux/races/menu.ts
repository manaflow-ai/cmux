import type { ChatMenuItem } from "../header/chatHeaderToolsModel";
import type { Translate } from "../i18n";

/** A conversation action; developer tools keep their own surface. */
export function raceToolsMenu(openRace: (() => void) | undefined, t: Translate): ChatMenuItem | undefined {
  return openRace ? { key: "race", label: t("race.open"), icon: "code", onSelect: openRace } : undefined;
}
