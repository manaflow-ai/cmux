import custom from "./cmuxIconsCustom.json";
import { bundledIconPack, overlaidIconPack } from "./iconPack";
import type { IconPack } from "./types";

/// The bundled pack with the cmux custom family laid over it (Debug Settings `icons.family` = custom).
/// Kept in its own module so pages that never enable `data-icon-family="custom"` do not bundle or
/// merge `cmuxIconsCustom.json` on cold startup.
export const customIconPack = overlaidIconPack(bundledIconPack, custom as IconPack);
