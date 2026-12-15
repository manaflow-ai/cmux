import { useId, type CSSProperties } from "react";
import { renderIconSvg } from "../../agent-session/acpmux/icons/IconSvg";
import type { IconLayer } from "../../agent-session/acpmux/icons/types";
import { SIDEBAR_CHAT_ICONS, type SidebarChatIconName } from "./sidebarChatIcons";

/// Renders one of the 3 registry icons used by sidebar-chats through the shared `renderIconSvg`
/// helper without pulling the full 442 kB `cmuxIcons.json` catalog into every sidebar chat block.
export function SidebarChatIcon({
  name,
  selected = false,
  size = 16,
  row = false,
  className,
  title,
  color,
  style,
}: {
  name: SidebarChatIconName;
  selected?: boolean;
  size?: number;
  row?: boolean;
  className?: string;
  title?: string;
  color?: string;
  style?: CSSProperties;
}) {
  const id = useId();
  const entry = SIDEBAR_CHAT_ICONS[name];
  const layers = (selected ? entry.solid : entry.line) as unknown as IconLayer[];
  return renderIconSvg({
    id,
    name,
    layers,
    selected,
    size,
    row,
    className,
    title,
    color,
    style,
  });
}
