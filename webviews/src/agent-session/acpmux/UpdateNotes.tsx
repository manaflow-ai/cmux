// The quick model menu's What's New submenu (QuickModelMenu.tsx): the pending versions' changelog,
// read when the submenu opens (it mounts then), scrolled in the submenu, with the full changelog's
// link. A harness acpmux knows no changelog for says so.
import { ChangelogCard, useChangelog } from "./ChangelogCard";
import type { Changelog } from "./harnessUpdates";
import { useT } from "./i18n";

export function UpdateNotes({ load }: { load: () => Promise<Changelog> }) {
  const t = useT();
  const log = useChangelog(load, true);
  const empty = log.failed === true || (log.changelog !== undefined && log.changelog.entries.length === 0);
  return (
    <div
      className="acpmux-quick-notes-body max-h-72 w-72 overflow-y-auto px-2.5 py-2"
      aria-busy={log.loading || undefined}
    >
      {log.changelog && !empty ? (
        <ChangelogCard changelog={log.changelog} />
      ) : (
        <p className="m-0 text-detail text-muted">{empty ? t("changelog.none") : t("changelog.loading")}</p>
      )}
    </div>
  );
}
