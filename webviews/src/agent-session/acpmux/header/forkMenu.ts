import type { ChatMenuItem } from "./chatHeaderToolsModel";
import type { Translate } from "../i18n";
import { openForkMenu } from "../conversation/messageMenu";
import { FORK_ICON } from "../icons/forkIcon";

/** Primary Fork is a leaf action; Option-click opens destination selection (also available in ⌘K). */
export function forkMenuRows(
  throughSeq: number,
  fork: () => void,
  t: Translate,
  choose = openForkMenu,
): ChatMenuItem[] {
  return [
    {
      key: "fork",
      label: t("chatMenu.fork"),
      icon: FORK_ICON,
      onSelect: (event) => {
        if (event?.altKey && choose(throughSeq, event.currentTarget)) return;
        fork();
      },
    },
  ];
}
