// Session Info's Outputs, drawn by the App (OutputsSection.tsx): the chat's documents (open in the
// side panel), its gallery, its files (each opens its diff) and the web links its replies gave, after the
// pull requests, issues and commits it produced (producedLinks.ts), as the page's Outputs lists them.
import type { Translate } from "../../i18n";
import type { Artifact } from "../../conversation/artifactPreview";
import type { TurnFile } from "../../diff";
import type { OutputFile } from "../chatOutputs";
import { filesWithoutPreview, OUTPUTS_SHOWN, type OutputArtifact, type OutputLink } from "../outputsSectionModel";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection } from "./model";
import { nativeExternalUrl, safeExternalUrl } from "./links";
import { producedLabel, type ProducedLink } from "../producedLinks";
import { openOnGitHub } from "../pullRequestDiff";

export type OutputsInput = {
  files: readonly TurnFile[];
  linkedFiles?: readonly OutputFile[];
  onOpenPath?: (path: string) => void;
  links: readonly OutputLink[];
  /// The pull requests, issues and commits the chat produced (producedLinks.ts).
  produced?: readonly ProducedLink[];
  /// The chat folder's `owner/name`: another repository's row names it.
  repository?: string;
  /// How many images and renders the gallery holds.
  artifacts: number;
  /// The documents the chat produced (`outputArtifacts`).
  documents?: readonly OutputArtifact[];
  onOpenFile?: (path: string) => void;
  onOpenArtifacts?: () => void;
  onOpenDocument?: (artifact: Artifact) => void;
  /// Opens a link (the web rows' `href`).
  onOpenUrl?: (url: string) => void;
  /// The section is unfolded (`sections.outputs`).
  open: boolean;
  expanded?: boolean;
  onExpandedChange?: (expanded: boolean) => void;
};

export function outputsSection(
  input: OutputsInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const {
    files: listedFiles,
    linkedFiles = [],
    links,
    produced = [],
    artifacts,
    documents = [],
    onOpenFile,
    onOpenArtifacts,
    onOpenDocument,
    onOpenUrl,
  } = input;
  const files = onOpenDocument ? filesWithoutPreview(listedFiles, documents) : listedFiles;
  const openUrl = nativeExternalUrl(onOpenUrl);
  // As SessionInfo shows it: any file, link, gallery item, or document it can open.
  if (
    produced.length +
      files.length +
      linkedFiles.length +
      links.length +
      artifacts +
      (onOpenDocument ? documents.length : 0) ===
    0
  )
    return undefined;
  const rows: NativeInfoRow[] = [];
  for (const link of produced) {
    const other = input.repository?.toLowerCase() !== link.repo.toLowerCase();
    rows.push({
      id: `produced:${link.key}`,
      symbol: "link",
      title: producedLabel(link, (n) => t("sessionInfo.outputs.pullRequest", { n })),
      ...(other ? { detail: link.repo.split("/")[1] } : {}),
      help: link.url,
      action: actions.add(`outputs.openProduced:${link.key}`, () => openOnGitHub(link.url)),
    });
  }
  if (onOpenDocument)
    for (const document of documents)
      rows.push({
        id: `document:${document.key}`,
        symbol: document.artifact.kind === "markdown" ? "doc.text" : "chevron.left.forwardslash.chevron.right",
        title: document.title ?? t("render.untitled"),
        trailing: t("sessionInfo.outputs.artifact"),
        action: actions.add(`outputs.openDocument:${document.key}`, () => onOpenDocument(document.artifact)),
      });
  if (artifacts > 0 && onOpenArtifacts)
    rows.push({
      id: "gallery",
      symbol: "square.grid.2x2",
      title: t("summary.gallery"),
      trailing: String(artifacts),
      action: actions.add("outputs.openGallery", onOpenArtifacts),
    });
  const addFile = (file: OutputFile, diff?: TurnFile) => {
    const open = diff ? onOpenFile : input.onOpenPath;
    const cut = file.displayPath.lastIndexOf("/");
    const folder = cut > 0 ? file.displayPath.slice(0, cut) : undefined;
    rows.push({
      id: `file:${file.path}`,
      symbol: diff?.created ? "doc.badge.plus" : "doc.text",
      title: cut >= 0 ? file.displayPath.slice(cut + 1) : file.displayPath,
      ...(folder ? { detail: folder } : {}),
      ...(diff && !diff.binary ? { trailing: `+${diff.additions} -${diff.deletions}` } : {}),
      help: file.path,
      ...(open
        ? {
            action: actions.add(`outputs.openFile:${file.path}`, () => open(file.path)),
          }
        : {}),
    });
  };
  for (const file of files) addFile(file, file);
  for (const file of linkedFiles) addFile(file);
  for (const link of links)
    rows.push({
      id: `link:${link.url}`,
      symbol: "link",
      title: link.label,
      trailing: t("sessionInfo.outputs.link"),
      help: link.url,
      ...(safeExternalUrl(link.url)
        ? { action: actions.add(`outputs.openLink:${link.url}`, () => openUrl(link.url)) }
        : {}),
    });
  const expanded = input.expanded === true;
  const folds = rows.length > OUTPUTS_SHOWN;
  const shown = folds && !expanded ? rows.slice(0, OUTPUTS_SHOWN) : rows;
  return {
    id: "outputs",
    group: "made",
    title: t("rail.outputs"),
    open: input.open,
    foldable: true,
    reorderable: true,
    rows: shown,
    ...(folds && input.onExpandedChange
      ? {
          more: {
            label: expanded ? t("summary.showFewer") : t("summary.viewAll", { n: rows.length }),
            action: actions.add("outputs.more", () => input.onExpandedChange!(!expanded)),
          },
        }
      : {}),
  };
}
