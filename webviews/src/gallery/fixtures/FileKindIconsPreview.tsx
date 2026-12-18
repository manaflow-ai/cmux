// l10n-allow-file: public gallery comparison fixture for inline file-type language icon variants.
import { PathChip } from "../../agent-session/acpmux/chips/LinkChips";
import { FileKindIconArmContext, type LanguageIconArm } from "../../agent-session/acpmux/chips/fileKindIconModel";

export type FileKindIconsPreviewMode = "side-by-side" | "wallpaper-glass" | LanguageIconArm;

type VariantSpec = {
  arm: LanguageIconArm;
  badge: string;
  title: string;
  subtitle: string;
};

const VARIANTS: readonly VariantSpec[] = [
  {
    arm: "lang-brand",
    badge: "Variant A",
    title: "Crisp Brand Color",
    subtitle: "Antigravity-style recognizable brand hues at 14px, baseline-aligned, zero pill box.",
  },
  {
    arm: "lang-muted",
    badge: "Variant B",
    title: "Harmonized Muted Tint",
    subtitle: "Desaturated & luminance-matched so dense paragraphs stay calm on dark & glass.",
  },
  {
    arm: "lang-mono",
    badge: "Variant C",
    title: "Crisp Monochrome Glyphs",
    subtitle: "Language-specific silhouettes in uniform ink — distinct at a glance, zero color noise.",
  },
];

const SPECIMEN_PATHS: readonly { path: string; label?: string }[] = [
  { path: "/example/repo/crates/agent/src/agent_guidance.rs" },
  { path: "/example/repo/Sources/FilePageProvider.swift" },
  { path: "/example/repo/webviews/src/RenderCard.tsx" },
  { path: "/example/repo/webviews/src/runtime.mjs" },
  { path: "/example/repo/tools/sync_worker.py" },
  { path: "/example/repo/cmd/router.go" },
  { path: "/example/repo/docs/motion_previews_gifs.md" },
  { path: "/example/repo/outputs/side-by-side-dark.html" },
  { path: "/example/repo/webviews/src/chips.css" },
  { path: "/example/repo/package.json" },
  { path: "/example/repo/Cargo.toml" },
  { path: "/example/repo/scripts/deploy.sh" },
  { path: "/example/repo/db/schema.sql" },
  { path: "/example/repo/assets/preview.png" },
  { path: "/example/repo/assets/demo.mov" },
  { path: "/example/repo/logs/server.log" },
  { path: "/example/repo/docs/notes.txt" },
  { path: "/example/repo/Makefile" },
];

function VariantCard({ spec }: { spec: VariantSpec }) {
  return (
    <FileKindIconArmContext.Provider value={spec.arm}>
      <section className={`fki-card fki-card--${spec.arm}`}>
        <header className="fki-card__header">
          <div className="fki-card__eyebrow">{spec.badge}</div>
          <h3 className="fki-card__title">{spec.title}</h3>
          <p className="fki-card__subtitle">{spec.subtitle}</p>
        </header>

        <div className="cv-md fki-card__prose">
          <p>
            Updated <PathChip path="/example/repo/crates/agent/src/agent_guidance.rs" /> and{" "}
            <PathChip path="/example/repo/crates/agent/src/code_mode.rs" line={204} label="code_mode.rs:204-301" /> to
            emit structured path links, then wired <PathChip path="/example/repo/webviews/src/RenderCard.tsx" /> and{" "}
            <PathChip path="/example/repo/Sources/FilePageProvider.swift" /> so clicks open the target line directly.
          </p>
          <p>
            Documented the flow in <PathChip path="/example/repo/docs/motion_previews_gifs.md" />, verified the
            comparison harness in <PathChip path="/example/repo/outputs/side-by-side-dark.html" />, updated scripts in{" "}
            <PathChip path="/example/repo/package.json" />, and checked the rollout helper{" "}
            <PathChip path="/example/repo/scripts/deploy.sh" />.
          </p>
        </div>

        <div className="fki-specimen">
          <div className="fki-specimen__label">Full inline icon set (14px)</div>
          <div className="fki-specimen__grid">
            {SPECIMEN_PATHS.map((item) => (
              <span key={item.path} className="fki-specimen__item">
                <PathChip path={item.path} label={item.label} />
              </span>
            ))}
          </div>
        </div>
      </section>
    </FileKindIconArmContext.Provider>
  );
}

export function FileKindIconsPreview({ mode = "side-by-side" }: { mode?: FileKindIconsPreviewMode }) {
  const glass = mode === "wallpaper-glass";
  const single = mode === "lang-brand" || mode === "lang-muted" || mode === "lang-mono";
  const shown = single ? VARIANTS.filter((item) => item.arm === mode) : VARIANTS;

  return (
    <div className={`fki-stage${glass ? " is-wallpaper" : ""}${single ? " is-single" : ""}`}>
      {glass ? <div className="fki-wallpaper" aria-hidden="true" /> : null}
      <div className={`fki-sheet${glass ? " is-wallpaper" : ""}`}>
        <div className={`fki-grid${single ? " is-single" : ""}`}>
          {shown.map((spec) => (
            <VariantCard key={spec.arm} spec={spec} />
          ))}
        </div>
      </div>
    </div>
  );
}
