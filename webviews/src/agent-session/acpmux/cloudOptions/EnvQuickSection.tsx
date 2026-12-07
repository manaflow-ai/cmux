// Cloud options > Environment variables: Vercel-style KEY / VALUE auto-saving popover synced to the Cloud
// environment the chat starts in (its pick, else the selected folder/repo's environment, else Default).
// Pasting a `.env` file into any Key input (or multi-line / blank Value input) fills rows and saves immediately;
// edits auto-save on blur, Return, or after a short pause; removing a row saves immediately.
import { useCallback, useEffect, useRef, useState } from "react";
import type { CloudEnvironment, EnvironmentPatch } from "../../../pages/cloud/environmentModel";
import { parseDotenv } from "../../../pages/shared/dotenv";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { AUTO_ENVIRONMENT } from "../cloudEnvironmentChoice";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { postNative } from "../native";
import {
  buildQuickDraftPatch,
  folderDisplayName,
  MASKED_VALUE,
  matchingFolderEnvironment,
  mergeQuickRows,
  quickEnvironment,
  quickRowId,
  quickRowsFromEnvironment,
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
  return { ...environment, env_vars: envVars, secrets };
}

function ensureTrailingBlank(list: QuickEnvRow[]): QuickEnvRow[] {
  const last = list.at(-1);
  if (last && last.name === "" && last.value === "" && !last.storedSecret) return list;
  return [...list, { id: quickRowId(), name: "", value: "" }];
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
  const useCache = call === postNative;
  const [listing, setListing] = useState<Listing>(() =>
    useCache && cachedNativeEnvironments
      ? { state: "ready", environments: cachedNativeEnvironments }
      : { state: "loading" },
  );
  const [rows, setRows] = useState<QuickEnvRow[]>(() => {
    if (!useCache || !cachedNativeEnvironments) return [];
    const env = quickEnvironment(cachedNativeEnvironments, value.environment, cwd, repo);
    if (!env) return [];
    const base = quickRowsFromEnvironment(env);
    return disabled ? base : ensureTrailingBlank(base);
  });
  const [revealAll, setRevealAll] = useState(false);
  const [status, setStatus] = useState<Status>({ kind: "idle" });
  const [held, setHeld] = useState<{ secret: string[]; invalid: string[] }>({ secret: [], invalid: [] });

  const syncedKey = useRef<string | undefined>(undefined);
  const latestEnvRef = useRef<CloudEnvironment | undefined>(undefined);
  const latestRowsRef = useRef<QuickEnvRow[]>(rows);
  const listRef = useRef<HTMLUListElement | null>(null);
  const [scrollFade, setScrollFade] = useState<{ top: boolean; bottom: boolean }>({ top: false, bottom: false });
  const inFlightRef = useRef(false);
  const pendingRowsRef = useRef<QuickEnvRow[] | undefined>(undefined);
  const debounceRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const mountedRef = useRef(true);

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
        if (useCache) cachedNativeEnvironments = next;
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
  latestEnvRef.current = environment;
  latestRowsRef.current = rows;
  const readOnly = disabled || !environment;

  // Sync editable rows when the target environment loads or switches (never overwriting active local edits).
  const envSignature = environment
    ? `${environment.id}:${environment.updated_at}:${environment.env_vars.length}:${environment.secrets.length}`
    : undefined;
  useEffect(() => {
    if (!environment || envSignature === syncedKey.current) return;
    syncedKey.current = envSignature;
    const base = quickRowsFromEnvironment(environment);
    setRows(disabled ? base : ensureTrailingBlank(base));
    setHeld({ secret: [], invalid: [] });
  }, [disabled, environment, envSignature]);

  const commitRows = useCallback(
    async (candidateRows: QuickEnvRow[], { reportInvalid = false }: { reportInvalid?: boolean } = {}) => {
      const env = latestEnvRef.current;
      if (!env || disabled) return;
      if (debounceRef.current) {
        clearTimeout(debounceRef.current);
        debounceRef.current = undefined;
      }
      if (inFlightRef.current) {
        pendingRowsRef.current = candidateRows;
        return;
      }
      const built = buildQuickDraftPatch(env, candidateRows);
      if (built.invalid.length > 0 && !built.hasChanges) {
        if (reportInvalid) setHeld({ secret: built.heldSecrets, invalid: built.invalid });
        return;
      }
      setHeld({ secret: built.heldSecrets, invalid: reportInvalid ? built.invalid : [] });
      if (!built.hasChanges) return;

      inFlightRef.current = true;
      setStatus({ kind: "saving" });
      try {
        const reply = (await call("cloud.environment.update", {
          id: env.id,
          patch: built.patch,
        })) as CloudEnvironment | undefined;
        if (!mountedRef.current) return;
        const saved = reply && Array.isArray(reply.env_vars) ? reply : applyPatchFallback(env, built.patch);
        latestEnvRef.current = saved;
        syncedKey.current = `${saved.id}:${saved.updated_at}:${saved.env_vars.length}:${saved.secrets.length}`;
        setListing((now) => {
          if (now.state !== "ready") return now;
          const updated = now.environments.map((row) => (row.id === saved.id ? saved : row));
          if (useCache) cachedNativeEnvironments = updated;
          return { state: "ready", environments: updated };
        });
        // Convert newly saved secrets to write-only secret rows (cleared values) while preserving any in-progress typing.
        const savedSecretNames = new Set((built.patch.set_secrets ?? []).map((s) => s.name));
        if (savedSecretNames.size > 0) {
          setRows((current) =>
            ensureTrailingBlank(
              current.map((row) =>
                savedSecretNames.has(row.name.trim())
                  ? { ...row, name: row.name.trim(), value: "", storedSecret: true }
                  : row,
              ),
            ),
          );
        }
        if ((!value.environment || value.environment === AUTO_ENVIRONMENT) && matchedFolder?.id === saved.id) {
          onChange({ environment: saved.id });
        }
        setStatus({ kind: "saved" });
      } catch (error) {
        if (!mountedRef.current) return;
        const code = (error as { code?: string } | undefined)?.code;
        setStatus({ kind: "failed", reason: code === "transport.gesture_required" ? "click" : "save" });
      } finally {
        inFlightRef.current = false;
        const queued = pendingRowsRef.current;
        pendingRowsRef.current = undefined;
        if (queued && mountedRef.current) void commitRows(queued, { reportInvalid: false });
      }
    },
    [call, disabled, matchedFolder?.id, onChange, useCache, value.environment],
  );

  const scheduleAutoSave = useCallback(
    (nextRows: QuickEnvRow[]) => {
      if (debounceRef.current) clearTimeout(debounceRef.current);
      debounceRef.current = setTimeout(() => {
        debounceRef.current = undefined;
        void commitRows(nextRows, { reportInvalid: false });
      }, AUTOSAVE_DEBOUNCE_MS);
    },
    [commitRows],
  );

  const renderedRows: QuickEnvRow[] = readOnly
    ? rows.filter((row) => row.name !== "" || row.value !== "" || row.storedSecret)
    : ensureTrailingBlank(rows);

  const updateScrollFade = useCallback(() => {
    const el = listRef.current;
    if (!el) return;
    const top = el.scrollTop > 2;
    const bottom = el.scrollHeight - el.clientHeight - el.scrollTop > 2;
    setScrollFade((now) => (now.top === top && now.bottom === bottom ? now : { top, bottom }));
  }, []);

  useEffect(() => {
    updateScrollFade();
    const el = listRef.current;
    if (!el || typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(updateScrollFade);
    observer.observe(el);
    return () => observer.disconnect();
  }, [renderedRows.length, listing.state, updateScrollFade]);

  const updateRow = (id: string, patch: Partial<Pick<QuickEnvRow, "name" | "value">>) => {
    setStatus((now) => (now.kind === "saved" || now.kind === "failed" ? { kind: "idle" } : now));
    const list = ensureTrailingBlank(latestRowsRef.current);
    const next = ensureTrailingBlank(list.map((row) => (row.id === id ? { ...row, ...patch } : row)));
    latestRowsRef.current = next;
    setRows(next);
    scheduleAutoSave(next);
  };

  const removeRow = (id: string) => {
    const next = ensureTrailingBlank(latestRowsRef.current.filter((row) => row.id !== id));
    latestRowsRef.current = next;
    setRows(next);
    void commitRows(next, { reportInvalid: false });
  };

  const pasteInto = (index: number, text: string, replaceAt: boolean): boolean => {
    const pairs = parseDotenv(text);
    if (!pairs) return false;
    const next = ensureTrailingBlank(mergeQuickRows(renderedRows, index, pairs, replaceAt));
    latestRowsRef.current = next;
    setRows(next);
    void commitRows(next, { reportInvalid: true });
    return true;
  };

  const handleKeyDown = (event: React.KeyboardEvent<HTMLInputElement>) => {
    if (!PASSES.has(event.key)) event.stopPropagation();
    if (event.key === "Enter") {
      event.preventDefault();
      void commitRows(latestRowsRef.current, { reportInvalid: true });
    }
  };

  const handleBlur = () => {
    void commitRows(latestRowsRef.current, { reportInvalid: false });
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
    >
      <div className="cloud-options-envq-header">
        <div className="cloud-options-envq-head">
          <div className="cloud-options-envq-title-group">
            <span className="cloud-options-envq-title">{t("cloudOptions.env.title")}</span>
            {scopeLabel && (
              <span className="cloud-options-envq-scope" title={scopeLabel}>
                <span className="cloud-options-envq-scope-icon" aria-hidden="true">
                  <Icon name={scopeIcon} size={11} />
                </span>
                <span className="cloud-options-envq-name">{scopeLabel}</span>
              </span>
            )}
          </div>
          <Button
            variant="ghost"
            size="sm"
            icon
            className="cloud-options-envq-eye"
            disabled={!environment}
            aria-label={t(revealAll ? "cloudOptions.envQuick.hideAll" : "cloudOptions.envQuick.showAll")}
            aria-pressed={revealAll}
            data-envq-toggle-all=""
            onClick={() => setRevealAll((now) => !now)}
          >
            <Icon name={revealAll ? "action.hide" : "action.show"} size={14} />
          </Button>
        </div>
        {(listing.state === "loading" || environment) && (
          <p className="cloud-options-envq-vault-note" data-envq-vault-note="">
            <Icon name="security.lock" size={11} />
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
          <div className="cloud-options-envq-cols" aria-hidden="true">
            <span>{t("cloudOptions.envQuick.key")}</span>
            <span>{t("cloudOptions.envQuick.value")}</span>
            <span />
          </div>

          {listing.state === "loading" ? (
            <div className="cloud-options-envq-rows" data-envq-loading="">
              <div className="cloud-options-envq-row">
                <div className="cloud-options-envq-skeleton" />
                <div className="cloud-options-envq-skeleton" />
                <span className="cloud-options-envq-spacer" aria-hidden="true" />
              </div>
            </div>
          ) : (
            <ul
              ref={listRef}
              className="cloud-options-envq-rows"
              aria-label={t("cloudOptions.env.title")}
              data-scroll-top={scrollFade.top ? "" : undefined}
              data-scroll-bottom={scrollFade.bottom ? "" : undefined}
              onScroll={updateScrollFade}
            >
              {renderedRows.map((row, index) => {
                const isBlank =
                  !readOnly &&
                  index === renderedRows.length - 1 &&
                  row.name === "" &&
                  row.value === "" &&
                  !row.storedSecret;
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
                      autoComplete="off"
                      autoCapitalize="off"
                      autoCorrect="off"
                      spellCheck={false}
                      readOnly={readOnly || isSecret}
                      placeholder={t("cloudOptions.envQuick.key")}
                      aria-label={t("cloudOptions.envQuick.key")}
                      data-envq-key={isBlank ? "blank" : row.name}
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
                      data-envq-value={isBlank ? "blank" : row.name}
                      value={row.value}
                      onKeyDown={handleKeyDown}
                      onBlur={handleBlur}
                      onPaste={(event) => {
                        if (readOnly) return;
                        const text = event.clipboardData.getData("text/plain");
                        // Multi-line .env paste or paste into a blank row's value fills rows; single-line values with `=` stay intact.
                        if ((/\r?\n/.test(text.trim()) || (isBlank && !row.name)) && pasteInto(index, text, isBlank)) {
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
          )}
        </>
      )}

      {(held.secret.length > 0 || held.invalid.length > 0) && <HeldLine held={held} />}

      <div className="cloud-options-envq-footer">
        {onOpenSetup ? (
          <Button
            variant="ghost"
            size="sm"
            className="cloud-options-envq-open"
            data-envq-open-setup=""
            onClick={() => onOpenSetup(environment?.id)}
          >
            {t("cloudOptions.envQuick.openSetup")}
          </Button>
        ) : (
          <span />
        )}
        <FooterStatus status={status} />
      </div>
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
        {t("cloudOptions.envQuick.saved")}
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
