// Settings > Cloud > Cloud Workspaces: autocloud.localShare draws the shared LocalShareSlider (the
// chat's session info draws the same one), written through the settings store on release.
import { useStore } from "../context";
import { LocalShareSlider } from "../../../agent-session/acpmux/hybrid/LocalShareSlider";
import type { EditorProps } from "./types";

export const LOCAL_SHARE_KEY = "autocloud.localShare";

export function LocalShareEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  return (
    <LocalShareSlider
      value={typeof value === "number" ? value : null}
      disabled={disabled}
      labelId={labelId}
      onCommit={(percent) => void store.set(row.key, percent)}
    />
  );
}
