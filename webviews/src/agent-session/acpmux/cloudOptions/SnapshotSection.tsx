import { useEffect, useRef, useState } from "react";
import { MenuGroup, MenuItem, MenuRadioGroup, MenuRadioItem } from "../../../ui/Menu";
import { useT } from "../i18n";
import { cloudSnapshotsFromReply, type CloudSnapshotRow } from "./cloudOptionsModel";
import type { CloudOptionsSectionProps } from "./types";

const FRESH = "";
/// Rows the menu lists, newest first; the rest stay in the Cloud page.
const SHOWN = 10;

/// The snapshot a Cloud machine boots from: a fresh machine, or one of the account's snapshots
/// (`cloud.snapshot.list`), read each time the menu opens. A picked snapshot no longer listed still shows checked
/// until the list answers, then falls back to a fresh machine.
export function SnapshotSection({
  value,
  onChange,
  disabled,
  load,
  onLoaded,
}: CloudOptionsSectionProps & {
  load(): Promise<unknown>;
  /// The list as read, so the chip can name the picked snapshot.
  onLoaded?(rows: CloudSnapshotRow[]): void;
}) {
  const t = useT();
  const [rows, setRows] = useState<CloudSnapshotRow[] | undefined>(undefined);
  const loadRef = useRef(load);
  const onLoadedRef = useRef(onLoaded);
  useEffect(() => {
    loadRef.current = load;
    onLoadedRef.current = onLoaded;
  });
  // mount-read: snapshot list is read once each time the menu popup opens.
  useEffect(() => {
    let live = true;
    loadRef.current().then(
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
  }, []);
  const shown = (rows ?? []).slice(0, SHOWN);
  const listed = value.snapshot !== undefined && (rows === undefined || rows.some((row) => row.id === value.snapshot));
  const picked = listed ? value.snapshot! : FRESH;
  return (
    <MenuGroup label={t("cloudOptions.snapshot")}>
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
    </MenuGroup>
  );
}
