import { Button } from "../../../ui/Button";
import { useStore } from "../context";
import { Icon } from "../icons";
import { t } from "../strings";
import type { EditorProps } from "./types";

/**
 * A folder list (picker.pinned, files.roots): one row per folder with move up, move down and
 * remove, and Add Folder…, which opens the cmux picker in the app. The person chooses there, so the
 * host writes the new folders itself (`cmux.settings.folders.add`); the page never types a path.
 */
const emptyFolders: string[] = [];

function toFolders(value: unknown): string[] {
  if (!Array.isArray(value) || value.length === 0) return emptyFolders;
  const out: string[] = [];
  for (let i = 0; i < value.length; i += 1) out.push(String(value[i]));
  return out;
}

function withoutFolder(folders: readonly string[], target: string): string[] {
  const out: string[] = [];
  for (let i = 0; i < folders.length; i += 1) {
    const item = folders[i]!;
    if (item !== target) out.push(item);
  }
  return out;
}

export function FolderListEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const folders = toFolders(value);
  const write = (next: string[]) => void store.set(row.key, next);
  const move = (index: number, by: number) => {
    const next = folders.slice();
    const [item] = next.splice(index, 1);
    next.splice(index + by, 0, item!);
    write(next);
  };
  return (
    <span className="folder-list" aria-labelledby={labelId}>
      {folders.map((folder, index) => (
        <span key={folder} className="folder-item" data-folder={folder}>
          <span className="folder-path selectable">{folder}</span>
          <Button
            type="button"
            icon
            size="sm"
            variant="ghost"
            className="icon-button"
            aria-label={`${t("settingsPage.moveUp")} ${folder}`}
            disabled={disabled || index === 0}
            onClick={() => move(index, -1)}
          >
            <Icon name="chevron" className="icon-up" />
          </Button>
          <Button
            type="button"
            icon
            size="sm"
            variant="ghost"
            className="icon-button"
            aria-label={`${t("settingsPage.moveDown")} ${folder}`}
            disabled={disabled || index === folders.length - 1}
            onClick={() => move(index, 1)}
          >
            <Icon name="chevron" />
          </Button>
          <Button
            type="button"
            icon
            size="sm"
            variant="ghost"
            className="icon-button"
            aria-label={`${t("settingsPage.remove")} ${folder}`}
            disabled={disabled}
            onClick={() => write(withoutFolder(folders, folder))}
          >
            <Icon name="xmark" />
          </Button>
        </span>
      ))}
      <Button
        type="button"
        className="button"
        data-add-folder=""
        disabled={disabled}
        onClick={() => void store.addFolders(row.key)}
      >
        {t("settingsPage.addFolder")}
      </Button>
    </span>
  );
}
