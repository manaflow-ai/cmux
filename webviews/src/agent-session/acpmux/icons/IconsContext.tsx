import { useMemo, type ReactNode } from "react";
import { bundledIconPack } from "../../../chat/transcript/icons/iconPack";
import type { IconAccent, IconPack } from "../../../chat/transcript/icons/types";
import { IconsContext } from "../../../chat/transcript/icons/iconsContextModel";
/// The pack and accent every Icon below draws with. Without a provider icons use the bundled pack.
export function IconsProvider({
  pack = bundledIconPack,
  accent = "none",
  children,
}: {
  pack?: IconPack;
  accent?: IconAccent;
  children: ReactNode;
}) {
  const value = useMemo(() => ({ pack, accent }), [pack, accent]);
  return <IconsContext.Provider value={value}>{children}</IconsContext.Provider>;
}
