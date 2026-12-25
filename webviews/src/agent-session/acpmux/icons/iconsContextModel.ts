import { createContext, useContext, useEffect, useMemo, useSyncExternalStore } from "react";
import {
  bundledIconPack,
  documentIconFamily,
  loadCustomIconPack,
  loadedCustomIconPack,
  subscribeIconFamily,
} from "./iconPack";
import type { IconAccent, IconPack } from "./types";

export interface IconsValue {
  pack: IconPack;
  accent: IconAccent;
}

export const IconsContext = createContext<IconsValue>({ pack: bundledIconPack, accent: "none" });

/// The page's icon family (`data-icon-family`), live: a pooled page learns it when claimed.
function useDocumentIconFamily(): string | undefined {
  return useSyncExternalStore(subscribeIconFamily, documentIconFamily, () => undefined);
}

function useLoadedCustomIconPack(): IconPack | undefined {
  return useSyncExternalStore(subscribeIconFamily, loadedCustomIconPack, () => undefined);
}

/// The pack and accent to draw with. Where the bundled pack applies and the host chose the cmux custom
/// family (Debug Settings `icons.family`), the custom drawings load on demand and replace it.
export function useIcons(): IconsValue {
  const value = useContext(IconsContext);
  const family = useDocumentIconFamily();
  const customPack = useLoadedCustomIconPack();
  const needsCustom = family === "custom" && value.pack === bundledIconPack;
  useEffect(() => {
    if (needsCustom && !customPack) void loadCustomIconPack();
  }, [needsCustom, customPack]);
  return useMemo(
    () => (needsCustom && customPack ? { ...value, pack: customPack } : value),
    [value, needsCustom, customPack],
  );
}
