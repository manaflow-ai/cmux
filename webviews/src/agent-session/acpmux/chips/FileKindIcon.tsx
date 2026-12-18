// A file chip's icon by the file's kind or language (fileKindIcon.experiment.ts): defaults to
// generic typed icons (page, braces, terminal) while `experiments.fileLanguageIcons` (Settings >
// Advanced > Experiments, off by default) switches live to crisp 14px brand-colored language glyphs.
import { useContext } from "react";
import { useExperimentArm } from "../../../experiments/useExperimentArm";
import { CodeBrackets, FileDoc, TerminalSquare } from "../conversation/icons";
import { FileLangGlyph } from "./FileLangGlyph";
import { fileKindIcon } from "./fileKindIcon.experiment";
import { FileKindIconArmContext, fileKind, fileLang, isLanguageIconArm } from "./fileKindIconModel";

export function FileKindIcon({ path, size = 16, className }: { path: string; size?: number; className?: string }) {
  const override = useContext(FileKindIconArmContext);
  const settingArm = useExperimentArm(fileKindIcon);
  const arm = override ?? settingArm;
  if (isLanguageIconArm(arm)) {
    const kind = fileKind(path);
    const lang = fileLang(path);
    const iconSize = size === 16 ? 14 : size;
    const classes =
      `${className ?? ""} cv-file-kind--${kind} cv-file-lang cv-file-lang--${lang} cv-file-lang--${arm}`.trim();
    return <FileLangGlyph lang={lang} size={iconSize} className={classes} />;
  }
  const kind = arm === "page" ? "doc" : arm === "code-only" && fileKind(path) === "log" ? "code" : fileKind(path);
  const props = { size, strokeWidth: 1.1, className: `${className ?? ""} cv-file-kind--${kind}`.trim() };
  if (kind === "code") return <CodeBrackets {...props} />;
  if (kind === "log") return <TerminalSquare {...props} />;
  return <FileDoc {...props} />;
}
