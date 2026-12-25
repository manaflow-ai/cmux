// Thin eager trigger shell for the composer folder chip. Keeps the heavy FolderPopoverContent
// (+ SourcePicker, ExtraFolderList, projectPaletteHost, folderFit) out of agent-pane cold startup
// and preloads the chunk on pointer-enter or focus so clicking opens without delay.
import React, { Suspense, useCallback, useEffect, useState, type ComponentProps } from "react";
import { Button } from "../../ui/Button";
import { isMousePress } from "../../ui/pressRelease";
import { Tooltip } from "../../ui/Tooltip";
import { rememberAddedRepo } from "./addedRepos";
import { useLocationShortcut } from "./composerControls";
import { MenuFolderIcon } from "./ComposerPickers";
import { isGitHubLocation } from "./folderRows";
import { GitHubGlyph } from "./GitHubIcons";
import { githubFolder } from "./githubRepos";
import { useT } from "./i18n";
import { LazyFolderPopoverContent, preloadFolderPopover } from "./lazyComposerPopups";
import { useLocationOpener } from "./locationPopover";
import type { ProjectRepo } from "./projectRepos";

export type FolderChoice = { id: string; label: string; repo?: ProjectRepo };
export type FolderPopoverProps = Omit<ComponentProps<typeof LazyFolderPopoverContent>, "initialOpen">;

/// A row's icon for `location` (isGitHubLocation), marked with the one drawn (`data-icon`).
export function LocationIcon({ location }: { location: string | undefined }) {
  const github = isGitHubLocation(location);
  return (
    <span className="acpmux-location-action-icon" aria-hidden="true" data-icon={github ? "github" : "folder"}>
      {github ? <GitHubGlyph /> : <MenuFolderIcon />}
    </span>
  );
}

export function FolderPopover(props: FolderPopoverProps) {
  const { label, menu, face, current, onPick, sources, cloningRepository, pendingRepository } = props;
  const t = useT();
  const [activated, setActivated] = useState(false);
  const [pendingOpen, setPendingOpen] = useState(false);
  const shortcut = useLocationShortcut(menu);

  // If a GitHub OAuth return lands before the popover has ever been opened, honor it here so
  // the repo becomes the chat's folder without requiring a second click.
  const github = sources?.github;
  const returned = !activated ? github?.state.returned : undefined;
  const takeReturned = github?.onTakeReturned;
  const returnedPrivate = github?.state.repos?.find((item) => item.fullName === returned)?.private ?? false;
  useEffect(() => {
    if (!returned) return;
    takeReturned?.();
    rememberAddedRepo({ fullName: returned, private: returnedPrivate });
    if (githubFolder(returned) !== current) onPick(githubFolder(returned));
  }, [returned, takeReturned, returnedPrivate, current, onPick]);

  const preload = useCallback(() => {
    void preloadFolderPopover();
  }, []);

  const activateAndOpen = useCallback(() => {
    void preloadFolderPopover();
    setPendingOpen(true);
    setActivated(true);
  }, []);

  useLocationOpener(activated ? undefined : menu, activateAndOpen);

  const triggerLabel = cloningRepository ? (
    <span className="acpmux-source-cloning">
      <GitHubGlyph /> {cloningRepository} · {t("source.url.cloning")}
    </span>
  ) : pendingRepository ? (
    <span className="acpmux-source-cloning" data-pending-repository="">
      <GitHubGlyph /> {pendingRepository}
    </span>
  ) : (
    face
  );

  const fallback = (
    <span className="acpmux-location-picker">
      <Tooltip label={pendingRepository || current || label} shortcut={shortcut}>
        <Button
          bare
          type="button"
          className="acpmux-location-button ui-ghost ui-ghost-sm"
          aria-label={label}
          aria-expanded={false}
          aria-haspopup="dialog"
          data-tooltip-label={pendingRepository || current || label}
          data-tooltip-shortcut={shortcut}
          onPointerEnter={preload}
          onFocus={preload}
          onPointerDown={(event) => {
            if (activated || !isMousePress(event)) return;
            activateAndOpen();
          }}
          onClick={() => {
            if (activated) return;
            activateAndOpen();
          }}
        >
          {triggerLabel}
        </Button>
      </Tooltip>
    </span>
  );

  if (!activated) return fallback;

  return (
    <Suspense fallback={fallback}>
      <LazyFolderPopoverContent {...props} initialOpen={pendingOpen} />
    </Suspense>
  );
}
