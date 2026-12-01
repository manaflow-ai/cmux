// l10n-allow-file: gallery-only sample labels, not shipped UI.
import { componentEntry } from "../../../gallery/format";
import { KeyHint } from "../../../ui/KeyHint";
import type { Play } from "../../../gallery/play";
import { ChatMenu } from "./ChatHeaderTools";
import { menuGroups, type ChatMenuItem } from "./chatHeaderToolsModel";
import { ThreadTitle } from "./ThreadTitle";
import { FORK_ICON } from "../../../chat/transcript/icons/forkIcon";

// The ⋮ menu's rows the title menu used to hold (the rest of the real menu is left out here).
const menuRows = (move: "local" | "cloud", targets: readonly string[]): ChatMenuItem[] =>
  menuGroups(
    [{ key: "rename", label: "Rename", icon: "action.edit", accelerator: "R", onSelect: () => undefined }],
    [
      { key: "newTerminal", label: "New terminal", icon: "terminal", onSelect: () => undefined },
      { key: "newBrowser", label: "New browser", icon: "browser", onSelect: () => undefined },
      { key: "fork", label: "Fork", icon: FORK_ICON, accelerator: "F", onSelect: () => undefined },
    ],
    [
      {
        key: "moveMachine",
        label: move === "local" ? "Move to machine" : "Bring Back Local",
        icon: "machine.remote",
        children:
          move === "local"
            ? targets.map((label) => ({ key: label, label, onSelect: () => undefined }))
            : [{ key: move, label: "Bring Back Local", onSelect: () => undefined }],
      },
    ],
    [
      { key: "archive", label: "Archive", icon: "inbox", onSelect: () => undefined },
      { key: "delete", label: "Delete", icon: "action.delete", onSelect: () => undefined },
    ],
  );

function TitleMenuGallery({
  title,
  move,
  targets,
  treatment,
  trail,
}: {
  title: string;
  move: "local" | "cloud";
  targets: readonly string[];
  treatment: string;
  trail?: readonly string[];
}) {
  return (
    <div className={`acpmux-shell acpmux-thread-title-gallery acpmux-thread-title-gallery--${treatment}`}>
      <header className="acpmux-header">
        <div className="acpmux-header-status-slot">
          <ThreadTitle title={title} onRename={() => undefined} trail={trail} />
        </div>
        <div className="acpmux-header-tools">
          <ChatMenu items={() => menuRows(move, targets)} registerPickerLabel={null} />
        </div>
      </header>
      <main className="acpmux-thread-title-gallery-copy">
        <p>
          The title is plain text; double-click it (or <KeyHint keys="⌘R" />) to rename. ⋮ holds the chat's actions.
        </p>
        <p className="acpmux-muted">
          Move uses the chat’s existing Cloud transfer path; Delete purges the session and closes the tab.
        </p>
      </main>
    </div>
  );
}

const open: Play = async (ctx) => {
  await ctx.click({ selector: ".acpmux-header-tools button" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menu"]'));
};

export default componentEntry<{
  title: string;
  move: "local" | "cloud";
  targets: readonly string[];
  treatment: string;
  trail?: readonly string[];
}>({
  id: "agent-pane.thread-title",
  title: "Chat title",
  area: "Agent pane",
  pane: true,
  height: 240,
  widths: { narrow: 360, normal: 520, wide: 760 },
  anchors: [{ selector: ".acpmux-thread-title-gallery" }],
  covers: [
    "agent-session/acpmux/header/ThreadTitle.tsx#ThreadTitle",
    "agent-session/acpmux/header/ChatHeaderTools.tsx#ChatMenu",
  ],
  styles: () => Promise.all([import("../styles.css"), import("./header.css"), import("./ThreadTitle.gallery.css")]),
  load: async () => TitleMenuGallery,
  variants: {
    "local-plain": {
      props: {
        title: "Phone to computer connection",
        move: "local",
        targets: ["Build Mac", "Review Mac"],
        treatment: "plain",
      },
      play: open,
      note: "Local chat: the submenu lists eligible Cloud machines from the host, and Delete purges then closes the tab.",
    },
    "remote-glass": {
      props: { title: "Review remote agent output", move: "cloud", targets: [], treatment: "glass" },
      play: open,
      note: "Cloud chat: Bring Back Local uses the same existing transfer path as the environment picker.",
    },
    "path-on": {
      props: {
        title: "Fix the login redirect",
        move: "local",
        targets: ["Build Mac"],
        treatment: "plain",
        trail: ["cmux", "lane/fix-login"],
      },
      note: "Header Path on (agentPane.display.headerBreadcrumb): repo / branch / title as one monospace path, the slashes fainter. Double-click the title to rename.",
    },
    "path-long": {
      props: {
        title: "Investigate the flaky reconnect path across the build fleet",
        move: "local",
        targets: ["Build Mac"],
        treatment: "compact",
        trail: ["platform-services", "feature/reconnect-backoff-and-jitter"],
      },
      note: "Header Path on, narrow: the repository and branch shrink first, so the title keeps its room.",
    },
    "compact-long": {
      props: {
        title: "Investigate the flaky reconnect path across the build fleet",
        move: "local",
        targets: ["Build Mac"],
        treatment: "compact",
      },
      play: open,
      note: "Narrow header treatment: a long title ellipsizes and the ⋮ menu stays reachable.",
    },
  },
});
