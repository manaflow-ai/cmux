import { Fragment } from "react";
import { Button } from "../../../ui/Button";
import { useSettingsSelector, useStore } from "../context";
import { Icon } from "../icons";
import { t } from "../strings";
import type { EditorProps } from "./types";

/** Managed roots are additive locked rows. Writes contain only the person's roots. Refusals
 * come from the native validator, which knows this device's home and symbolic links. */
const EMPTY_FOLDERS: readonly { path: string; managed: boolean; reason: string | null }[] = [];
const EMPTY_ROOTS: readonly string[] = [];

export function ChatRootsEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const live = useSettingsSelector((state) => state.rows.get(row.key));
  let folders: readonly { path: string; managed: boolean; reason: string | null }[];
  if (live?.folders) {
    folders = live.folders;
  } else if (Array.isArray(value) && value.length > 0) {
    const built: { path: string; managed: boolean; reason: null }[] = [];
    for (let i = 0; i < value.length; i += 1) {
      built.push({ path: String(value[i]), managed: false, reason: null });
    }
    folders = built;
  } else {
    folders = EMPTY_FOLDERS;
  }
  let userRoots: readonly string[];
  if (live?.user_roots) {
    userRoots = live.user_roots;
  } else if (folders.length === 0) {
    userRoots = EMPTY_ROOTS;
  } else {
    const built: string[] = [];
    for (let i = 0; i < folders.length; i += 1) {
      const folder = folders[i]!;
      if (!folder.managed) built.push(folder.path);
    }
    userRoots = built;
  }
  const managedTitle = folders.length > 0 ? t("settingsWindow.managed.device") : "";
  const removeLabel = folders.length > 0 ? t("settingsPage.remove") : "";
  return (
    <span className="folder-list" aria-labelledby={labelId}>
      {folders.map((folder) => (
        <Fragment key={folder.path}>
          <span className="folder-item" data-folder={folder.path} data-locked={folder.managed || undefined}>
            <span className="folder-path selectable">{folder.path}</span>
            {folder.managed ? (
              <span className="row-managed" title={managedTitle}>
                <Icon name="lock" />
              </span>
            ) : (
              <Button
                type="button"
                className="button"
                disabled={disabled}
                aria-label={`${removeLabel} ${folder.path}`}
                onClick={() =>
                  void store.set(
                    row.key,
                    userRoots.filter((path) => path !== folder.path),
                  )
                }
              >
                {removeLabel}
              </Button>
            )}
          </span>
          {folder.reason && <output className="row-error folder-reason">{folder.reason}</output>}
        </Fragment>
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
