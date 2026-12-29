// Session Info's Sources, drawn by the App (SourcesSection.tsx): what the chat read, five then View
// all N. A file opens in a tab (one outside the chat's folders as a path chip opens it,
// sourcesSectionModel.ts `openSourceFile`); a link opens as one in the chat does (sessionInfoLinks.ts),
// and a pull request's menu also opens its diff (View diff).
import type { Translate } from "../../i18n";
import type { SummarySource, SummarySourceKind } from "../../summary/sessionSummary";
import { SOURCES_SHOWN, sourceLabels, sourcePath } from "../sourcesSectionModel";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection } from "./model";
import { nativeExternalUrl, safeExternalUrl } from "./links";
import { extraFolderName } from "../../extraFolders";
import { openPullRequestDiff, pullRequestDiffUrl } from "../pullRequestDiff";

const SYMBOLS: Record<SummarySourceKind, string> = {
  file: "doc.text",
  mcp: "puzzlepiece.extension",
  pullRequest: "arrow.triangle.pull",
  issue: "arrow.triangle.pull",
  url: "link",
  image: "photo",
};

export type SourcesInput = {
  sources: readonly SummarySource[];
  /// The folders the chat sees beside its own (acpmux `additionalDirectories`), listed first.
  folders?: readonly string[];
  /// The chat's folder, which a relative file path is under.
  cwd?: string;
  onOpenFile?: (path: string) => unknown;
  onOpenBeside?: (url: string) => void;
  onRemoveFolder?: (folder: string) => Promise<unknown> | unknown;
  failures?: Readonly<Record<string, string>>;
  /// Every source shows (`sessionInfoState.sourcesAll`).
  expanded: boolean;
  onExpandedChange: (expanded: boolean) => void;
  /// The section is unfolded (`sections.sources`).
  open: boolean;
};

export function sourcesSection(
  input: SourcesInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const { sources, cwd, onOpenFile, onOpenBeside, expanded, onExpandedChange, onRemoveFolder } = input;
  const openUrl = nativeExternalUrl(onOpenBeside);
  const folders = input.folders;
  const folderCount = folders?.length ?? 0;
  if (sources.length + folderCount === 0) return undefined;
  const folds = sources.length > SOURCES_SHOWN;
  const shownCount = folds && !expanded ? SOURCES_SHOWN : sources.length;
  const rows: NativeInfoRow[] = [];
  if (folders) {
    for (let i = 0; i < folders.length; i += 1) {
      const folder = folders[i]!;
      const name = extraFolderName(folder);
      const row: NativeInfoRow = {
        id: `folder:${folder}`,
        symbol: "folder",
        title: name,
        help: folder,
      };
      if (onRemoveFolder) {
        row.buttons = [
          {
            label: t("composer.removeFolder", { name }),
            symbol: "xmark",
            action: actions.add(`sources.removeFolder:${folder}`, () => onRemoveFolder(folder)),
          },
        ];
      }
      rows.push(row);
    }
  }
  const labels = sourceLabels(t, sources);
  for (let index = 0; index < shownCount; index += 1) {
    const source = sources[index]!;
    const path = source.kind === "file" ? sourcePath(source.label, cwd) : undefined;
    const failure = path ? input.failures?.[path] : undefined;
    const row: NativeInfoRow = {
      id: source.image ? `image:${source.image.id}` : `${source.kind}:${source.url ?? source.label}`,
      symbol: SYMBOLS[source.kind ?? "url"],
      title: labels[index] || t("image.viewer"),
    };
    if (failure) {
      row.subtitle = failure;
      row.tone = "failed";
      row.help = failure;
      rows.push(row);
      continue;
    }
    if (path && onOpenFile) {
      row.help = path;
      row.action = actions.add(`sources.openFile:${path}`, () => onOpenFile(path));
      rows.push(row);
      continue;
    }
    const url = source.url;
    if (source.kind !== "file" && url && safeExternalUrl(url)) {
      row.help = url;
      row.action = actions.add(`sources.open:${url}`, () => openUrl(url));
      const diffUrl = source.kind === "pullRequest" ? pullRequestDiffUrl(url) : undefined;
      if (diffUrl) {
        row.menu = [
          {
            label: t("sessionInfo.changes.viewDiff"),
            action: actions.add(`sources.viewDiff:${url}`, () => openPullRequestDiff(diffUrl)),
          },
        ];
        row.menuLabel = t("sessionInfo.changes.more", { reference: source.label });
      }
    }
    rows.push(row);
  }
  const section: NativeInfoSection = {
    id: "sources",
    group: "made",
    title: t("summary.sources"),
    meta: String(sources.length + folderCount),
    open: input.open,
    foldable: true,
    reorderable: true,
    rows,
  };
  if (folds) {
    section.more = {
      label: expanded ? t("summary.showFewer") : t("summary.viewAll", { n: sources.length }),
      action: actions.add("sources.more", () => onExpandedChange(!expanded)),
    };
  }
  return section;
}
