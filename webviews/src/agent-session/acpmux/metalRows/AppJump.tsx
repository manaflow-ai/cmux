// Jump to latest in Metal only (overTranscript.ts): the button is the page's, over the app's transcript, and where the
// reader is only the app knows. It says so with `{following}` (asked.ts) as it comes to the chat's end or leaves it; a
// press goes back as `pane.metalRows {jump: true}`. Everywhere else, and until the app said anything, the page's own.
import { useSyncExternalStore, type ComponentProps, type ComponentType } from "react";
import { postNative } from "../native";
import type { JumpToLatest } from "../transcript/JumpButtons";
import { appFollowing, subscribeMetalRows } from "./asked";
import { useMetalOnly } from "./overTranscript";
import { METAL_ROWS_OP } from "./schema";

type Button = ComponentProps<typeof JumpToLatest>;
type Props = Button & { button: ComponentType<Button> };

export function AppJump({ button: Jump, ...props }: Props) {
  const following = useSyncExternalStore(subscribeMetalRows, appFollowing, () => undefined);
  if (following === undefined) return <Jump {...props} />;
  return <Here {...props} button={Jump} following={following} />;
}

function Here({ button: Jump, following, ...props }: Props & { following: boolean }) {
  if (!useMetalOnly()) return <Jump {...props} />;
  // Mounted only while it shows: the app leaves it its place as it mounts (`useOverTranscriptReport`), so no fade.
  if (following && !props.needsYou?.elsewhere) return null;
  const jump = (focused: boolean) => {
    void postNative(METAL_ROWS_OP, { jump: true });
    props.onJump(focused);
  };
  return <Jump {...props} shown onJump={jump} />;
}
