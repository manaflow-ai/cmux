// Session Info's Outputs, drawn by the App (OutputsSection.tsx): the chat's documents (open in the
// side panel), its gallery, its files (each opens its diff) and the web links its replies gave, after the
// pull requests, issues and commits it produced (producedLinks.ts), as the page's Outputs lists them.
import type { Translate } from "../../i18n";
import type { Artifact } from "../../conversation/artifactPreview";
import type { TurnFile } from "../../diff";
import { OUTPUTS_SHOWN, type OutputArtifact, type OutputLink } from "../outputsSectionModel";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection } from "./model";
import { nativeExternalUrl, safeExternalUrl } from "./links";
import { producedLabel, type ProducedLink } from "../producedLinks";
import { openOnGitHub } from "../pullRequestDiff";

export type OutputsInput = {
  files: readonly TurnFile[];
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

const EMPTY_PRODUCED: readonly ProducedLink[] = [];
const EMPTY_DOCUMENTS: readonly OutputArtifact[] = [];

function repoShortName(repo: string): string | undefined {
  const slash = repo.indexOf("/");
  if (slash < 0) return undefined;
  const nextSlash = repo.indexOf("/", slash + 1);
  return nextSlash >= 0 ? repo.slice(slash + 1, nextSlash) : repo.slice(slash + 1);
}

export function outputsSection(
  input: OutputsInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const {
    files,
    links,
    produced = EMPTY_PRODUCED,
    artifacts,
    documents = EMPTY_DOCUMENTS,
    onOpenFile,
    onOpenArtifacts,
    onOpenDocument,
    onOpenUrl,
  } = input;
  const docCount = onOpenDocument ? documents.length : 0;
  // As SessionInfo shows it: any file, link, gallery item, or document it can open.
  if (produced.length + files.length + links.length + artifacts + docCount === 0) return undefined;
  const hasGallery = artifacts > 0 && onOpenArtifacts !== undefined;
  const totalRows = produced.length + docCount + (hasGallery ? 1 : 0) + files.length + links.length;
  const expanded = input.expanded === true;
  const folds = totalRows > OUTPUTS_SHOWN;
  const limit = folds && !expanded ? OUTPUTS_SHOWN : totalRows;
  const rows: NativeInfoRow[] = [];
  if (produced.length > 0 && rows.length < limit) {
    const repoLower = input.repository?.toLowerCase();
    const prLabel = (n: number) => t("sessionInfo.outputs.pullRequest", { n });
    const count = Math.min(produced.length, limit - rows.length);
    for (let i = 0; i < count; i += 1) {
      const link = produced[i]!;
      const other = repoLower !== link.repo.toLowerCase();
      const row: NativeInfoRow = {
        id: `produced:${link.key}`,
        symbol: "link",
        title: producedLabel(link, prLabel),
        help: link.url,
        action: actions.add(`outputs.openProduced:${link.key}`, () => openOnGitHub(link.url)),
      };
      if (other) {
        const detail = repoShortName(link.repo);
        if (detail !== undefined) row.detail = detail;
      }
      rows.push(row);
    }
  }
  if (onOpenDocument && docCount > 0 && rows.length < limit) {
    const artifactTrailing = t("sessionInfo.outputs.artifact");
    let untitled: string | undefined;
    const count = Math.min(docCount, limit - rows.length);
    for (let i = 0; i < count; i += 1) {
      const document = documents[i]!;
      rows.push({
        id: `document:${document.key}`,
        symbol: document.artifact.kind === "markdown" ? "doc.text" : "chevron.left.forwardslash.chevron.right",
        title: document.title ?? (untitled !== undefined ? untitled : (untitled = t("render.untitled"))),
        trailing: artifactTrailing,
        action: actions.add(`outputs.openDocument:${document.key}`, () => onOpenDocument(document.artifact)),
      });
    }
  }
  if (hasGallery && rows.length < limit) {
    rows.push({
      id: "gallery",
      symbol: "square.grid.2x2",
      title: t("summary.gallery"),
      trailing: String(artifacts),
      action: actions.add("outputs.openGallery", onOpenArtifacts!),
    });
  }
  if (files.length > 0 && rows.length < limit) {
    const count = Math.min(files.length, limit - rows.length);
    for (let i = 0; i < count; i += 1) {
      const file = files[i]!;
      const displayPath = file.displayPath;
      const cut = displayPath.lastIndexOf("/");
      const row: NativeInfoRow = {
        id: `file:${file.path}`,
        symbol: file.created ? "doc.badge.plus" : "doc.text",
        title: cut >= 0 ? displayPath.slice(cut + 1) : displayPath,
        help: file.path,
      };
      if (cut > 0) row.detail = displayPath.slice(0, cut);
      if (!file.binary) row.trailing = `+${file.additions} -${file.deletions}`;
      if (onOpenFile) row.action = actions.add(`outputs.openFile:${file.path}`, () => onOpenFile(file.path));
      rows.push(row);
    }
  }
  if (links.length > 0 && rows.length < limit) {
    const openUrl = nativeExternalUrl(onOpenUrl);
    const linkTrailing = t("sessionInfo.outputs.link");
    const count = Math.min(links.length, limit - rows.length);
    for (let i = 0; i < count; i += 1) {
      const link = links[i]!;
      const row: NativeInfoRow = {
        id: `link:${link.url}`,
        symbol: "link",
        title: link.label,
        trailing: linkTrailing,
        help: link.url,
      };
      if (safeExternalUrl(link.url)) row.action = actions.add(`outputs.openLink:${link.url}`, () => openUrl(link.url));
      rows.push(row);
    }
  }
  const section: NativeInfoSection = {
    id: "outputs",
    group: "made",
    title: t("rail.outputs"),
    open: input.open,
    foldable: true,
    reorderable: true,
    rows,
  };
  if (folds && input.onExpandedChange) {
    section.more = {
      label: expanded ? t("summary.showFewer") : t("summary.viewAll", { n: totalRows }),
      action: actions.add("outputs.more", () => input.onExpandedChange!(!expanded)),
    };
  }
  return section;
}
