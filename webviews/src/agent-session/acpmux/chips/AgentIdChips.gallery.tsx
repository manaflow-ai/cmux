// l10n-allow-file: gallery fixtures (sample reply), not shipped UI.
// A helper or session id in a reply is an agent chip, never a GitHub commit (Leo 2026-12-10, of
// "went to helper e1719a86" drawn as a commit: "this shouldn't be linked to the github then.
// linking to helpers maybe can be special? idk").
import { componentEntry } from "../../../gallery/format";
import type { AgentIdLook } from "./TextIdChip";

export default componentEntry<{ look: AgentIdLook | "before" }>({
  id: "agent-pane.agent-id-chips",
  title: "Helper and session ids in a reply",
  area: "Agent pane",
  height: 160,
  widths: { narrow: 360, normal: 640, wide: 860 },
  covers: ["agent-session/acpmux/chips/TextIdChip.tsx#AgentIdChip"],
  load: () => import("./AgentIdChipPreview").then((module) => module.AgentIdChipPreview),
  styles: () =>
    Promise.all([
      import("../../shared/styles.css"),
      import("../styles.css"),
      import("../conversation/conversation.css"),
      import("./chips.css"),
    ]),
  variants: {
    before: {
      props: { look: "before" },
      note: "Before: the helper id e1719a86 drew as a GitHub commit chip of the chat's repository.",
    },
    glyph: {
      props: { look: "glyph" },
      note: "Chosen: the agent mark and the id in a quiet inset pill; it opens the helper's or session's chat when cmux knows it.",
    },
    mono: {
      props: { look: "mono" },
      note: "Alternative: the id alone in code type with a dotted underline. Quietest, but reads as any code span.",
    },
    tag: {
      props: { look: "tag" },
      note: "Alternative: the pill tinted with the accent. Easiest to spot, louder than a pull request chip.",
    },
  },
});
