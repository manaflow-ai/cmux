// Session Info's Sources, drawn by the App (SourcesSection.tsx): what the chat read, five then View
// all N. A file opens in a tab (one outside the chat's folders as a path chip opens it,
// sourcesSectionModel.ts `openSourceFile`); a link opens as one in the chat does (sessionInfoLinks.ts),
// and a pull request's menu also opens its diff (View diff).
import type { Translate } from "../../i18n";
import type { SummarySource, SummarySourceKind } from "../../summary/sessionSummary";
import { SOURCES_SHOWN, sourceLabels, sourcePath } from "../sourcesSectionModel";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection } from "./model";
import { followAppLink, nativeExternalUrl, safeExternalUrl } from "./links";
import { cmuxLinkTarget } from "../../conversation/cmuxLinks";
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
  const folders = input.folders ?? [];
  if (sources.length + folders.length === 0) return undefined;
  const folds = sources.length > SOURCES_SHOWN;
  const shown = folds && !expanded ? sources.slice(0, SOURCES_SHOWN) : sources;
  const folderRows = folders.map((folder): NativeInfoRow => {
    const name = extraFolderName(folder);
    return {
      id: `folder:${folder}`,
      symbol: "folder",
      title: name,
      help: folder,
      ...(onRemoveFolder
        ? {
            buttons: [
              {
                label: t("composer.removeFolder", { name }),
                symbol: "xmark",
                action: actions.add(`sources.removeFolder:${folder}`, () => onRemoveFolder(folder)),
              },
            ],
          }
        : {}),
    };
  });
  const labels = sourceLabels(t, sources);
  const sourceRows = shown.map((source, index): NativeInfoRow => {
    const path = source.kind === "file" ? sourcePath(source.label, cwd) : undefined;
    const failure = path ? input.failures?.[path] : undefined;
    const row: NativeInfoRow = {
      id: source.image ? `image:${source.image.id}` : `${source.kind}:${source.url ?? source.label}`,
      symbol: SYMBOLS[source.kind ?? "url"],
      title: labels[index] || t("image.viewer"),
      ...(failure ? { subtitle: failure, tone: "failed" as const, help: failure } : {}),
    };
    if (path && onOpenFile && !failure)
      return {
        ...row,
        ...(failure ? {} : { help: path }),
        action: actions.add(`sources.openFile:${path}`, () => onOpenFile(path)),
      };
    const url = source.url;
    const diffUrl = source.kind === "pullRequest" ? pullRequestDiffUrl(url) : undefined;
    if (source.kind !== "file" && url && safeExternalUrl(url))
      return {
        ...row,
        help: url,
        action: actions.add(`sources.open:${url}`, () => openUrl(url)),
        ...(diffUrl
          ? {
              menu: [
                {
                  label: t("sessionInfo.changes.viewDiff"),
                  action: actions.add(`sources.viewDiff:${url}`, () => openPullRequestDiff(diffUrl)),
                },
              ],
              menuLabel: t("sessionInfo.changes.more", { reference: source.label }),
            }
          : {}),
      };
    // A cmux app link (`cmux://agent/…`): followed as its anchor in the chat is, so the App opens it.
    if (source.kind !== "file" && url && cmuxLinkTarget(url) && !safeExternalUrl(url))
      return { ...row, help: url, action: actions.add(`sources.app:${url}`, () => followAppLink(url)) };
    return row;
  });
  return {
    id: "sources",
    group: "made",
    title: t("summary.sources"),
    meta: String(sources.length + folders.length),
    open: input.open,
    foldable: true,
    reorderable: true,
    rows: [...folderRows, ...sourceRows],
    ...(folds
      ? {
          more: {
            label: expanded ? t("summary.showFewer") : t("summary.viewAll", { n: sources.length }),
            action: actions.add("sources.more", () => onExpandedChange(!expanded)),
          },
        }
      : {}),
  };
}
