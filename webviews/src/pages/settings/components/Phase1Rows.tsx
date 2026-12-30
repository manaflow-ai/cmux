// Phase 1 bespoke rows (General > Local storage, Appearance > Image) and the Updates app card's
// View changelog button (ChangelogButton).
// Every action calls a real host operation via SettingsStore with zero synthetic placeholder numbers.
import { useEffect, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Button } from "../../../ui/Button";
import { Dialog, DialogDescription, DialogTitle } from "../../../ui/Dialog";
import { shallowEqual, useSettingsSelector, useStore } from "../context";
import { settingsFileName } from "../format";
import type { Phase1CustomRowKey } from "../phase1Overhaul";
import { rowsByKey } from "../schema";
import { archivedQuery, channelsQuery, sectionActionsQuery } from "../sectionQueries";
import { t } from "../strings";
import { ActionRow } from "./ActionRow";
import { Card } from "./cardModules";
import { SettingRow } from "./SettingRow";

const WORKTREE_STORAGE_KEYS = [
  "worktrees.autoCleanup",
  "worktrees.cleanBuildCaches",
  "worktrees.location",
  "worktrees.branchPrefix",
] as const;
const WORKTREE_ROWS = (() => {
  const out: NonNullable<ReturnType<typeof rowsByKey.get>>[] = [];
  for (let i = 0; i < WORKTREE_STORAGE_KEYS.length; i += 1) {
    const row = rowsByKey.get(WORKTREE_STORAGE_KEYS[i]!);
    if (row) out.push(row);
  }
  return out;
})();
const BYTE_UNITS = ["KB", "MB", "GB", "TB"] as const;

function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < BYTE_UNITS.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return `${value >= 10 ? value.toFixed(0) : value.toFixed(1)} ${BYTE_UNITS[unit]}`;
}

export function Phase1CustomRow({ rowKey }: { rowKey: Phase1CustomRowKey }) {
  switch (rowKey) {
    case "general.storage":
      return <LocalStorageRow />;
    case "general.resetAll":
      return <ResetAllSettingsRow />;
    case "keyboard.shortcuts":
      return <KeyboardShortcutsRow />;
  }
}

function KeyboardShortcutsRow() {
  const store = useStore();
  const actions = useQuery(sectionActionsQuery(store, "keyboard")).data;
  let openAction: NonNullable<typeof actions>[number] | undefined;
  if (actions) {
    for (let i = 0; i < actions.length; i += 1) {
      if (actions[i]!.id === "keybindings.open") {
        openAction = actions[i];
        break;
      }
    }
  }
  return (
    <div className="row" data-row-key="keyboard.shortcuts" data-kind="action" tabIndex={-1}>
      <div className="row-main">
        <div className="row-label">
          <div className="row-title">Keyboard shortcuts</div>
          <div className="row-help">View and customize shortcuts for every cmux command.</div>
        </div>
        <div className="row-control" data-section-actions="keyboard">
          <Button
            type="button"
            variant="subtle"
            className="button"
            data-action="keybindings.open"
            disabled={openAction ? !openAction.enabled : false}
            title={openAction?.hint ?? undefined}
            onClick={() => store.runSectionAction("keybindings.open")}
          >
            {openAction?.title ?? "Open Keyboard Shortcuts"}
          </Button>
        </div>
      </div>
    </div>
  );
}

function ResetAllSettingsRow() {
  const store = useStore();
  const { connected, fileName } = useSettingsSelector(
    (state) => ({ connected: state.connected, fileName: settingsFileName(state.host) }),
    shallowEqual,
  );
  const [confirming, setConfirming] = useState(false);

  return (
    <ActionRow
      title={confirming ? t("settingsPage.resetAllTitle") : t("settingsPage.resetAll")}
      help={t("settingsPage.resetAllBody", fileName)}
    >
      {confirming ? (
        <>
          <Button type="button" className="button" onClick={() => setConfirming(false)}>
            {t("settingsPage.cancel")}
          </Button>
          <Button
            danger
            type="button"
            className="button danger"
            data-confirm-reset-all=""
            disabled={!connected}
            onClick={() => {
              setConfirming(false);
              void store.resetAll();
            }}
          >
            {t("settingsPage.resetAllConfirm")}
          </Button>
        </>
      ) : (
        <Button
          danger
          type="button"
          className="button danger"
          data-reset-all=""
          disabled={!connected}
          onClick={() => setConfirming(true)}
        >
          {t("settingsPage.resetAll")}
        </Button>
      )}
    </ActionRow>
  );
}

function LocalStorageRow() {
  const store = useStore();
  const [open, setOpen] = useState(false);
  const archived = useQuery(archivedQuery(store)).data ?? null;
  const [usage, setUsage] = useState<{ bytes: number; folder: string | null } | null>(null);

  useEffect(() => {
    let live = true;
    void store
      .backdropUsage()
      .then((next) => {
        if (live) setUsage(next);
      })
      .catch(() => {});
    return () => {
      live = false;
    };
  }, [store, open]);

  const archivedCount = archived?.available ? (archived.rows?.length ?? 0) : 0;
  const archivedPart =
    archivedCount > 0 ? `${archivedCount} archived ${archivedCount === 1 ? "workspace" : "workspaces"}` : "";
  const usagePart = usage && usage.bytes > 0 ? `${formatBytes(usage.bytes)} in custom wallpapers` : "";
  const prefix = archivedPart && usagePart ? `${archivedPart} · ${usagePart}` : archivedPart || usagePart;
  const summary = prefix
    ? `${prefix} · Worktree cleanup and build caches.`
    : "Manage archived workspaces, worktree cleanup and build caches.";
  const worktreeRows = WORKTREE_ROWS;

  return (
    <>
      <div className="row" data-row-key="general.storage" data-kind="action" tabIndex={-1}>
        <div className="row-main">
          <div className="row-label">
            <div className="row-title">Local storage</div>
            <div className="row-help">{summary}</div>
          </div>
          <div className="row-control">
            <Button
              type="button"
              variant="subtle"
              className="button"
              data-phase1-action="local-storage"
              onClick={() => setOpen(true)}
            >
              Manage…
            </Button>
          </div>
        </div>
      </div>

      <Dialog
        open={open}
        onOpenChange={setOpen}
        className="ui-glass phase1-dialog"
        backdropClassName="phase1-dialog-backdrop"
      >
        <div className="phase1-dialog-head">
          <div>
            <DialogTitle className="phase1-dialog-title">Local storage</DialogTitle>
            <DialogDescription className="phase1-dialog-desc">
              Manage archived workspaces, worktree cleanup, and cached wallpaper files.
            </DialogDescription>
          </div>
        </div>
        <div className="phase1-dialog-body">
          {worktreeRows.length > 0 && (
            <section className="group">
              <h3 className="group-title">Worktrees and Build Caches</h3>
              <div className="rows">
                {worktreeRows.map((row) => (
                  <SettingRow key={row.key} row={row} />
                ))}
              </div>
            </section>
          )}
          {open && <Card card="archivedWorkspaces" focus={null} workspace={null} reveal={false} />}
          {usage && usage.bytes > 0 && (
            <section className="group">
              <h3 className="group-title">Custom Wallpapers</h3>
              <div className="rows">
                <div className="row">
                  <div className="row-main">
                    <div className="row-label">
                      <div className="row-title">{`${formatBytes(usage.bytes)} stored locally`}</div>
                      {usage.folder && <div className="row-help selectable">{usage.folder}</div>}
                    </div>
                    <div className="row-control">
                      <Button
                        type="button"
                        variant="subtle"
                        className="button"
                        onClick={() => store.revealBackdropImage()}
                      >
                        Reveal in Finder
                      </Button>
                    </div>
                  </div>
                </div>
              </div>
            </section>
          )}
        </div>
        <div className="phase1-dialog-foot">
          <Button type="button" variant="subtle" className="button" onClick={() => setOpen(false)}>
            Done
          </Button>
        </div>
      </Dialog>
    </>
  );
}

/** The Updates app card's View changelog, next to the version (Leo 2026-12-08: the separate
 * Changelog row is cut, "View changelog" sits on the app card): opens recent builds, pull requests
 * and release notes across update channels in a dialog. */
export function ChangelogButton() {
  const store = useStore();
  const [open, setOpen] = useState(false);
  const ring = useSettingsSelector((state) => state.rows.get("updates.channel")?.value);
  const shown = typeof ring === "string" ? ring : undefined;
  const query = useQuery({ ...channelsQuery(store, shown), enabled: open });

  return (
    <>
      <Button
        type="button"
        variant="ghost"
        size="sm"
        className="button update-changelog"
        data-phase1-action="changelog"
        onClick={() => setOpen(true)}
      >
        View changelog
      </Button>

      <Dialog
        open={open}
        onOpenChange={setOpen}
        className="ui-glass phase1-dialog phase1-changelog-dialog"
        backdropClassName="phase1-dialog-backdrop"
      >
        <div className="phase1-dialog-head">
          <div>
            <DialogTitle className="phase1-dialog-title">Changelog</DialogTitle>
            <DialogDescription className="phase1-dialog-desc">
              Recent cmux builds, pull requests, and release notes across update channels.
            </DialogDescription>
          </div>
        </div>
        <div className="phase1-dialog-body">
          {query.isPending ? (
            <div className="phase1-dialog-empty">Loading release history…</div>
          ) : query.data ? (
            <Card card="channels" focus={null} workspace={null} reveal={false} />
          ) : (
            <div className="phase1-dialog-empty">Release history is unavailable for this build.</div>
          )}
        </div>
        <div className="phase1-dialog-foot">
          <Button type="button" variant="subtle" className="button" onClick={() => setOpen(false)}>
            Done
          </Button>
        </div>
      </Dialog>
    </>
  );
}
