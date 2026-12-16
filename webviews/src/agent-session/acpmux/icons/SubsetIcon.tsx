// Lightweight icon renderer backed by a caller-supplied static subset of cmuxIcons.json.
// Reuses renderIconSvg directly without importing iconPack.ts or bundling the 438 kB icon catalog.
import { useId, type CSSProperties } from "react";
import type { IconLayerPaint } from "./iconLayers";
import { renderIconSvg } from "./IconSvg";
import type { IconLayer, IconPack } from "./types";

export type SubsetIconEntry = IconPack["icons"][string];
export type SubsetIconCatalog = Readonly<Record<string, SubsetIconEntry>>;

const PLACEHOLDER: IconLayer[] = [{ d: "M5 5L19 5L19 19L5 19Z", op: "stroke", w: 1.5, dash: [2, 2] }];
const MISSING_ICON = "icon.missing";

export function SubsetIcon({
  catalog,
  name,
  selected = false,
  size = 16,
  row = false,
  fit = false,
  title,
  className,
  color,
  style,
  layerPaint,
}: {
  catalog: SubsetIconCatalog;
  name: string;
  selected?: boolean;
  size?: number;
  row?: boolean;
  fit?: boolean;
  title?: string;
  className?: string;
  color?: string;
  style?: CSSProperties;
  layerPaint?: IconLayerPaint;
}) {
  const id = useId();
  const entry = Object.hasOwn(catalog, name)
    ? catalog[name]
    : Object.hasOwn(catalog, MISSING_ICON)
      ? catalog[MISSING_ICON]
      : undefined;
  const layers = entry ? (selected ? entry.solid : entry.line) : PLACEHOLDER;
  return renderIconSvg({
    id,
    name,
    layers,
    selected,
    size,
    row,
    fit,
    title,
    className,
    color,
    style,
    layerPaint,
  });
}
