// Settings > Accounts > Delete Account: the card in each step. One click never deletes: the panel opens,
// the button waits for the typed word, and this Mac's own dialog (not drawn here) asks last.
import { componentEntry } from "../../../gallery/format";
import type { AccountDeleteState } from "./AccountDeleteCard";

type Props = { state: AccountDeleteState };

async function load() {
  const { installCatalog } = await import("../strings");
  installCatalog((await import("../generated/strings.json")).default);
  const { AccountDeleteCardView } = await import("./AccountDeleteCard");
  return function AccountDeleteCardGallery({ state }: Props) {
    return (
      <section className="settings-page" style={{ padding: 16 }}>
        <AccountDeleteCardView state={state} onChange={() => {}} onDelete={() => {}} />
      </section>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.account-delete",
  title: "Delete Account",
  area: "Settings",
  height: 560,
  widths: { narrow: 520, normal: 760 },
  covers: ["pages/settings/components/AccountDeleteCard.tsx"],
  keywords: ["account", "delete", "remove", "close account"],
  load,
  styles: () => Promise.all([import("../page.css"), import("../tailwind.css")]),
  variants: {
    closed: { note: "The row: one button that only opens the panel.", props: { state: { kind: "closed" } } },
    open: {
      note: "The panel: what goes, and Delete My Account disabled until DELETE is typed.",
      props: { state: { kind: "open", typed: "" } },
    },
    typed: {
      note: "DELETE typed: the button is enabled; this Mac's dialog still asks.",
      props: { state: { kind: "open", typed: "DELETE" } },
    },
    deleting: { note: "The deletion running (it can take minutes).", props: { state: { kind: "deleting" } } },
    failed: {
      note: "The route refused: the reason, and the panel stays.",
      props: { state: { kind: "failed", typed: "DELETE", reason: "not signed in to cmux" } },
    },
    done: { note: "Deleted and signed out.", props: { state: { kind: "done" } } },
  },
});
