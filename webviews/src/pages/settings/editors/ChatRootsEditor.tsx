import { Fragment } from "react";
import { Button } from "../../../ui/Button";
import { useSettingsSelector, useStore } from "../context";
import { Icon } from "../icons";
import { t } from "../strings";
import type { EditorProps } from "./types";

/** Managed roots are additive locked rows. Writes contain only the person's roots. Refusals
 * come from the native validator, which knows this device's home and symbolic links. */
export function ChatRootsEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const live = useSettingsSelector((state) => state.rows.get(row.key));
  const folders =
    live?.folders ??
    (Array.isArray(value) ? value.map((item) => ({ path: String(item), managed: false, reason: null })) : []);
  let userRoots = live?.user_roots;
  if (!userRoots) {
    userRoots = [];
    for (let i = 0; i < folders.length; i += 1) {
      const folder = folders[i]!;
      if (!folder.managed) userRoots.push(folder.path);
    }
  }
  return (
    <span className="folder-list" aria-labelledby={labelId}>
      {folders.map((folder) => (
        <Fragment key={folder.path}>
          <span className="folder-item" data-folder={folder.path} data-locked={folder.managed || undefined}>
            <span className="folder-path selectable">{folder.path}</span>
            {folder.managed ? (
              <span className="row-managed" title={t("settingsWindow.managed.device")}>
                <Icon name="lock" />
              </span>
            ) : (
              <Button
                type="button"
                className="button"
                disabled={disabled}
                aria-label={`${t("settingsPage.remove")} ${folder.path}`}
                onClick={() =>
                  void store.set(
                    row.key,
                    userRoots.filter((path) => path !== folder.path),
                  )
                }
              >
                {t("settingsPage.remove")}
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
