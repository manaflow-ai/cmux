// l10n-allow-file: public sample branches in gallery fixtures, not shipped copy.
import { componentEntry } from "./gallery/format";
import type { Play } from "./gallery/play";
import type { DiffTransport } from "./diff/transport";
import type { DiffResult } from "./diff/generated/protocol";

type Props = { state: "pending" | "loaded" | "empty" | "error" };
const open: Play = async (ctx) => {
  await ctx.click({ selector: "#base-picker-button" });
  await ctx.waitFor(() => ctx.document.querySelector(".base-picker-popover"));
};
export default componentEntry<Props>({
  id: "diff.branch-picker-loading",
  title: "Branch picker loading",
  area: "Pages",
  height: 320,
  widths: { narrow: 320, normal: 480, wide: 680 },
  covers: ["BranchBasePicker.tsx#BranchBasePicker"],
  styles: () => import("./styles.css"),
  load: async () => {
    const { BranchBasePicker } = await import("./BranchBasePicker");
    const { createDiffViewerLabelResolver } = await import("./labels");
    return function BranchPickerFixture({ state }: Props) {
      const transport: DiffTransport = {
        request: () => {
          if (state === "pending") return new Promise<DiffResult>(() => {});
          if (state === "error") return Promise.reject(new Error("fixture fetch failure"));
          return Promise.resolve({
            type: "branches",
            value: {
              groups:
                state === "empty"
                  ? []
                  : [
                      {
                        id: "branches",
                        label: "Branches",
                        rows: ["main", "release", "feature/search", "fix/keyboard"].map((ref) => ({
                          ref,
                          label: ref,
                        })),
                      },
                    ],
            },
          });
        },
        subscribe: () => () => {},
        openResource: async () => new Response(),
        close: () => {},
      };
      return (
        <BranchBasePicker
          picker={{
            repoRoot: "/sample/atlas",
            capabilityToken: "sample",
            headRef: "feature/search",
            currentRef: "main",
            currentReason: "default",
            confidence: "high",
            aheadBehind: null,
            refsURL: "/sample/refs",
            regenerateURLTemplate: "/sample/diff/{ref}",
          }}
          transport={transport}
          label={createDiffViewerLabelResolver(undefined, { language: "en" })}
          onNavigate={() => {}}
          onSelectBranchBase={() => {}}
        />
      );
    };
  },
  variants: {
    pending: {
      note: "The first branch request has not answered.",
      props: { state: "pending" },
      play: open,
    },
    loaded: {
      note: "Four branches have arrived in their existing option rows.",
      props: { state: "loaded" },
      play: open,
    },
    empty: {
      note: "An empty result keeps the existing no-match message.",
      props: { state: "empty" },
      play: open,
    },
    error: {
      note: "A failed request keeps the existing error message.",
      props: { state: "error" },
      play: open,
    },
  },
});
