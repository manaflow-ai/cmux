// Project & GitHub icons for Settings > Environments (mirroring composer's ProjectBadge & FolderPopover):
// asks the host (`cmux.settings.worktree.icon`) for the project's GitHub owner avatar, local favicon /
// `.cmux/icon` / AppIcon, or framework/language glyph, falling back cleanly to GitHubMark for GitHub repos
// or a plain folder/cloud icon.
import { useEffect, useState, type CSSProperties } from "react";
import { GitHubMark } from "../../../agent-session/acpmux/GitHubIcons";
import { GLYPHS } from "../../../agent-session/acpmux/projectGlyphs";
import type { ProjectIcon } from "../../../agent-session/acpmux/projectIcon";
import { useStore } from "../context";
import { Icon } from "../icons";
import type { SettingsStore } from "../store";

const MAX_KEPT_ICONS = 200;
const NO_ICON: ProjectIcon = {};

type IconCache = {
  byKey: Map<string, ProjectIcon>;
  byRoot: Map<string, ProjectIcon>;
  byOwner: Map<string, ProjectIcon>;
  pending: Map<string, Promise<ProjectIcon>>;
};

const storeCaches = new WeakMap<SettingsStore, IconCache>();

function cacheFor(store: SettingsStore): IconCache {
  let cache = storeCaches.get(store);
  if (!cache) {
    cache = {
      byKey: new Map(),
      byRoot: new Map(),
      byOwner: new Map(),
      pending: new Map(),
    };
    storeCaches.set(store, cache);
  }
  return cache;
}

function ownerOf(repo: string | null | undefined): string | undefined {
  if (!repo) return undefined;
  const trimmed = repo.trim();
  const slash = trimmed.indexOf("/");
  if (slash <= 0 || slash === trimmed.length - 1) return undefined;
  return trimmed.slice(0, slash).toLowerCase();
}

function trimMap(map: Map<string, ProjectIcon>): void {
  while (map.size > MAX_KEPT_ICONS) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
}

function requestKey(path: string | undefined, repo: string | undefined): string | undefined {
  if (path) return `path:${path}`;
  if (repo) return `repo:${repo.trim().toLowerCase()}`;
  return undefined;
}

function loadProjectIcon(
  store: SettingsStore,
  key: string,
  params: { path?: string; repo?: string },
  root: string | undefined,
  owner: string | undefined,
): Promise<ProjectIcon> {
  const cache = cacheFor(store);
  const inFlight = cache.pending.get(key);
  if (inFlight) return inFlight;
  const request = store
    .projectIcon(params)
    .then((icon) => {
      if (icon.src || icon.glyph) {
        cache.byKey.set(key, icon);
        if (root) cache.byRoot.set(root, icon);
        if (owner && icon.src) cache.byOwner.set(owner, { src: icon.src });
        trimMap(cache.byKey);
        trimMap(cache.byRoot);
        trimMap(cache.byOwner);
      }
      return icon;
    })
    .catch((): ProjectIcon => NO_ICON)
    .finally(() => cache.pending.delete(key));
  cache.pending.set(key, request);
  return request;
}

export function useSettingsProjectIcon(path: string | undefined, repo?: string | null, root?: string): ProjectIcon {
  const store = useStore();
  const normalizedRepo = repo?.trim() || undefined;
  const key = requestKey(path, normalizedRepo);
  const owner = ownerOf(normalizedRepo);
  const cache = cacheFor(store);

  const [state, setState] = useState<{ key: string; icon: ProjectIcon } | undefined>(() =>
    key && cache.byKey.has(key) ? { key, icon: cache.byKey.get(key)! } : undefined,
  );

  useEffect(() => {
    if (!key || cache.byKey.has(key)) return;
    let live = true;
    const params: { path?: string; repo?: string } = {
      ...(path ? { path } : {}),
      ...(normalizedRepo ? { repo: normalizedRepo } : {}),
    };
    void loadProjectIcon(store, key, params, root, owner).then((icon) => {
      if (live) setState({ key, icon });
    });
    return () => {
      live = false;
    };
  }, [cache, key, normalizedRepo, owner, path, root, store]);

  if (!key) return NO_ICON;
  if (cache.byKey.has(key)) return cache.byKey.get(key)!;
  const sharedByRoot = root ? cache.byRoot.get(root) : undefined;
  if (sharedByRoot) return sharedByRoot;
  const sharedByOwner = owner ? cache.byOwner.get(owner) : undefined;
  if (sharedByOwner) return sharedByOwner;
  return state?.key === key ? state.icon : NO_ICON;
}

export type SettingsProjectIconVariant = "list" | "menu" | "hero";

/** Preserves a project's GitHub owner avatar, favicon, framework glyph, or GitHub mark (matching the composer picker). */
export function SettingsProjectIcon({
  path,
  repo,
  root,
  variant = "list",
  fallback = "folder",
}: {
  path?: string;
  repo?: string | null;
  root?: string;
  variant?: SettingsProjectIconVariant;
  fallback?: "folder" | "cloud";
}) {
  const icon = useSettingsProjectIcon(path, repo, root);
  const [broken, setBroken] = useState<string | undefined>();
  const shown = icon.src && icon.src !== broken ? icon.src : undefined;
  const glyph = !shown && icon.glyph ? GLYPHS[icon.glyph] : undefined;
  const isGitHub = Boolean(repo?.trim());
  const glyphSize = variant === "hero" ? 20 : 14;
  const fallbackClass = variant === "menu" ? "project-setup-menu-icon" : "project-setup-list-icon";

  return (
    <span
      className={`project-setup-icon-badge project-setup-icon-badge--${variant}`}
      style={glyph ? ({ "--project-setup-glyph": glyph.color } as CSSProperties) : undefined}
      data-project-icon={shown ? "" : undefined}
      data-project-glyph={glyph ? icon.glyph : undefined}
      data-project-github={!shown && !glyph && isGitHub ? "" : undefined}
      data-project-folder={!shown && !glyph && !isGitHub ? "" : undefined}
      aria-hidden="true"
    >
      {shown ? (
        <img src={shown} alt="" draggable={false} onError={() => setBroken(shown)} />
      ) : glyph ? (
        <svg width={glyphSize} height={glyphSize} viewBox="0 0 24 24" aria-hidden="true" focusable="false">
          <path fill="currentColor" d={glyph.path} />
        </svg>
      ) : isGitHub ? (
        <GitHubMark size={glyphSize} />
      ) : (
        <Icon name={fallback} className={variant === "hero" ? undefined : fallbackClass} />
      )}
    </span>
  );
}
