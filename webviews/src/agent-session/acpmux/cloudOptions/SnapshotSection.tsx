import { useEffect, useRef, useState } from "react";
import { MenuItem, MenuRadioGroup, MenuRadioItem, MenuSeparator } from "../../../ui/Menu";
import { useT } from "../i18n";
import { cloudSnapshotsFromReply, type CloudSnapshotRow } from "./cloudOptionsModel";
import type { CloudOptionsSectionProps } from "./types";

const FRESH = "";
/// Rows the menu lists, newest first; the rest stay in the Cloud page.
const SHOWN = 10;

/// The snapshot a Cloud machine boots from: a fresh machine, or one of the selected team's snapshots
/// (`cloud.snapshot.list`), read each time the submenu opens or the selected team changes. A picked snapshot no
/// longer listed still shows checked until the list answers, then falls back to a fresh machine.
export function SnapshotSection({
  value,
  onChange,
  disabled,
  team,
  load,
  onLoaded,
  onOpenSetup,
  onOpenSettings,
}: CloudOptionsSectionProps & {
  /// Selected team id; undefined reads the active team's snapshots.
  team?: string;
  load(team?: string): Promise<unknown>;
  /// The list as read, so the chip and parent row can name the picked snapshot.
  onLoaded?(rows: CloudSnapshotRow[]): void;
  /// Opens the Cloud Environment editor at the Setup script section.
  onOpenSetup?(): void;
  /// Opens Settings > Cloud to manage snapshots and Cloud settings.
  onOpenSettings?(): void;
}) {
  const t = useT();
  const [loadedTeam, setLoadedTeam] = useState(team);
  const [rows, setRows] = useState<CloudSnapshotRow[] | undefined>(undefined);
  if (loadedTeam !== team) {
    setLoadedTeam(team);
    if (rows !== undefined) setRows(undefined);
  }
  const loadRef = useRef(load);
  const onLoadedRef = useRef(onLoaded);
  useEffect(() => {
    loadRef.current = load;
    onLoadedRef.current = onLoaded;
  });
  // mount-read: snapshot list is read once each time the submenu popup opens or the picked team changes.
  useEffect(() => {
    let live = true;
    loadRef.current(team).then(
      (reply) => {
        if (!live) return;
        const read = cloudSnapshotsFromReply(reply);
        setRows(read);
        onLoadedRef.current?.(read);
      },
      () => {
        if (live) setRows([]);
      },
    );
    return () => {
      live = false;
    };
  }, [team]);
  const shown = (rows ?? []).slice(0, SHOWN);
  const listed = value.snapshot !== undefined && (rows === undefined || rows.some((row) => row.id === value.snapshot));
  const picked = listed ? value.snapshot! : FRESH;
  return (
    <>
      <MenuRadioGroup
        value={picked}
        onValueChange={(id) => {
          if (disabled) return;
          onChange({ snapshot: id === FRESH ? undefined : id });
        }}
      >
        <MenuRadioItem value={FRESH} disabled={disabled}>
          <span className="acpmux-menu-label">{t("cloudOptions.snapshotNone")}</span>
        </MenuRadioItem>
        {shown.map((row) => (
          <MenuRadioItem key={row.id} value={row.id} disabled={disabled}>
            <span className="acpmux-menu-label" data-cloud-snapshot={row.id}>
              {row.name}
            </span>
          </MenuRadioItem>
        ))}
      </MenuRadioGroup>
      {rows === undefined ? (
        <MenuItem disabled>{t("cloudOptions.snapshotsLoading")}</MenuItem>
      ) : rows.length === 0 ? (
        <MenuItem disabled>{t("cloudOptions.snapshotsEmpty")}</MenuItem>
      ) : null}
      {(onOpenSetup || onOpenSettings) && (
        <>
          <MenuSeparator />
          {onOpenSetup && (
            <MenuItem data-value="cloudOptions.snapshotSetup" disabled={disabled} onSelect={onOpenSetup}>
              {t("environment.edit")}
            </MenuItem>
          )}
          {onOpenSettings && (
            <MenuItem data-value="cloudOptions.snapshotSettings" disabled={disabled} onSelect={onOpenSettings}>
              {t("permission.external.openSettings")}
            </MenuItem>
          )}
        </>
      )}
    </>
  );
}
