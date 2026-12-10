// l10n-allow-file: gallery-only design study, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { InlineAccountDesign } from "./InlineAccountDesigns";

export default componentEntry<{ design: InlineAccountDesign }>({
  id: "agent-pane.inline-account-designs",
  title: "Sign in and out of a provider account next to the composer (designs)",
  area: "Agent pane",
  experimental: true,
  pane: true,
  covers: ["agent-session/acpmux/InlineAccountDesigns.tsx#InlineAccountDesigns"],
  styles: () =>
    Promise.all([
      import("./styles.css"),
      import("./quickModelColumns.css"),
      import("./InlineAccountDesigns.gallery.css"),
    ]),
  load: () => import("./InlineAccountDesigns").then((module) => module.InlineAccountDesigns),
  widths: { narrow: 420, normal: 900 },
  height: 420,
  variants: {
    "row-action": {
      note: "Picked, and the one that ships: the model picker's accounts panel (one click from every composer: New Tab, a chat, the picker) shows a quiet Sign out on the hovered or focused row, the daemon's own sign-out Settings runs. Signed out, the composer's strip (UnsignedTopStrip) opens the picker's Add account in place. No new surface, no extra click, nothing drawn until you point at a row.",
      props: { design: "row-action" },
    },
    "trailing-menu": {
      note: "A ⋯ on each row opens Use / Sign out / Remove. Complete, but a second popover inside a popover, and a menu for one action most of the time.",
      props: { design: "trailing-menu" },
    },
    "composer-chip": {
      note: "An account chip beside the model button with its own menu. Most visible, but a second control in a composer bar that already holds model, effort and attachments, and it splits account from model, which the picker keeps together.",
      props: { design: "composer-chip" },
    },
    "footer-manage": {
      note: "The panel stays pick-only; a Manage… footer opens a sheet with Use, Sign out and Remove. Mirrors Settings, but sign-out is two clicks away and leaves the composer's context.",
      props: { design: "footer-manage" },
    },
  },
});
