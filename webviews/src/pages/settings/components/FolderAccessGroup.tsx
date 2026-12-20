// Settings > Devices > Folder Access: the folders (or all reads) each machine may read on this Mac
// without asking, from acpmux's read grants (the host lists' `read_grants`). Remove revokes one, so
// that machine asks again; nothing here widens a grant (that takes the person's click on the card).
import { useState } from "react";
import { Button } from "../../../ui/Button";
import { deepEqual, useSettingsSelector, useStore } from "../context";
import { t } from "../strings";

export function FolderAccessGroup() {
  const store = useStore();
  const grants = useSettingsSelector((s) => s.host?.read_grants ?? null, deepEqual);
  const [removing, setRemoving] = useState<string | null>(null);
  const [refusal, setRefusal] = useState<string | null>(null);
  if (!grants) return null;
  return (
    <section className="group" data-devices-group="folder-access">
      <h3 className="group-title">{t("settingsPage.folderAccess.title")}</h3>
      <div className="rows">
        <div className="row">
          <div className="row-main">
            <div className="row-label">
              <div className="row-help">
                {grants.length ? t("settingsPage.folderAccess.help") : t("settingsPage.folderAccess.empty")}
              </div>
            </div>
          </div>
        </div>
        {grants.map((grant) => (
          <div className="row" key={grant.id} data-read-grant={grant.id}>
            <div className="row-main">
              <div className="row-label">
                <div className="row-title">{grant.all ? t("settingsPage.folderAccess.allReads") : grant.folder}</div>
                <div className="row-help">{grant.machine}</div>
              </div>
              <div className="row-control">
                <Button
                  type="button"
                  className="button"
                  data-read-grant-remove={grant.id}
                  disabled={removing !== null}
                  onClick={() => {
                    setRemoving(grant.id);
                    setRefusal(null);
                    void store
                      .revokeReadGrant(grant.id)
                      .then(setRefusal)
                      .finally(() => setRemoving(null));
                  }}
                >
                  {t("settingsPage.remove")}
                </Button>
              </div>
            </div>
          </div>
        ))}
        {refusal && (
          <div className="row">
            <div className="row-help" role="alert">
              {refusal}
            </div>
          </div>
        )}
      </div>
    </section>
  );
}
