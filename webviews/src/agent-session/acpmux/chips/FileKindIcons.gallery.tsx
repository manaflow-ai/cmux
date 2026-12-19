// l10n-allow-file: public gallery comparison entry for inline file-type language icon variants.
import { componentEntry, type ChipHostFixture } from "../../../gallery/format";
import type { FileKindIconsPreviewMode } from "../../../gallery/fixtures/FileKindIconsPreview";
import { fileKindIcon } from "./fileKindIcon.experiment";

const SAMPLE_PATHS = [
  "/example/repo/crates/agent/src/agent_guidance.rs",
  "/example/repo/crates/agent/src/code_mode.rs",
  "/example/repo/webviews/src/RenderCard.tsx",
  "/example/repo/Sources/FilePageProvider.swift",
  "/example/repo/docs/motion_previews_gifs.md",
  "/example/repo/outputs/side-by-side-dark.html",
  "/example/repo/package.json",
  "/example/repo/scripts/deploy.sh",
  "/example/repo/webviews/src/runtime.mjs",
  "/example/repo/tools/sync_worker.py",
  "/example/repo/cmd/router.go",
  "/example/repo/webviews/src/chips.css",
  "/example/repo/Cargo.toml",
  "/example/repo/db/schema.sql",
  "/example/repo/assets/preview.png",
  "/example/repo/assets/demo.mov",
  "/example/repo/logs/server.log",
  "/example/repo/docs/notes.txt",
  "/example/repo/Makefile",
] as const;

const chipHost: ChipHostFixture = {
  paths: Object.fromEntries(SAMPLE_PATHS.map((filePath) => [filePath, { place: "root" as const, folder: false }])),
};

export default componentEntry<{ mode: FileKindIconsPreviewMode }>({
  id: "agent-pane.file-kind-icons",
  title: "Inline file-type language icons",
  area: "Agent pane",
  height: 540,
  widths: { narrow: 420, normal: 980, wide: 1240 },
  covers: [
    "agent-session/acpmux/chips/FileKindIcon.tsx#FileKindIcon",
    "agent-session/acpmux/chips/FileLangGlyph.tsx#FileLangGlyph",
  ],
  load: () => import("../../../gallery/fixtures/FileKindIconsPreview").then((module) => module.FileKindIconsPreview),
  styles: () =>
    Promise.all([
      import("../../shared/styles.css"),
      import("../styles.css"),
      import("../conversation/conversation.css"),
      import("./chips.css"),
      import("../../../gallery/fixtures/fileKindIcons.gallery.css"),
    ]),
  variants: {
    "side-by-side": {
      chipHost,
      props: { mode: "side-by-side" },
      note: "All 3 inline language-icon variants side by side (Brand Color, Muted Tint, Monochrome) across realistic dense prose and the full 14px icon set.",
    },
    "wallpaper-glass": {
      chipHost,
      props: { mode: "wallpaper-glass" },
      note: "The same 3 variants over a frosted wallpaper glass chat surface to check legibility and visual quietness.",
    },
    "brand-color": {
      chipHost,
      props: { mode: "lang-brand" },
      note: "Variant A — Crisp Brand Color (Antigravity-style).",
    },
    "muted-tint": {
      chipHost,
      props: { mode: "lang-muted" },
      note: "Variant B — Harmonized Muted Tint.",
    },
    monochrome: {
      chipHost,
      props: { mode: "lang-mono" },
      note: "Variant C — Crisp Monochrome Glyphs.",
    },
  },
  experiment: { definition: fileKindIcon, script: [{ name: "Side by side", run: async () => undefined }] },
});
