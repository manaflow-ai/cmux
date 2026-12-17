import { useId, type CSSProperties } from "react";
import { renderIconSvg } from "./IconSvg";
import type { IconLayer } from "./types";
import { VIEWER_ICONS, type ViewerIconName } from "./viewerIcons";

/// Renders one of the 7 registry icons used by viewer overlays through the shared `renderIconSvg`
/// helper without pulling the full 462 kB `cmuxIcons.json` catalog into viewer bundles.
export function ViewerIcon({
  name,
  selected = false,
  size = 16,
  className,
  title,
  color,
  style,
}: {
  name: ViewerIconName;
  selected?: boolean;
  size?: number;
  className?: string;
  title?: string;
  color?: string;
  style?: CSSProperties;
}) {
  const id = useId();
  const entry = VIEWER_ICONS[name];
  const layers = (selected ? entry.solid : entry.line) as unknown as IconLayer[];
  return renderIconSvg({
    id,
    name,
    layers,
    selected,
    size,
    className,
    title,
    color,
    style,
  });
}
