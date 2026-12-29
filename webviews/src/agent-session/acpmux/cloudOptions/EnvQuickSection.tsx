// Cloud options > Environment variables: Vercel-style KEY / VALUE auto-saving popover synced to the Cloud
// environment the chat starts in (its pick, else the selected folder/repo's environment, else Default).
// Supports root environment variables (`env_vars` / `secrets`) and nested directory `.env` files (`files`),
// pasting a `.env` into any Key input (or multi-line / blank Value input), and immediate auto-save.
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { CloudEnvironment, EnvironmentPatch } from "../../../pages/cloud/environmentModel";
import { DOTENV_LINE_BREAK, parseDotenv } from "../../../pages/shared/dotenv";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useScrollEdges } from "../../../ui/scrollEdges";
import { AUTO_ENVIRONMENT } from "../cloudEnvironmentChoice";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { postNative } from "../native";
import {
  buildQuickDirectoryPatch,
  buildQuickDirectoryRenamePatch,
  folderDisplayName,
  MASKED_VALUE,
  matchingFolderEnvironment,
  mergeQuickRows,
  nestedEnvDirectories,
  normalizeDirectory,
  quickEnvironment,
  quickRowId,
  quickRowsForDirectory,
  ROOT_DIRECTORY,
  type QuickEnvRow,
} from "./envQuick";
import type { CloudOptionsSectionProps } from "./types";
import "./envQuickSection.css";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// Keys that pass on to the menu: Tab and Escape only, so typing/editing inside inputs never triggers menu typeahead.
const PASSES = new Set(["Tab", "Escape"]);

/// Debounce for typing into KEY / VALUE inputs before auto-saving (paste, remove, blur, and Return save immediately).
const AUTOSAVE_DEBOUNCE_MS = 500;

/// Cache of the live app's last `cloud.environment.list` so reopening the popover draws rows on frame 1 with no shift.
let cachedNativeEnvironments: CloudEnvironment[] | undefined;

function readCachedNativeEnvironments(): CloudEnvironment[] | undefined {
  return cachedNativeEnvironments;
}

function writeCachedNativeEnvironments(next: CloudEnvironment[]): void {
  cachedNativeEnvironments = next;
}

async function runWithFinally(
  work: () => Promise<void>,
  onError: (error: unknown) => void,
  onFinally: () => void,
): Promise<void> {
  try {
    await work();
  } catch (error) {
    onError(error);
  } finally {
    onFinally();
  }
}

type Status = { kind: "idle" } | { kind: "saving" } | { kind: "saved" } | { kind: "failed"; reason: "save" | "click" };

type Listing = { state: "loading" } | { state: "failed" } | { state: "ready"; environments: CloudEnvironment[] };

export type EnvQuickSectionProps = CloudOptionsSectionProps & {
  /// The selected local folder (shown in the header pill and matched to a Cloud environment on Auto).
  cwd?: string;
  /// The selected GitHub repository (`owner/name`), shown when a repo is picked instead of a local folder.
  repo?: string;
  /// The host call; the app's by default.
  call?: Call;
  /// Opens Settings > Projects & Setup on the environment shown (its id; none: the page's own pick).
  onOpenSetup?: (environmentId: string | undefined) => void;
};

function applyPatchFallback(environment: CloudEnvironment, patch: EnvironmentPatch): CloudEnvironment {
  const envVars = patch.env_vars ?? environment.env_vars;
  const files = patch.files ?? environment.files;
  const removed = new Set(patch.remove_secrets ?? []);
  const secrets = environment.secrets.filter((secret) => !removed.has(secret.name));
  for (const added of patch.set_secrets ?? []) {
    if (!secrets.some((secret) => secret.name === added.name)) {
      secrets.push({
        name: added.name,
        updated_at: new Date().toISOString(),
        ...(added.hosts ? { hosts: added.hosts } : {}),
        ...(added.header ? { header: added.header } : {}),
      });
    }
  }
  return { ...environment, env_vars: envVars, secrets, ...(files ? { files } : {}) };
}

/// Row height (28px) + vertical gap (5px), used to pre-fill the fixed viewport with ready-to-type Key/Value rows.
const ROW_PITCH_PX = 33;
const LIST_PADDING_Y_PX = 12;

function ensureTrailingBlank(list: QuickEnvRow[], minRows = 1): QuickEnvRow[] {
  const next = [...list];
  const last = next.at(-1);
  if (!last || last.name !== "" || last.value !== "" || last.storedSecret) {
    next.push({ id: quickRowId(), name: "", value: "" });
  }
  while (next.length < minRows) {
    next.push({ id: quickRowId(), name: "", value: "" });
  }
  return next;
}

export function EnvQuickSection({
  value,
  onChange,
  disabled,
  cwd,
  repo,
  call = postNative,
  onOpenSetup,
}: EnvQuickSectionProps) {
  const t = useT();
  const scrollEdges = useScrollEdges();
  const listNodeRef = useRef<HTMLUListElement | null>(null);
  const [slotCount, setSlotCount] = useState(1);
  const slotCountRef = useRef(1);
  const focusRowIdRef = useRef<string | undefined>(undefined);
  const useCache = call === postNative;
  const [listing, setListing] = useState<Listing>(() => {
    const cached = useCache ? readCachedNativeEnvironments() : undefined;
    return cached ? { state: "ready", environments: cached } : { state: "loading" };
  });
  const [directory, setDirectory] = useState<string>(ROOT_DIRECTORY);
  const [addedDirs, setAddedDirs] = useState<string[]>([]);
  const [addingDir, setAddingDir] = useState(false);
  const [dirInput, setDirInput] = useState("");
  const [renamingDir, setRenamingDir] = useState<string | null>(null);
  const [renameInput, setRenameInput] = useState("");
  const [rows, setRows] = useState<QuickEnvRow[]>(() => {
    if (!useCache || !cachedNativeEnvironments) return [];
    const env = quickEnvironment(cachedNativeEnvironments, value.environment, cwd, repo);
    if (!env) return [];
    const base = quickRowsForDirectory(env, ROOT_DIRECTORY);
    return disabled ? base : ensureTrailingBlank(base);
  });
  const [revealAll, setRevealAll] = useState(false);
  const [status, setStatus] = useState<Status>({ kind: "idle" });
  const [held, setHeld] = useState<{ secret: string[]; invalid: string[] }>({ secret: [], invalid: [] });

  const syncedKey = useRef<string | undefined>(undefined);
  const latestEnvRef = useRef<CloudEnvironment | undefined>(undefined);
  const latestDirRef = useRef<string>(directory);
  const latestRowsRef = useRef<QuickEnvRow[]>(rows);
  const inFlightRef = useRef(false);
  const pendingSaveRef = useRef<{ directory: string; rows: QuickEnvRow[] } | undefined>(undefined);
  const debounceRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const mountedRef = useRef(true);
  const commitRowsRef = useRef<
    (candidateRows: QuickEnvRow[], options?: { targetDir?: string; reportInvalid?: boolean }) => Promise<void>
  >(async () => {});

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      if (debounceRef.current) clearTimeout(debounceRef.current);
    };
  }, []);

  useEffect(() => {
    let live = true;
    call("cloud.environment.list", {})
      .then((list) => {
        if (!live) return;
        const next = Array.isArray(list) ? (list as CloudEnvironment[]) : [];
        if (useCache) writeCachedNativeEnvironments(next);
        setListing({ state: "ready", environments: next });
      })
      .catch(() => live && setListing((now) => (now.state === "ready" ? now : { state: "failed" })));
    return () => {
      live = false;
    };
  }, [call, useCache]);

  const environments = listing.state === "ready" ? listing.environments : [];
  const matchedFolder = matchingFolderEnvironment(environments, cwd, repo);
  const environment = quickEnvironment(environments, value.environment, cwd, repo);
  const readOnly = disabled || !environment;

  useLayoutEffect(() => {
    latestEnvRef.current = environment;
  }, [environment]);
  useLayoutEffect(() => {
    latestDirRef.current = directory;
  }, [directory]);
  useLayoutEffect(() => {
    latestRowsRef.current = rows;
  }, [rows]);

  const directories = useMemo(() => {
    const stored = environment ? nestedEnvDirectories(environment) : [];
    const merged = new Set<string>([ROOT_DIRECTORY, ...stored, ...addedDirs]);
    return [...merged];
  }, [environment, addedDirs]);

  const attachList = useCallback(
    (node: HTMLUListElement | null) => {
      listNodeRef.current = node;
      scrollEdges(node);
    },
    [scrollEdges],
  );

  useLayoutEffect(() => {
    const el = listNodeRef.current;
    if (!el || disabled) return;
    const doc = el.ownerDocument;
    let active = true;
    let pending = false;
    const applyFits = (fits: number) => {
      setSlotCount(fits);
      setRows((current) => {
        const padded = ensureTrailingBlank(current, fits);
        latestRowsRef.current = padded;
        return padded;
      });
    };
    const readFits = () => {
      const h = el.clientHeight;
      if (h <= 0) return undefined;
      return Math.max(1, Math.floor((h - LIST_PADDING_Y_PX + 5) / ROW_PITCH_PX));
    };
    if (isPageHidden(doc)) {
      pending = true;
    } else {
      const initialFits = readFits();
      if (initialFits !== undefined && initialFits !== slotCountRef.current) {
        slotCountRef.current = initialFits;
        applyFits(initialFits);
      }
    }
    let observing = false;
    const stopResize = observeElementResize(el, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const fits = readFits();
      if (fits === undefined || fits === slotCountRef.current) return;
      slotCountRef.current = fits;
      const apply = () => {
        if (active) applyFits(fits);
      };
      return observing ? () => flushSync(apply) : apply;
    });
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pending || !active) return;
      pending = false;
      const fits = readFits();
      if (fits !== undefined && fits !== slotCountRef.current) {
        slotCountRef.current = fits;
        flushSync(() => applyFits(fits));
      }
    }, doc);
    return () => {
      active = false;
      stopResize();
      stopVisibility();
    };
  }, [disabled, listing.state, environment?.id]);

  // Sync editable rows when the target environment or active directory switches.
  const envSignature = environment
    ? `${environment.id}:${directory}:${environment.updated_at}:${environment.env_vars.length}:${environment.secrets.length}:${environment.files?.length ?? 0}`
    : undefined;
  useEffect(() => {
    if (!environment || envSignature === syncedKey.current) return;
    syncedKey.current = envSignature;
    const base = quickRowsForDirectory(environment, directory);
    setRows(disabled ? base : ensureTrailingBlank(base, slotCountRef.current));
    setHeld({ secret: [], invalid: [] });
  }, [directory, disabled, environment, envSignature]);

  const commitRows = useCallback(
    async (candidateRows: QuickEnvRow[], options: { targetDir?: string; reportInvalid?: boolean } = {}) => {
      const targetDir = options.targetDir ?? latestDirRef.current;
      const reportInvalid = options.reportInvalid ?? false;
      const env = latestEnvRef.current;
      if (!env || disabled) return;
      if (debounceRef.current) {
        clearTimeout(debounceRef.current);
        debounceRef.current = undefined;
      }
      if (inFlightRef.current) {
        pendingSaveRef.current = { directory: targetDir, rows: candidateRows };
        return;
      }
      const built = buildQuickDirectoryPatch(env, targetDir, candidateRows);
      if (built.invalid.length > 0 && !built.hasChanges) {
        if (reportInvalid) setHeld({ secret: built.heldSecrets, invalid: built.invalid });
        return;
      }
      setHeld({ secret: built.heldSecrets, invalid: reportInvalid ? built.invalid : [] });
      if (!built.hasChanges) return;

      inFlightRef.current = true;
      setStatus({ kind: "saving" });
      await runWithFinally(
        async () => {
          const reply = (await call("cloud.environment.update", {
            id: env.id,
            patch: built.patch,
          })) as CloudEnvironment | undefined;
          if (!mountedRef.current) return;
          const saved = reply && Array.isArray(reply.env_vars) ? reply : applyPatchFallback(env, built.patch);
          latestEnvRef.current = saved;
          if (targetDir === latestDirRef.current) {
            syncedKey.current = `${saved.id}:${targetDir}:${saved.updated_at}:${saved.env_vars.length}:${saved.secrets.length}:${saved.files?.length ?? 0}`;
          }
          setListing((now) => {
            if (now.state !== "ready") return now;
            const updated = now.environments.map((row) => (row.id === saved.id ? saved : row));
            if (useCache) writeCachedNativeEnvironments(updated);
            return { state: "ready", environments: updated };
          });
          // Convert newly saved secrets to write-only secret rows (cleared values) while preserving in-progress typing.
          const savedSecretNames = new Set((built.patch.set_secrets ?? []).map((s) => s.name));
          if (savedSecretNames.size > 0 && targetDir === latestDirRef.current) {
            setRows((current) =>
              ensureTrailingBlank(
                current.map((row) =>
                  savedSecretNames.has(row.name.trim())
                    ? { ...row, name: row.name.trim(), value: "", storedSecret: true }
                    : row,
                ),
                slotCountRef.current,
              ),
            );
          }
          if ((!value.environment || value.environment === AUTO_ENVIRONMENT) && matchedFolder?.id === saved.id) {
            onChange({ environment: saved.id });
          }
          setStatus({ kind: "saved" });
        },
        (error) => {
          if (!mountedRef.current) return;
          const code = (error as { code?: string } | undefined)?.code;
          setStatus({ kind: "failed", reason: code === "transport.gesture_required" ? "click" : "save" });
        },
        () => {
          inFlightRef.current = false;
          const queued = pendingSaveRef.current;
          pendingSaveRef.current = undefined;
          if (queued && mountedRef.current) {
            void commitRowsRef.current(queued.rows, { targetDir: queued.directory, reportInvalid: false });
          }
        },
      );
    },
    [call, disabled, matchedFolder?.id, onChange, useCache, value.environment],
  );

  useLayoutEffect(() => {
    commitRowsRef.current = commitRows;
  }, [commitRows]);

  const scheduleAutoSave = useCallback(
    (nextRows: QuickEnvRow[], targetDir: string) => {
      if (debounceRef.current) clearTimeout(debounceRef.current);
      debounceRef.current = setTimeout(() => {
        debounceRef.current = undefined;
        void commitRows(nextRows, { targetDir, reportInvalid: false });
      }, AUTOSAVE_DEBOUNCE_MS);
    },
    [commitRows],
  );

  const switchDirectory = (nextDir: string) => {
    if (nextDir === directory) return;
    if (debounceRef.current) {
      clearTimeout(debounceRef.current);
      debounceRef.current = undefined;
      void commitRows(latestRowsRef.current, { targetDir: directory, reportInvalid: false });
    }
    setDirectory(nextDir);
    setStatus({ kind: "idle" });
    setHeld({ secret: [], invalid: [] });
    if (environment) {
      const base = quickRowsForDirectory(environment, nextDir);
      const nextRows = disabled ? base : ensureTrailingBlank(base, slotCountRef.current);
      latestRowsRef.current = nextRows;
      setRows(nextRows);
      syncedKey.current = `${environment.id}:${nextDir}:${environment.updated_at}:${environment.env_vars.length}:${environment.secrets.length}:${environment.files?.length ?? 0}`;
    }
  };

  const dirRemove = (dir: string) => {
    if (dir === ROOT_DIRECTORY) return;
    setAddedDirs((now) => now.filter((item) => item !== dir));
    if (environment) {
      void commitRows([], { targetDir: dir, reportInvalid: false });
    }
    if (directory === dir) switchDirectory(ROOT_DIRECTORY);
  };

  const confirmAddDirectory = () => {
    const normalized = normalizeDirectory(dirInput);
    if (normalized === null) return;
    setAddingDir(false);
    setDirInput("");
    if (normalized !== ROOT_DIRECTORY && !directories.includes(normalized)) {
      setAddedDirs((now) => [...now, normalized]);
    }
    switchDirectory(normalized);
  };

  const startRenameDirectory = (dir: string) => {
    if (dir === ROOT_DIRECTORY || readOnly) return;
    setAddingDir(false);
    setRenamingDir(dir);
    setRenameInput(dir);
  };

  const confirmRenameDirectory = () => {
    const oldDir = renamingDir;
    setRenamingDir(null);
    if (!oldDir) return;
    const nextDir = normalizeDirectory(renameInput);
    setRenameInput("");
    if (!nextDir || nextDir === ROOT_DIRECTORY || nextDir === oldDir) return;
    setAddedDirs((now) => {
      const filtered = now.filter((item) => item !== oldDir && item !== nextDir);
      return [...filtered, nextDir];
    });
    const wasActive = directory === oldDir;
    if (wasActive) {
      setDirectory(nextDir);
      latestDirRef.current = nextDir;
    }
    const env = latestEnvRef.current;
    if (!env || disabled) return;
    if (debounceRef.current) {
      clearTimeout(debounceRef.current);
      debounceRef.current = undefined;
    }
    const built = buildQuickDirectoryRenamePatch(env, oldDir, nextDir, wasActive ? latestRowsRef.current : undefined);
    if (!built.hasChanges) return;
    setStatus({ kind: "saving" });
    void call("cloud.environment.update", { id: env.id, patch: built.patch })
      .then((reply) => {
        if (!mountedRef.current) return;
        const saved =
          reply && Array.isArray((reply as CloudEnvironment).env_vars)
            ? (reply as CloudEnvironment)
            : applyPatchFallback(env, built.patch);
        latestEnvRef.current = saved;
        if (latestDirRef.current === nextDir) {
          syncedKey.current = `${saved.id}:${nextDir}:${saved.updated_at}:${saved.env_vars.length}:${saved.secrets.length}:${saved.files?.length ?? 0}`;
          const nextRows = ensureTrailingBlank(quickRowsForDirectory(saved, nextDir), slotCountRef.current);
          latestRowsRef.current = nextRows;
          setRows(nextRows);
        }
        setListing((now) => {
          if (now.state !== "ready") return now;
          const updated = now.environments.map((row) => (row.id === saved.id ? saved : row));
          if (useCache) writeCachedNativeEnvironments(updated);
          return { state: "ready", environments: updated };
        });
        setStatus({ kind: "saved" });
      })
      .catch((error) => {
        if (!mountedRef.current) return;
        const code = (error as { code?: string } | undefined)?.code;
        setStatus({ kind: "failed", reason: code === "transport.gesture_required" ? "click" : "save" });
      });
  };

  const renderedRows: QuickEnvRow[] = readOnly
    ? rows.filter((row) => row.name !== "" || row.value !== "" || row.storedSecret)
    : ensureTrailingBlank(rows, slotCount);

  const firstBlankIndex = renderedRows.findIndex((row) => row.name === "" && row.value === "" && !row.storedSecret);

  const addBlankRow = () => {
    const fresh: QuickEnvRow = { id: quickRowId(), name: "", value: "" };
    focusRowIdRef.current = fresh.id;
    const next = [...ensureTrailingBlank(latestRowsRef.current, slotCountRef.current), fresh];
    latestRowsRef.current = next;
    setRows(next);
  };

  const updateRow = (id: string, patch: Partial<Pick<QuickEnvRow, "name" | "value">>) => {
    setStatus((now) => (now.kind === "saved" || now.kind === "failed" ? { kind: "idle" } : now));
    const list = ensureTrailingBlank(latestRowsRef.current, slotCountRef.current);
    const next = ensureTrailingBlank(
      list.map((row) => (row.id === id ? { ...row, ...patch } : row)),
      slotCountRef.current,
    );
    latestRowsRef.current = next;
    setRows(next);
    scheduleAutoSave(next, directory);
  };

  const removeRow = (id: string) => {
    const next = ensureTrailingBlank(
      latestRowsRef.current.filter((row) => row.id !== id),
      slotCountRef.current,
    );
    latestRowsRef.current = next;
    setRows(next);
    void commitRows(next, { targetDir: directory, reportInvalid: false });
  };

  const pasteInto = (index: number, text: string, replaceAt: boolean): boolean => {
    const pairs = parseDotenv(text);
    if (!pairs) return false;
    const next = ensureTrailingBlank(mergeQuickRows(renderedRows, index, pairs, replaceAt), slotCountRef.current);
    latestRowsRef.current = next;
    setRows(next);
    void commitRows(next, { targetDir: directory, reportInvalid: true });
    return true;
  };

  const isComposingKey = (event: React.KeyboardEvent<HTMLInputElement>) =>
    event.nativeEvent.isComposing || event.keyCode === 229;
  const hasModifierKey = (event: React.KeyboardEvent<HTMLInputElement>) =>
    event.metaKey || event.ctrlKey || event.altKey || event.shiftKey;

  const handleKeyDown = (event: React.KeyboardEvent<HTMLInputElement>) => {
    if (isComposingKey(event)) {
      event.stopPropagation();
      return;
    }
    if (!PASSES.has(event.key)) event.stopPropagation();
    if (event.defaultPrevented || hasModifierKey(event)) return;
    if (event.key === "Enter") {
      event.preventDefault();
      void commitRows(latestRowsRef.current, { targetDir: directory, reportInvalid: true });
    }
  };

  const handleBlur = () => {
    void commitRows(latestRowsRef.current, { targetDir: directory, reportInvalid: false });
  };

  const folderName = folderDisplayName(cwd);
  const scopeLabel = folderName ?? repo ?? environment?.name;
  const scopeIcon = !folderName && repo ? "git.branch" : "folder";

  return (
    <section
      className="cloud-options-envq"
      data-cmux-sensitive=""
      aria-label={t("cloudOptions.env.title")}
      data-cloud-options-section="envQuick"
      data-envq-environment={environment?.id}
      data-envq-directory={directory || "/"}
    >
      <div className="cloud-options-envq-top">
        <div className="cloud-options-envq-header">
          <div className="cloud-options-envq-head">
            <div className="cloud-options-envq-title-group">
              <span className="cloud-options-envq-title">{t("cloudOptions.env.title")}</span>
              {scopeLabel && (
                <span className="cloud-options-envq-scope" title={scopeLabel}>
                  <span className="cloud-options-envq-scope-icon" aria-hidden="true">
                    <Icon name={scopeIcon} size={12} />
                  </span>
                  <span className="cloud-options-envq-name">{scopeLabel}</span>
                </span>
              )}
            </div>
            <div className="cloud-options-envq-head-actions">
              <FooterStatus status={status} />
              {onOpenSetup && (
                <Button
                  variant="ghost"
                  size="sm"
                  icon
                  className="cloud-options-envq-settings"
                  aria-label={t("cloudOptions.envQuick.openSetup")}
                  title={t("cloudOptions.envQuick.openSetup")}
                  data-envq-open-setup=""
                  onClick={() => onOpenSetup(environment?.id)}
                >
                  <Icon name="link.open.newtab" size={14} />
                </Button>
              )}
            </div>
          </div>
          {(listing.state === "loading" || environment) && (
            <p className="cloud-options-envq-vault-note" data-envq-vault-note="">
              <Icon name="security.lock" size={12} />
              <span>{t("cloudOptions.envQuick.vaultPasteHint")}</span>
            </p>
          )}
        </div>

        {listing.state === "failed" && (
          <p className="cloud-options-envq-note" data-envq-failed="">
            {t("cloudOptions.envQuick.unavailable")}
          </p>
        )}
        {listing.state === "ready" && !environment && (
          <p className="cloud-options-envq-note" data-envq-none="">
            {t("cloudOptions.envQuick.noEnvironment")}
          </p>
        )}

        {(listing.state === "loading" || environment) && (
          <>
            <div className="cloud-options-envq-dir-rail" data-envq-directories="">
              <div
                className="cloud-options-envq-dir-tabs"
                role="tablist"
                aria-label={t("cloudOptions.envQuick.directory")}
              >
                {directories.map((dir) => {
                  const active = dir === directory;
                  const isRoot = dir === ROOT_DIRECTORY;
                  const isRenaming = !isRoot && renamingDir === dir;
                  return (
                    <span
                      key={dir || "/"}
                      className="cloud-options-envq-dir-tab-wrap"
                      data-active={active ? "" : undefined}
                      ref={
                        active
                          ? (node) => {
                              node?.scrollIntoView?.({ inline: "nearest", block: "nearest" });
                            }
                          : undefined
                      }
                    >
                      {isRenaming ? (
                        <Input
                          variant="filled"
                          size="sm"
                          className="cloud-options-envq-dir-input"
                          type="text"
                          ref={(node) => {
                            if (node && node.ownerDocument.activeElement !== node) {
                              node.focus();
                              if ("select" in node && typeof node.select === "function") node.select();
                            }
                          }}
                          autoComplete="off"
                          autoCapitalize="off"
                          autoCorrect="off"
                          spellCheck={false}
                          aria-label={t("cloudOptions.envQuick.directory")}
                          data-envq-dir-rename={dir}
                          value={renameInput}
                          onKeyDown={(event) => {
                            if (isComposingKey(event)) {
                              event.stopPropagation();
                              return;
                            }
                            if (!event.defaultPrevented && !hasModifierKey(event)) {
                              if (event.key === "Escape") {
                                event.preventDefault();
                                event.stopPropagation();
                                setRenamingDir(null);
                                setRenameInput("");
                                return;
                              }
                              if (event.key === "Enter") {
                                event.preventDefault();
                                event.stopPropagation();
                                confirmRenameDirectory();
                                return;
                              }
                            }
                            if (!PASSES.has(event.key)) event.stopPropagation();
                          }}
                          onBlur={confirmRenameDirectory}
                          onChange={(event) => setRenameInput(event.target.value)}
                        />
                      ) : (
                        <>
                          <button
                            type="button"
                            role="tab"
                            className="cloud-options-envq-dir-tab"
                            aria-selected={active}
                            title={dir || "/"}
                            data-envq-dir={dir || "/"}
                            onClick={() => switchDirectory(dir)}
                            onDoubleClick={() => startRenameDirectory(dir)}
                          >
                            <Icon name="folder" size={12} />
                            <span className="cloud-options-envq-dir-tab-label">{dir || "/"}</span>
                          </button>
                          {!isRoot && !readOnly && (
                            <button
                              type="button"
                              className="cloud-options-envq-dir-close"
                              aria-label={t("cloudOptions.envQuick.remove", { name: dir })}
                              data-envq-dir-remove={dir}
                              onClick={() => dirRemove(dir)}
                            >
                              <Icon name="action.close" size={12} />
                            </button>
                          )}
                        </>
                      )}
                    </span>
                  );
                })}
              </div>
              {!readOnly &&
                (addingDir ? (
                  <Input
                    variant="filled"
                    size="sm"
                    className="cloud-options-envq-dir-input"
                    type="text"
                    ref={(node) => {
                      if (node && node.ownerDocument.activeElement !== node) node.focus();
                    }}
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    aria-label={t("cloudOptions.envQuick.addDirectory")}
                    placeholder={t("cloudOptions.envQuick.directoryPlaceholder")}
                    data-envq-dir-input=""
                    value={dirInput}
                    onKeyDown={(event) => {
                      if (isComposingKey(event)) {
                        event.stopPropagation();
                        return;
                      }
                      if (!event.defaultPrevented && !hasModifierKey(event)) {
                        if (event.key === "Escape") {
                          event.preventDefault();
                          event.stopPropagation();
                          setAddingDir(false);
                          setDirInput("");
                          return;
                        }
                        if (event.key === "Enter") {
                          event.preventDefault();
                          event.stopPropagation();
                          confirmAddDirectory();
                          return;
                        }
                      }
                      if (!PASSES.has(event.key)) event.stopPropagation();
                    }}
                    onBlur={() => {
                      if (dirInput.trim()) confirmAddDirectory();
                      else setAddingDir(false);
                    }}
                    onChange={(event) => setDirInput(event.target.value)}
                  />
                ) : (
                  <button
                    type="button"
                    className="cloud-options-envq-dir-add"
                    aria-label={t("cloudOptions.envQuick.addDirectory")}
                    title={t("cloudOptions.envQuick.addDirectory")}
                    data-envq-dir-add=""
                    onClick={() => setAddingDir(true)}
                  >
                    <Icon name="action.add" size={12} />
                    {directories.length === 1 && <span>{t("cloudOptions.envQuick.addDirectory")}</span>}
                  </button>
                ))}
            </div>

            <div className="cloud-options-envq-cols">
              <span aria-hidden="true">{t("cloudOptions.envQuick.key")}</span>
              <span aria-hidden="true">{t("cloudOptions.envQuick.value")}</span>
              <Button
                variant="ghost"
                size="sm"
                icon
                className="cloud-options-envq-eye"
                disabled={!environment}
                aria-label={t(revealAll ? "cloudOptions.envQuick.hideAll" : "cloudOptions.envQuick.showAll")}
                title={t(revealAll ? "cloudOptions.envQuick.hideAll" : "cloudOptions.envQuick.showAll")}
                aria-pressed={revealAll}
                data-envq-toggle-all=""
                onClick={() => setRevealAll((now) => !now)}
              >
                <Icon name={revealAll ? "action.hide" : "action.show"} size={14} />
              </Button>
            </div>
          </>
        )}
      </div>

      {(listing.state === "loading" || environment) &&
        (listing.state === "loading" ? (
          <div className="cloud-options-envq-rows" data-envq-loading="">
            <div className="cloud-options-envq-row">
              <div className="cloud-options-envq-skeleton" />
              <div className="cloud-options-envq-skeleton" />
              <span className="cloud-options-envq-spacer" aria-hidden="true" />
            </div>
          </div>
        ) : (
          <ul
            ref={attachList}
            className="cloud-options-envq-rows ui-scroll-edge-fade"
            aria-label={t("cloudOptions.env.title")}
          >
            {renderedRows.map((row, index) => {
              const isBlank = !readOnly && row.name === "" && row.value === "" && !row.storedSecret;
              const isFirstBlank = isBlank && index === firstBlankIndex;
              const isLastRow = index === renderedRows.length - 1;
              const isSecret = row.storedSecret === true;
              return (
                <li
                  className="cloud-options-envq-row"
                  key={row.id}
                  data-envq-row={!isBlank && !isSecret ? row.name : undefined}
                  data-envq-secret={isSecret ? row.name : undefined}
                  data-envq-blank={isBlank ? "" : undefined}
                >
                  <Input
                    variant="filled"
                    size="md"
                    className="cloud-options-envq-input cloud-options-envq-input-key"
                    type="text"
                    ref={(node) => {
                      if (!node || focusRowIdRef.current !== row.id) return;
                      focusRowIdRef.current = undefined;
                      node.focus();
                      node.scrollIntoView?.({ block: "nearest" });
                    }}
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    readOnly={readOnly || isSecret}
                    placeholder={t("cloudOptions.envQuick.key")}
                    aria-label={t("cloudOptions.envQuick.key")}
                    data-envq-key={isFirstBlank ? "blank" : isBlank ? `blank-${index}` : row.name}
                    value={row.name}
                    onKeyDown={handleKeyDown}
                    onBlur={handleBlur}
                    onPaste={(event) => {
                      if (readOnly) return;
                      const text = event.clipboardData.getData("text/plain");
                      if (pasteInto(index, text, true)) event.preventDefault();
                    }}
                    onChange={(event) => updateRow(row.id, { name: event.target.value })}
                  />
                  <Input
                    variant="filled"
                    size="md"
                    className="cloud-options-envq-input cloud-options-envq-input-value"
                    type={revealAll ? "text" : "password"}
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    readOnly={readOnly}
                    placeholder={isSecret ? MASKED_VALUE : t("cloudOptions.envQuick.value")}
                    aria-label={t("cloudOptions.envQuick.value")}
                    data-envq-value={isFirstBlank ? "blank" : isBlank ? `blank-${index}` : row.name}
                    value={row.value}
                    onKeyDown={handleKeyDown}
                    onBlur={handleBlur}
                    onPaste={(event) => {
                      if (readOnly) return;
                      const text = event.clipboardData.getData("text/plain");
                      // Multi-line .env paste (overrides the row pasted over) or paste into a blank row's value fills rows;
                      // single-line values with `=` on an existing row stay intact.
                      const isMultiLine = DOTENV_LINE_BREAK.test(text.trim());
                      if ((isMultiLine || (isBlank && !row.name)) && pasteInto(index, text, true)) {
                        event.preventDefault();
                      }
                    }}
                    onChange={(event) => updateRow(row.id, { value: event.target.value })}
                  />
                  {!readOnly && !isBlank ? (
                    <Button
                      variant="ghost"
                      size="sm"
                      icon
                      className="cloud-options-envq-action"
                      aria-label={t("cloudOptions.envQuick.remove", {
                        name: row.name || t("cloudOptions.envQuick.key"),
                      })}
                      data-envq-remove={isSecret ? undefined : row.name}
                      data-envq-remove-secret={isSecret ? row.name : undefined}
                      onClick={() => removeRow(row.id)}
                    >
                      <Icon name="action.close" size={12} />
                    </Button>
                  ) : !readOnly && isLastRow ? (
                    <Button
                      variant="ghost"
                      size="sm"
                      icon
                      className="cloud-options-envq-action cloud-options-envq-add-row"
                      aria-label={t("cloudOptions.envQuick.addLabel")}
                      title={t("cloudOptions.envQuick.addLabel")}
                      data-envq-add-row=""
                      onClick={addBlankRow}
                    >
                      <Icon name="action.add" size={12} />
                    </Button>
                  ) : (
                    <span className="cloud-options-envq-spacer" aria-hidden="true" />
                  )}
                </li>
              );
            })}
            {readOnly && rows.length === 0 && (
              <li className="cloud-options-envq-note" data-envq-empty="">
                {t("cloudOptions.envQuick.empty")}
              </li>
            )}
          </ul>
        ))}

      {(held.secret.length > 0 || held.invalid.length > 0) && <HeldLine held={held} />}
    </section>
  );
}

function FooterStatus({ status }: { status: Status }) {
  const t = useT();
  if (status.kind === "idle") return null;
  if (status.kind === "saving") {
    return (
      <output className="cloud-options-envq-note" data-envq-status="saving">
        {t("cloudOptions.envQuick.saving")}
      </output>
    );
  }
  if (status.kind === "saved") {
    return (
      <output className="cloud-options-envq-note" data-envq-status="saved">
        {t("composer.envSaved")}
      </output>
    );
  }
  return (
    <output className="cloud-options-envq-note" data-envq-status="failed" data-tone="error">
      {t(status.reason === "click" ? "cloudOptions.envQuick.needsClick" : "cloudOptions.envQuick.saveFailed")}
    </output>
  );
}

function HeldLine({ held }: { held: { secret: string[]; invalid: string[] } }) {
  const t = useT();
  return (
    <output className="cloud-options-envq-status">
      {held.secret.length > 0 && (
        <span className="cloud-options-envq-note" data-envq-status="secret">
          {t("cloudOptions.envQuick.looksSecret", { names: held.secret.join(", ") })}
        </span>
      )}
      {held.invalid.length > 0 && (
        <span className="cloud-options-envq-note" data-envq-status="invalid" data-tone="error">
          {t("cloudOptions.envQuick.invalidNames", { names: held.invalid.join(", ") })}
        </span>
      )}
    </output>
  );
}
