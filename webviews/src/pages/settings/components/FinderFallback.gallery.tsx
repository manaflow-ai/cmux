// l10n-allow-file: gallery fixtures (the cmux picker's sample button), not shipped UI.
// Choose in Finder… beside the cmux picker's own button, in the Background card's Folder pane.
// Shipped: button (FinderFallback.tsx says why).
import { componentEntry } from "../../../gallery/format";
import { Button } from "../../../ui/Button";
import { FinderFallback, type FinderFallbackDesign } from "./FinderFallback";

type Props = { design: FinderFallbackDesign; folder: boolean };

function FinderFallbackFixture({ design, folder }: Props) {
  return (
    <div className="bg-pop-custom-pane" data-bg-pane="folder" style={{ padding: 16, maxWidth: 420 }}>
      <div className="bg-pop-custom-desc">
        {folder ? "Shuffling from Wallpapers." : "Rotate automatically through images in a local folder."}
      </div>
      <div className="bg-pop-folder-actions">
        <FinderFallback design={design} onChoose={() => undefined}>
          <Button type="button" variant="subtle" size="sm">
            {folder ? "Change folder…" : "Choose folder…"}
          </Button>
        </FinderFallback>
      </div>
    </div>
  );
}

export default componentEntry<Props>({
  id: "settings.finder-fallback",
  title: "Background: Choose in Finder",
  area: "Settings",
  height: 160,
  widths: { narrow: 360, normal: 480 },
  covers: ["pages/settings/components/FinderFallback.tsx#FinderFallback"],
  load: async () => {
    const { installCatalog } = await import("../strings");
    installCatalog((await import("../generated/strings.json")).default);
    return FinderFallbackFixture;
  },
  styles: () => import("../page.css"),
  variants: {
    button: {
      note: "Shipped: a second labeled button after the cmux picker's.",
      props: { design: "button", folder: false },
    },
    "button-active-folder": { note: "Shipped, with a folder shuffling.", props: { design: "button", folder: true } },
    link: { note: "A quiet line under the picker's button.", props: { design: "link", folder: false } },
    icon: {
      note: "A Finder icon fused to the picker's button; its name in a tooltip.",
      props: { design: "icon", folder: false },
    },
  },
});
