// Cloud options > Environment variables: Vercel-style KEY / VALUE editor synced to the Cloud environment the chat
// starts in (its pick, else the selected folder/repo's environment, else Default). Pasting a `.env` file into any
// Key input (or multi-line / empty Value input) immediately fills in the rows; values are password-masked by default
// with a header Eye button to reveal or hide all of them at once.
import { useEffect, useMemo, useRef, useState } from "react";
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

type Status = { kind: "idle" } | { kind: "saving" } | { kind: "saved" } | { kind: "failed"; reason: "save" | "click" };

type Listing = { state: "loading" } | { state: "failed" } | { state: "ready"; environments: CloudEnvironment[] };

export type EnvQuickSectionProps = CloudOptionsSectionProps & {
  /// The selected local folder (shown at the top with a folder icon, and matched to a Cloud environment on Auto).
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
  const [listing, setListing] = useState<Listing>({ state: "loading" });
  const [rows, setRows] = useState<QuickEnvRow[]>([]);
  const [revealAll, setRevealAll] = useState(false);
  const [status, setStatus] = useState<Status>({ kind: "idle" });
  const [held, setHeld] = useState<{ secret: string[]; invalid: string[] }>({ secret: [], invalid: [] });
  const syncedKey = useRef<string | undefined>(undefined);

  useEffect(() => {
    let live = true;
    call("cloud.environment.list", {})
      .then((list) => live && setListing({ state: "ready", environments: Array.isArray(list) ? list : [] }))
      .catch(() => live && setListing({ state: "failed" }));
    return () => {
      live = false;
    };
  }, [call]);

  const environments = listing.state === "ready" ? listing.environments : [];
  const matchedFolder = matchingFolderEnvironment(environments, cwd, repo);
  const environment = quickEnvironment(environments, value.environment, cwd, repo);
  const saving = status.kind === "saving";
  const readOnly = disabled || !environment;

  // Sync editable rows when the target environment loads or switches.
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

  const draft = useMemo(() => (environment ? buildQuickDraftPatch(environment, rows) : undefined), [environment, rows]);
  const canSave = !readOnly && !saving && !!draft && draft.hasChanges && draft.invalid.length === 0;

  const renderedRows: QuickEnvRow[] = readOnly
    ? rows.filter((row) => row.name !== "" || row.value !== "" || row.storedSecret)
    : ensureTrailingBlank(rows);

  const updateRow = (id: string, patch: Partial<Pick<QuickEnvRow, "name" | "value">>) => {
    setStatus({ kind: "idle" });
    setHeld({ secret: [], invalid: [] });
    setRows((current) => {
      const list = ensureTrailingBlank(current);
      const next = list.map((row) => (row.id === id ? { ...row, ...patch } : row));
      return ensureTrailingBlank(next);
    });
  };

  const removeRow = (id: string) => {
    setStatus({ kind: "idle" });
    setHeld({ secret: [], invalid: [] });
    setRows((current) => ensureTrailingBlank(current.filter((row) => row.id !== id)));
  };

  const pasteInto = (index: number, text: string, replaceAt: boolean): boolean => {
    const pairs = parseDotenv(text);
    if (!pairs) return false;
    setStatus({ kind: "idle" });
    setHeld({ secret: [], invalid: [] });
    setRows(ensureTrailingBlank(mergeQuickRows(renderedRows, index, pairs, replaceAt)));
    return true;
  };

  const save = async () => {
    if (!environment || !draft) return;
    if (draft.invalid.length > 0) {
      setHeld({ secret: draft.heldSecrets, invalid: draft.invalid });
      return;
    }
    setHeld({ secret: draft.heldSecrets, invalid: [] });
    if (!draft.hasChanges) return;
    setStatus({ kind: "saving" });
    try {
      const reply = (await call("cloud.environment.update", {
        id: environment.id,
        patch: draft.patch,
      })) as CloudEnvironment | undefined;
      const saved = reply && Array.isArray(reply.env_vars) ? reply : applyPatchFallback(environment, draft.patch);
      syncedKey.current = `${saved.id}:${saved.updated_at}:${saved.env_vars.length}:${saved.secrets.length}`;
      setListing((now) =>
        now.state === "ready"
          ? { state: "ready", environments: now.environments.map((row) => (row.id === saved.id ? saved : row)) }
          : now,
      );
      setRows(ensureTrailingBlank(quickRowsFromEnvironment(saved)));
      if ((!value.environment || value.environment === AUTO_ENVIRONMENT) && matchedFolder?.id === environment.id) {
        onChange({ environment: environment.id });
      }
      setStatus({ kind: "saved" });
    } catch (error) {
      const code = (error as { code?: string } | undefined)?.code;
      setStatus({ kind: "failed", reason: code === "transport.gesture_required" ? "click" : "save" });
    }
  };

  const stopMenuKeys = (event: React.KeyboardEvent<HTMLInputElement>) => {
    if (!PASSES.has(event.key)) event.stopPropagation();
    if ((event.metaKey || event.ctrlKey) && event.key === "Enter" && canSave) {
      event.preventDefault();
      void save();
    }
  };

  const folderName = folderDisplayName(cwd);
  const scopeLabel = folderName ?? repo ?? environment?.name;
  const scopeIcon = !folderName && repo ? "git.branch" : "folder";
  const hasFilledRows = renderedRows.some(
    (row, index) =>
      !(!readOnly && index === renderedRows.length - 1 && row.name === "" && row.value === "" && !row.storedSecret),
  );
  const showActionsCol = !readOnly && hasFilledRows;

  return (
    <section
      className="cloud-options-envq"
      data-cmux-sensitive=""
      aria-label={t("cloudOptions.env.title")}
      data-cloud-options-section="envQuick"
      data-envq-environment={environment?.id}
    >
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
        {environment && (
          <Button
            variant="ghost"
            size="sm"
            icon
            className="cloud-options-envq-eye"
            aria-label={t(revealAll ? "cloudOptions.envQuick.hideAll" : "cloudOptions.envQuick.showAll")}
            aria-pressed={revealAll}
            data-envq-toggle-all=""
            onClick={() => setRevealAll((now) => !now)}
          >
            <Icon name={revealAll ? "action.hide" : "action.show"} size={14} />
          </Button>
        )}
      </div>

      {listing.state === "loading" && (
        <p className="cloud-options-envq-note" data-envq-loading="">
          {t("cloudOptions.envQuick.loading")}
        </p>
      )}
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

      {environment && (
        <>
          <div className="cloud-options-envq-cols" data-has-actions={showActionsCol || undefined} aria-hidden="true">
            <span>{t("cloudOptions.envQuick.key")}</span>
            <span>{t("cloudOptions.envQuick.value")}</span>
            {showActionsCol && <span />}
          </div>

          <ul className="cloud-options-envq-rows" aria-label={t("cloudOptions.env.title")}>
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
                  data-has-actions={showActionsCol || undefined}
                  key={row.id}
                  data-envq-row={!isBlank && !isSecret ? row.name : undefined}
                  data-envq-secret={isSecret ? row.name : undefined}
                  data-envq-blank={isBlank ? "" : undefined}
                >
                  <Input
                    variant="filled"
                    size="md"
                    className="cloud-options-envq-input"
                    type="text"
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    readOnly={readOnly || isSecret}
                    disabled={saving}
                    placeholder={t("cloudOptions.envQuick.key")}
                    aria-label={t("cloudOptions.envQuick.key")}
                    data-envq-key={isBlank ? "blank" : row.name}
                    value={row.name}
                    onKeyDown={stopMenuKeys}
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
                    className="cloud-options-envq-input"
                    type={revealAll ? "text" : "password"}
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    readOnly={readOnly}
                    disabled={saving}
                    placeholder={isSecret ? MASKED_VALUE : t("cloudOptions.envQuick.value")}
                    aria-label={t("cloudOptions.envQuick.value")}
                    data-envq-value={isBlank ? "blank" : row.name}
                    value={row.value}
                    onKeyDown={stopMenuKeys}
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
                  {showActionsCol &&
                    (!isBlank ? (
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
                        disabled={saving}
                        onClick={() => removeRow(row.id)}
                      >
                        <Icon name="action.close" size={12} />
                      </Button>
                    ) : (
                      <span className="cloud-options-envq-spacer" aria-hidden="true" />
                    ))}
                </li>
              );
            })}
            {readOnly && rows.length === 0 && (
              <li className="cloud-options-envq-note" data-envq-empty="">
                {t("cloudOptions.envQuick.empty")}
              </li>
            )}
          </ul>

          <p className="cloud-options-envq-vault-note" data-envq-vault-note="">
            <Icon name="security.lock" size={12} />
            <span>{t("cloudOptions.envQuick.vaultPasteHint")}</span>
          </p>
        </>
      )}

      <StatusLine status={status} held={held} />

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
        {environment && !readOnly && (
          <Button
            variant="solid"
            size="sm"
            className="cloud-options-envq-save"
            data-envq-save=""
            disabled={!canSave}
            onClick={() => void save()}
          >
            {t("artifact.save")}
          </Button>
        )}
      </div>
    </section>
  );
}

function StatusLine({ status, held }: { status: Status; held: { secret: string[]; invalid: string[] } }) {
  const t = useT();
  const lines: { key: string; text: string; tone?: "error" }[] = [];
  if (status.kind === "saving") lines.push({ key: "saving", text: t("cloudOptions.envQuick.saving") });
  if (status.kind === "saved") lines.push({ key: "saved", text: t("cloudOptions.envQuick.saved") });
  if (status.kind === "failed")
    lines.push({
      key: "failed",
      text: t(status.reason === "click" ? "cloudOptions.envQuick.needsClick" : "cloudOptions.envQuick.saveFailed"),
      tone: "error",
    });
  if (held.secret.length)
    lines.push({ key: "secret", text: t("cloudOptions.envQuick.looksSecret", { names: held.secret.join(", ") }) });
  if (held.invalid.length)
    lines.push({
      key: "invalid",
      text: t("cloudOptions.envQuick.invalidNames", { names: held.invalid.join(", ") }),
      tone: "error",
    });
  if (!lines.length) return null;
  return (
    <output className="cloud-options-envq-status">
      {lines.map((line) => (
        <span key={line.key} className="cloud-options-envq-note" data-envq-status={line.key} data-tone={line.tone}>
          {line.text}
        </span>
      ))}
    </output>
  );
}
