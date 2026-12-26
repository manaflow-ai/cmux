// l10n-allow-file: gallery fixtures, not shipped UI.
//
// A Cloud chat whose turn ended because Cloud no longer held the person's model login (CloudSignInLost.tsx): all the
// words, a key, and the short words under a chat whose text already says what happened.
import type { ComponentProps } from "react";
import { componentEntry } from "../../gallery/format";
import type { CloudSignInLost } from "./CloudSignInLost";

type Props = ComponentProps<typeof CloudSignInLost>;
const base: Props = {
  login: "claude",
  said: false,
  onContinue: async () => undefined,
  onDismiss: () => undefined,
};

export default componentEntry<Props>({
  id: "agent-pane.cloud-sign-in-lost",
  title: "Cloud chat: sign-in lost under a turn",
  area: "Agent pane",
  pane: true,
  height: 130,
  widths: { narrow: 360, normal: 620, wide: 760 },
  covers: ["agent-session/acpmux/CloudSignInLost.tsx"],
  keywords: ["cloud", "sign in", "login", "continue", "stopped"],
  load: async () => {
    const { CloudSignInLost: Notice } = await import("./CloudSignInLost");
    return function GalleryCloudSignInLost(props: Props) {
      return (
        <div className="acpmux-shell">
          <Notice {...props} />
        </div>
      );
    };
  },
  styles: () => import("./styles.css"),
  variants: {
    card: { note: "Claude sign-in, all the words, Continue and Dismiss.", props: base },
    "card-key": { note: "The person's own OpenAI key.", props: { ...base, login: "codex" } },
    "card-said": { note: "The chat's text ends with the words already.", props: { ...base, said: true } },
    "card-view-only": { note: "A pane that may not send: no Continue.", props: { ...base, onContinue: undefined } },
  },
});
