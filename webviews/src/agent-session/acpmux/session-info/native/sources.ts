// Session Info's Sources, drawn by the App (SourcesSection.tsx): what the chat read, five then View
// all N. A file opens in a tab (one outside the chat's folders as a path chip opens it,
// sourcesSectionModel.ts `openSourceFile`); a link opens as one in the chat does (sessionInfoLinks.ts),
// and a pull request's menu also opens its diff (View diff).
import type { Translate } from "../../i18n";
import { isPlaceholderImageName } from "../../imageLabel";
import type { SummarySource, SummarySourceKind } from "../../summary/sessionSummary";
import { SOURCES_SHOWN, sourcePath } from "../sourcesSectionModel";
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
  const { sources, cwd, onOpenFile, onOpenBeside, expanded, onExpandedChange, onRemoveFolder, failures } = input;
  const folders = input.folders;
  const foldersLen = folders ? folders.length : 0;
  const sourcesLen = sources.length;
  const totalCount = sourcesLen + foldersLen;
  if (totalCount === 0) return undefined;

  const folds = sourcesLen > SOURCES_SHOWN;
  const shownLen = folds && !expanded ? SOURCES_SHOWN : sourcesLen;
  const rows: NativeInfoRow[] = [];

  for (let i = 0; i < foldersLen; i += 1) {
    const folder = folders![i]!;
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

  let openUrl: ((url: string) => void) | undefined;
  let imageNumber = 0;
  for (let i = 0; i < shownLen; i += 1) {
    const source = sources[i]!;
    let label: string;
    if (source.kind !== "image") {
      label = source.label;
    } else if (!isPlaceholderImageName(source.label)) {
      label = source.label.trim();
    } else {
      imageNumber += 1;
      const from = source.image?.source?.trim();
      label = from
        ? t("image.screenshotFromNumbered", { source: from, number: imageNumber })
        : t("image.screenshotNumbered", { number: imageNumber });
    }

    const isFile = source.kind === "file";
    const path = isFile ? sourcePath(source.label, cwd) : undefined;
    const failure = path && failures ? failures[path] : undefined;
    const row: NativeInfoRow = {
      id: source.image ? `image:${source.image.id}` : `${source.kind}:${source.url ?? source.label}`,
      symbol: SYMBOLS[source.kind ?? "url"],
      title: label || t("image.viewer"),
    };
    if (failure) {
      row.subtitle = failure;
      row.tone = "failed";
      row.help = failure;
    }
    if (path && onOpenFile && !failure) {
      row.help = path;
      row.action = actions.add(`sources.openFile:${path}`, () => onOpenFile(path));
    } else if (!isFile) {
      const url = source.url;
      if (url && safeExternalUrl(url)) {
        openUrl ??= nativeExternalUrl(onOpenBeside);
        const openExternal = openUrl;
        row.help = url;
        row.action = actions.add(`sources.open:${url}`, () => openExternal(url));
        if (source.kind === "pullRequest") {
          const diffUrl = pullRequestDiffUrl(url);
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
      }
    }
    rows.push(row);
  }

  const section: NativeInfoSection = {
    id: "sources",
    group: "made",
    title: t("summary.sources"),
    meta: String(totalCount),
    open: input.open,
    foldable: true,
    reorderable: true,
    rows,
  };
  if (folds) {
    section.more = {
      label: expanded ? t("summary.showFewer") : t("summary.viewAll", { n: sourcesLen }),
      action: actions.add("sources.more", () => onExpandedChange(!expanded)),
    };
  }
  return section;
}
