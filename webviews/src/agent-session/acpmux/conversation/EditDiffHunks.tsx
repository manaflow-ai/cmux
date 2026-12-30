// An opened edit's lines on @pierre/diffs: the body of an EditDiff card. EditDiff.tsx loads it after
// the page's first frame, so the page's first script parses without Pierre (bd cx-z9kz0).
import { useEffect, useMemo, useState } from "react";
import { observeRootAttributes } from "../../../ui/rootAttributeObserver";
import { getFiletypeFromFileName, getSingularPatch, setLanguageOverride } from "@pierre/diffs";
import { FileDiff, WorkerPoolContext } from "@pierre/diffs/react";
import type { TurnFile } from "../diff";
import { AGENT_DIFF_THEME, AGENT_DIFF_THEME_LIGHT, diffUnsafeCSS, registerAgentDiffTheme } from "../diffTheme";
import { isHighlighted } from "../shikiLanguages";
import { useT } from "../i18n";
import { codeCacheKey } from "./codeCacheKey";
import { paneHighlightPool } from "./highlightPool";
import { PIERRE_BLOCK_CSS } from "./sideways";

/// The pane's theme (applyAgentTheme) is light or dark; syntax colors follow it.
const paneThemeType = () =>
  document.documentElement.dataset.theme === "light" ? ("light" as const) : ("dark" as const);

/// Pierre paints its host in the page color; here it is clear, so the card's fill and ring show
/// around the lines. Changed lines keep their tints, which mix with transparent.
const cardUnsafeCSS = `${diffUnsafeCSS}
:host {
  --diffs-dark-bg: transparent;
  --diffs-light-bg: transparent;
  --diffs-font-size: var(--cv-codeblock-size, var(--cmux-diff-font-size, var(--text-detail)));
  --diffs-line-height: var(--cv-edit-diff-row);
  --diffs-font-family: var(--cv-mono);
  background: transparent;
}
[data-separator="line-info"] { height: var(--cv-edit-diff-separator); }
${PIERRE_BLOCK_CSS}`;

/// Pierre's options for an edit placed in its file (numbered) and for a bare fragment; `wrap` wraps
/// long lines (a hanging indent, `PIERRE_BLOCK_CSS`) instead of scrolling them sideways.
const DIFF_THEME = { dark: AGENT_DIFF_THEME, light: AGENT_DIFF_THEME_LIGHT } as const;
const THEME_ATTRS: readonly string[] = ["data-theme"];

function diffOptions(numbered: boolean, themeType: "light" | "dark", wrap: boolean) {
  return {
    theme: DIFF_THEME,
    themeType,
    diffStyle: "unified" as const,
    diffIndicators: "bars" as const,
    hunkSeparators: "line-info" as const,
    lineDiffType: "none" as const,
    overflow: wrap ? ("wrap" as const) : ("scroll" as const),
    // A fragment edit has no known place in its file, so its numbers would be made up.
    disableLineNumbers: !numbered,
    // The bundled page allows no WebAssembly.
    preferredHighlighter: "shiki-js" as const,
    disableFileHeader: true,
    unsafeCSS: cardUnsafeCSS,
  };
}

/// `patches` are the file's edits as patch text (`editPatch`), one per edit; `wrap` is the block's
/// Wrap lines (blockWrap.ts).
export function EditDiffHunks({ file, patches, wrap }: { file: TurnFile; patches: string[]; wrap: boolean }) {
  const t = useT();
  registerAgentDiffTheme();
  // The pane's theme can switch while the card is open; syntax colors follow it.
  const [themeType, setThemeType] = useState(paneThemeType);
  useEffect(() => observeRootAttributes(document, THEME_ATTRS, () => setThemeType(paneThemeType())), []);
  const options = useMemo(
    () => ({ numbered: diffOptions(true, themeType, wrap), fragment: diffOptions(false, themeType, wrap) }),
    [themeType, wrap],
  );
  // A tool call's update (its status, say) rebuilds the file; compared by text, an unchanged
  // edit keeps its parsed diff and does not paint again.
  const patchText = patches.join("\0");
  const detectedType = getFiletypeFromFileName(file.displayPath);
  const highlighted = isHighlighted(detectedType);
  const language = highlighted ? detectedType : "text";
  const workerPool = paneHighlightPool("none", language);
  const diffs = useMemo(() => {
    const rawPatches = patchText.split("\0");
    const out: ReturnType<typeof setLanguageOverride>[] = [];
    for (let i = 0; i < rawPatches.length; i += 1) {
      const patch = rawPatches[i]!;
      // Keyed by its patch text and language, so a card built again (scrolled back into view) draws its
      // highlight from the pool's cache, not plain lines until the worker answers (codeCacheKey.ts).
      const parsed = { ...getSingularPatch(patch), cacheKey: `diff:${codeCacheKey(patch, language)}` };
      out.push(highlighted ? parsed : setLanguageOverride(parsed, "text"));
    }
    return out;
  }, [patchText, highlighted, language]);
  return file.edits.map((edit, index) =>
    edit.hunks.length ? (
      <WorkerPoolContext.Provider key={edit.toolId + index} value={workerPool}>
        <FileDiff fileDiff={diffs[index]!} options={edit.numbered ? options.numbered : options.fragment} />
      </WorkerPoolContext.Provider>
    ) : (
      <div key={edit.toolId + index} className="cv-edit-diff__empty">
        {t("changes.noLineChanges")}
      </div>
    ),
  );
}
