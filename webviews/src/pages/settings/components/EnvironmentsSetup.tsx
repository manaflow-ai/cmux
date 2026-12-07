// Where a person sets up how their Cloud machines start: the account's Cloud environments (the Default first),
// then the picked one with everything a new machine starts with, on one page: its name, setup script,
// environment variables (Key and Value boxes; ⌘V a .env fills them), network secrets (sent only to their hosts,
// in a request header, by the vault's edge: the machine never holds the value) and network access. The fields are
// the composer's Environment editor's (pages/cloud/EnvironmentFields.tsx) over the same EnvironmentStore, so both
// save the same way. Drawn with Settings' own parts (GroupHeader, `.rows.models-rows` lists, `.row` rows, Button),
// and self-contained: it mounts as a card in a Settings category (CloudEnvironmentsCard) or as a page of its own.
//
// Signed out, it draws only the sign-in prompt and asks for nothing: variables and secrets belong to an account,
// so none is read or written before the app knows whose they are (projectSetup.ts). The app refuses the requests
// anyway while signed out (CloudEnvironmentRunner's `cloud_disabled`).
//
// Every request goes through `cmux.settings.cloud_environment` to the platform's `/v1/cloud-environments`, as the
// composer's do (#47676). The list is read when it mounts, on Refresh and after each save; it does not poll.
import { useCallback, useEffect, useId, useMemo, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import {
  nestedEnvDirectoriesFromFiles,
  normalizeDirectory,
  readDirectoryEnvVars,
  renameDirectoryEnvFile,
  ROOT_DIRECTORY,
  writeDirectoryEnvVars,
} from "../../cloud/environmentDirectories";
import { EnvironmentNetwork, EnvironmentScript, EnvironmentValues } from "../../cloud/EnvironmentFields";
import {
  environmentPatch,
  rowId,
  type CloudEnvironment,
  type EnvironmentClient,
  type EnvironmentDraft,
  type VariableDraft,
} from "../../cloud/environmentModel";
import { DOTENV_LINE_BREAK, KEY_SHAPED, mergeDotenv, parseDotenv } from "../../shared/dotenv";
import { EnvironmentStore } from "../../cloud/environmentStore";
import { environmentErrorKeys, useEnvironmentReads } from "../../cloud/environmentView";
import { L } from "../../cloud/strings";
import type { Strings } from "../../shared/i18n";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useSettingsSelector, useStore } from "../context";
import { Select } from "../editors/Select";
import { Icon } from "../icons";
import type { SettingsState, SettingsStore } from "../store";
import { locale, t } from "../strings";
import { GroupHeader } from "./GroupHeader";
import { orderedEnvironments, projectSetupAccess, selectedEnvironment } from "./projectSetup";
import "../../cloud/environment.css";

/** The editor's client over the Settings page's host. */
function settingsEnvironmentClient(store: SettingsStore): EnvironmentClient {
  return {
    list: () => store.cloudEnvironment("cloud.environment.list"),
    get: (id) => store.cloudEnvironment("cloud.environment.get", { id }),
    update: (id, patch) => store.cloudEnvironment("cloud.environment.update", { id, patch }),
    derive: (options) => store.cloudEnvironment("cloud.environment.derive", options),
    create: (environment) => store.cloudEnvironment("cloud.environment.create", { environment }),
  };
}

/** The editor's strings from the Settings table, which carries the Cloud page's `environment.` keys. */
const sheetStrings: Strings = {
  get language() {
    return locale();
  },
  t: (key) => t(key),
  format: (key, ...args) => t(key, ...args),
};

type Listing =
  | { kind: "loading" }
  | { kind: "listed"; environments: CloudEnvironment[] }
  | { kind: "unavailable" }
  | { kind: "failed" };

const failureCode = (error: unknown) =>
  typeof error === "object" && error !== null && "code" in error ? String((error as { code: unknown }).code) : "";
const accountsOf = (state: SettingsState) => state.accounts;

/** `title`: the heading over the list; the host names it for where it is mounted. */
/** `focus`: the environment the page opens on (the route's focus, `projects/<environment id>`); none: the Default. */
export function EnvironmentsSetup({ title, focus = null }: { title: string; focus?: string | null }) {
  const store = useStore();
  const accounts = useSettingsSelector(accountsOf);
  const [accountsRead, setAccountsRead] = useState(!!accounts);
  useEffect(() => {
    if (accountsRead) return;
    let live = true;
    void store.refreshAccounts().finally(() => live && setAccountsRead(true));
    return () => {
      live = false;
    };
  }, [store, accountsRead]);
  const access = projectSetupAccess(accounts?.cmux, accountsRead || !!accounts);
  return (
    <div className="project-setup" data-access={access}>
      {access !== "open" && (
        <section>
          <GroupHeader title={title} help={t("settingsPage.cloudEnvironments.intro")} />
          <div className="rows models-rows">
            {access === "checking" ? (
              <output className="row row-help">{t("settingsPage.cloudEnvironments.loading")}</output>
            ) : (
              <SignInPrompt />
            )}
          </div>
        </section>
      )}
      {/* Mounted only once signed in: leaving it (a sign-out) closes the editor, which drops every value typed. */}
      {access === "open" && <Environments title={title} focus={focus} />}
    </div>
  );
}

/** Signed out: the account row's own actions (Sign In, or Open in Browser and Cancel while one runs). */
function SignInPrompt() {
  const store = useStore();
  const cmux = useSettingsSelector(accountsOf)?.cmux;
  return (
    <div className="row" data-environments-unavailable="">
      <div className="row-main">
        <div className="row-label">
          <div className="row-title">{t("settingsPage.cloudEnvironments.unavailable")}</div>
          {cmux?.note && <div className="row-help">{cmux.note}</div>}
        </div>
        <div className="row-control">
          {cmux?.buttons
            .filter((button) => !button.destructive)
            .map((button) => (
              <Button
                key={button.id}
                type="button"
                className="button"
                variant={button.id === "cmux.signIn" ? "solid" : "subtle"}
                disabled={button.disabled || (cmux.busy && button.id === "cmux.signIn")}
                data-account-button={button.id}
                onClick={() => void store.runAccounts({ action: button.id })}
              >
                {button.title}
              </Button>
            ))}
        </div>
      </div>
    </div>
  );
}

function Environments({ title, focus }: { title: string; focus: string | null }) {
  const store = useStore();
  const pickerLabelId = useId();
  const [client] = useState(() => settingsEnvironmentClient(store));
  const [editor] = useState(() => new EnvironmentStore(client));
  const [listing, setListing] = useState<Listing>({ kind: "loading" });
  const [picked, setPicked] = useState<string | null>(focus);
  // A link that names another environment while the page is open (the composer's Open Projects & Setup again).
  const [linked, setLinked] = useState(focus);
  if (focus !== linked) {
    setLinked(focus);
    if (focus) setPicked(focus);
  }
  const [busy, setBusy] = useState(false);
  const [createFailed, setCreateFailed] = useState(false);
  const [addingName, setAddingName] = useState<string | null>(null);
  const [justSaved, setJustSaved] = useState(false);
  // Only the newest read lands: Refresh during the read a save starts must not let the older reply overwrite it.
  const generation = useRef(0);
  const autoSaveTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const refresh = useCallback(async () => {
    const mine = ++generation.current;
    let next: Listing;
    try {
      next = { kind: "listed", environments: orderedEnvironments(await client.list()) };
    } catch (failure) {
      // Cloud is off by policy, or the app refused (signed out elsewhere): one line instead of the list.
      next = failureCode(failure) === "cloud_disabled" ? { kind: "unavailable" } : { kind: "failed" };
    }
    if (mine === generation.current) setListing(next);
  }, [client]);
  useEffect(() => {
    void refresh();
    const reads = generation;
    // Leaving (or signing out) closes the editor: typed secret values are never kept, and a list read still in
    // flight lands nowhere.
    return () => {
      if (autoSaveTimer.current) clearTimeout(autoSaveTimer.current);
      ++reads.current;
      editor.close();
    };
  }, [editor, refresh]);
  const environments = listing.kind === "listed" ? listing.environments : [];
  const shown = selectedEnvironment(environments, picked);
  const shownId = shown?.id;
  const openId = useRef<string | undefined>(undefined);
  const editorState = useSyncExternalStore(editor.subscribe, editor.getSnapshot);
  useEffect(() => {
    if (!shownId || editorState.saving) return;
    if (openId.current === shownId && editorState.open) return;
    openId.current = shownId;
    setJustSaved(false);
    void editor.open({ environmentId: shownId });
  }, [editor, editorState.open, editorState.saving, shownId]);

  const { draft, original } = editorState;
  const patchKeys = draft && original ? Object.keys(environmentPatch(original, draft)) : [];
  const changed = patchKeys.length > 0;
  const renamedPending = patchKeys.includes("name");

  const flushAutoSave = useCallback(
    async (silentInvalid = true) => {
      if (autoSaveTimer.current) {
        clearTimeout(autoSaveTimer.current);
        autoSaveTimer.current = undefined;
      }
      const hadRename = renamedPending;
      const saved = await editor.save({ stayOpen: true, silentInvalid });
      if (saved) {
        setJustSaved(true);
        if (hadRename) void refresh();
      }
    },
    [editor, refresh, renamedPending],
  );

  // Auto-save edits after a short pause while typing so there is no Save / Cancel button clutter.
  useEffect(() => {
    if (!changed || editorState.saving) return;
    setJustSaved(false);
    autoSaveTimer.current = setTimeout(() => {
      autoSaveTimer.current = undefined;
      void flushAutoSave(true);
    }, 500);
    return () => {
      if (autoSaveTimer.current) {
        clearTimeout(autoSaveTimer.current);
        autoSaveTimer.current = undefined;
      }
    };
  }, [changed, draft, editorState.saving, flushAutoSave]);

  const run = async (gesture: () => Promise<void>) => {
    setBusy(true);
    try {
      await gesture();
    } finally {
      setBusy(false);
    }
  };
  const create = (name: string) =>
    run(async () => {
      setCreateFailed(false);
      try {
        // Made once, by this click; then listed and opened like any other.
        const created = await client.create!({ name, setup_script: null });
        setPicked(created.id);
        await refresh();
      } catch {
        setCreateFailed(true);
        throw new Error("create failed");
      }
    });
  const submitNew = async () => {
    const trimmed = (addingName ?? "").trim();
    if (!trimmed) return;
    try {
      await create(trimmed);
      setAddingName(null);
    } catch {
      // The name stays in the field; the row below reports the create failure.
    }
  };
  const refreshLabel = t("settingsPage.cloudEnvironments.refresh");
  const optionLabel = (row: CloudEnvironment) => {
    if (row.scope === "team") {
      const team = row.team_name || t("settingsPage.cloudEnvironments.scopeTeam");
      return `${row.name} · ${team}`;
    }
    return row.name;
  };
  return (
    <section>
      <GroupHeader title={title}>
        {editorState.saving && (
          <output className="project-setup-save-status" data-environments="saving">
            {t(L.envSaving)}
          </output>
        )}
        {!editorState.saving && justSaved && !changed && !editorState.error && (
          <output className="project-setup-save-status" data-environments="saved">
            {t("settingsPage.cloudEnvironments.status.ready")}
          </output>
        )}
        {listing.kind !== "unavailable" && addingName === null && (
          <Button
            type="button"
            variant="ghost"
            className="button"
            data-environments="add"
            disabled={busy}
            onClick={() => setAddingName("")}
          >
            {t("settingsPage.cloudEnvironments.add")}
          </Button>
        )}
        <Button
          icon
          variant="ghost"
          data-environments="refresh"
          disabled={busy}
          onClick={() => void run(refresh)}
          aria-label={refreshLabel}
        >
          <Icon name="reset" />
        </Button>
      </GroupHeader>
      <div className="rows">
        {listing.kind === "loading" && (
          <output className="row row-help">{t("settingsPage.cloudEnvironments.loading")}</output>
        )}
        {listing.kind === "unavailable" && (
          <div className="row" data-environments-unavailable="">
            <span className="row-help">{t("settingsPage.cloudEnvironments.unavailable")}</span>
          </div>
        )}
        {listing.kind === "failed" && (
          <div className="row row-error" data-environments-error="">
            {t("settingsPage.cloudEnvironments.loadFailed")}
          </div>
        )}
        {listing.kind === "listed" && environments.length === 0 && addingName === null && (
          <div className="row" data-environments-empty="">
            <span className="row-help">{t("settingsPage.cloudEnvironments.empty")}</span>
          </div>
        )}
        {addingName !== null && (
          <form
            className="row"
            data-environments-form="new"
            data-cmux-sensitive=""
            onSubmit={(event) => {
              event.preventDefault();
              void submitNew();
            }}
          >
            <div className="row-main">
              <Input
                className="field project-setup-new-name"
                data-environment-field="name"
                aria-label={t("settingsPage.cloudEnvironments.name")}
                placeholder={t("settingsPage.cloudEnvironments.name")}
                maxLength={80}
                value={addingName}
                onChange={(e) => setAddingName(e.target.value)}
              />
              <div className="row-control">
                <Button
                  type="button"
                  className="button"
                  data-environments="cancel"
                  disabled={busy}
                  onClick={() => setAddingName(null)}
                >
                  {t("settingsPage.cancel")}
                </Button>
                <Button
                  type="submit"
                  className="button"
                  variant="solid"
                  data-environments="create"
                  disabled={busy || !addingName.trim()}
                >
                  {t("settingsPage.cloudEnvironments.create")}
                </Button>
              </div>
            </div>
          </form>
        )}
        {createFailed && (
          <div className="row row-error" data-environments-create-error="">
            {t("settingsPage.cloudEnvironments.saveFailed")}
          </div>
        )}
        {listing.kind === "listed" && environments.length > 0 && (
          <div className="row">
            <div className="row-main">
              <div className="row-label">
                <div className="row-title" id={pickerLabelId}>
                  {t("settingsPage.vault.title")}
                </div>
              </div>
              <div className="row-control">
                <Select
                  value={shownId ?? ""}
                  disabled={busy}
                  labelId={pickerLabelId}
                  onChange={(nextId) => {
                    if (nextId === shownId) return;
                    if (changed) void flushAutoSave(true);
                    openId.current = undefined;
                    setPicked(nextId);
                  }}
                >
                  {environments.map((row) => (
                    <option key={row.id} value={row.id}>
                      {optionLabel(row)}
                    </option>
                  ))}
                </Select>
              </div>
            </div>
          </div>
        )}
        {draft && original && (
          <>
            <div className="row" data-project-setup-part="overview">
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title">{t(L.envName)}</div>
                  {original.is_default && <div className="row-help">{t(L.envDefaultLocked)}</div>}
                </div>
                <div className="row-control">
                  <Input
                    className="field"
                    aria-label={t(L.envName)}
                    value={draft.name}
                    readOnly={original.is_default}
                    onBlur={() => {
                      if (changed) void flushAutoSave(false);
                    }}
                    onChange={(event) => editor.edit({ name: event.target.value })}
                  />
                </div>
              </div>
            </div>
            <div className="row" data-project-setup-field="repo">
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title">{t("settingsWindow.tokens.github.repository")}</div>
                  <div className="row-help">{t("settingsPage.cloudEnvironments.repo")}</div>
                </div>
                <div className="row-control">
                  <Input
                    className="field project-setup-mono-field"
                    aria-label={t("settingsWindow.tokens.github.repository")}
                    placeholder="owner/repo"
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    value={draft.repo ?? ""}
                    onBlur={() => {
                      if (changed) void flushAutoSave(false);
                    }}
                    onChange={(event) => {
                      const nextRepo = event.target.value;
                      editor.edit({ repo: nextRepo || null, ...(nextRepo.trim() ? {} : { ref: null }) });
                    }}
                  />
                </div>
              </div>
            </div>
            {(draft.repo?.trim() || draft.ref?.trim()) && (
              <div className="row" data-project-setup-field="ref">
                <div className="row-main">
                  <div className="row-label">
                    <div className="row-title">{t("settingsWindow.tokens.github.branch")}</div>
                  </div>
                  <div className="row-control">
                    <Input
                      className="field project-setup-mono-field"
                      aria-label={t("settingsWindow.tokens.github.branch")}
                      placeholder="main"
                      autoComplete="off"
                      autoCapitalize="off"
                      autoCorrect="off"
                      spellCheck={false}
                      value={draft.ref ?? ""}
                      onBlur={() => {
                        if (changed) void flushAutoSave(false);
                      }}
                      onChange={(event) => editor.edit({ ref: event.target.value || null })}
                    />
                  </div>
                </div>
              </div>
            )}
          </>
        )}
      </div>
      {shown && <EnvironmentEditor key={shown.id} editor={editor} onCommit={() => void flushAutoSave(false)} />}
    </section>
  );
}

/** Flat, container-free setup section directly beneath its Settings heading. */
function Part({ name, title, children }: { name: string; title: string; children: ReactNode }) {
  return (
    <div className="project-setup-section" data-project-setup-part={name}>
      <h3 className="group-title">{title}</h3>
      <div className="project-setup-section-body">{children}</div>
    </div>
  );
}

/** The picked environment's setup fields, auto-saving with zero nested containers. */
function EnvironmentEditor({ editor, onCommit }: { editor: EnvironmentStore; onCommit: () => void }) {
  const state = useSyncExternalStore(editor.subscribe, editor.getSnapshot);
  const { readAgain, readStillTrying, deriveStillTrying } = useEnvironmentReads(editor, state);
  const { draft, original } = state;
  const strings = sheetStrings;
  return (
    <div className="project-setup-editor">
      <form
        // Variable and secret values never go into a web swap's hand-off (swapHandoff.ts).
        data-cmux-sensitive=""
        onBlur={(event) => {
          if (!event.currentTarget.contains(event.relatedTarget as Node | null)) onCommit();
        }}
        onSubmit={(event) => {
          event.preventDefault();
          onCommit();
        }}
      >
        <div className="project-setup-parts">
          {state.loading && !readAgain && <output className="row-help">{t(L.loading)}</output>}
          {readStillTrying && <p className="row-help env-still-trying">{t(L.envStillLoading)}</p>}
          {state.error && !readAgain && (
            <p role="alert" className="row-error">
              {t(environmentErrorKeys[state.error])}
            </p>
          )}
          {draft && original && (
            <>
              <Part name="script" title={t(L.envScript)}>
                <EnvironmentScript
                  state={state}
                  store={editor}
                  strings={strings}
                  deriveStillTrying={deriveStillTrying}
                />
              </Part>
              <Part name="variables" title={t(L.envVariables)}>
                <DirectoryEnvironmentValues
                  key={original.id}
                  draft={draft}
                  store={editor}
                  strings={strings}
                  onCommit={onCommit}
                />
              </Part>
              <Part name="secrets" title={t(L.envSecrets)}>
                <EnvironmentValues draft={draft} store={editor} strings={strings} secrets />
              </Part>
              <Part name="network" title={t(L.envNetwork)}>
                <EnvironmentNetwork draft={draft} store={editor} strings={strings} />
              </Part>
            </>
          )}
        </div>
      </form>
    </div>
  );
}
/** Root (`/`) + nested directory tabs (`apps/web`, `packages/api`, ...) for Environment variables in Settings. */
function DirectoryEnvironmentValues({
  draft,
  store,
  onCommit,
}: {
  draft: EnvironmentDraft;
  store: EnvironmentStore;
  strings: Strings;
  onCommit: () => void;
}) {
  const [directory, setDirectory] = useState<string>(ROOT_DIRECTORY);
  const [addedDirs, setAddedDirs] = useState<string[]>([]);
  const [addingDir, setAddingDir] = useState(false);
  const [dirInput, setDirInput] = useState("");
  const [renamingDir, setRenamingDir] = useState<string | null>(null);
  const [renameInput, setRenameInput] = useState("");
  const [revealAll, setRevealAll] = useState(false);
  const focusRowIdRef = useRef<string | undefined>(undefined);

  const ensureTrailingBlank = (list: VariableDraft[]): VariableDraft[] => {
    const last = list.at(-1);
    if (last && last.name === "" && last.value === "") return list;
    return [...list, { id: rowId(), name: "", value: "" }];
  };

  const [rootRows, setRootRows] = useState<VariableDraft[]>(() => ensureTrailingBlank(draft.variables));
  const [nestedRows, setNestedRows] = useState<VariableDraft[]>([{ id: rowId(), name: "", value: "" }]);

  const directories = useMemo(() => {
    const stored = nestedEnvDirectoriesFromFiles(draft.files);
    return [...new Set<string>([ROOT_DIRECTORY, ...stored, ...addedDirs])];
  }, [draft.files, addedDirs]);

  const activeRows = directory === ROOT_DIRECTORY ? rootRows : nestedRows;

  const selectDirectory = (nextDir: string) => {
    if (nextDir === directory) return;
    setDirectory(nextDir);
    if (nextDir === ROOT_DIRECTORY) {
      setRootRows(ensureTrailingBlank(draft.variables));
    } else {
      const pairs = readDirectoryEnvVars(draft.files, nextDir);
      setNestedRows(
        ensureTrailingBlank(pairs.map((pair): VariableDraft => ({ id: rowId(), name: pair.name, value: pair.value }))),
      );
    }
  };

  const confirmAddDirectory = () => {
    const normalized = normalizeDirectory(dirInput);
    if (normalized === null) return;
    setAddingDir(false);
    setDirInput("");
    if (normalized !== ROOT_DIRECTORY && !directories.includes(normalized)) {
      setAddedDirs((now) => [...now, normalized]);
    }
    selectDirectory(normalized);
  };

  const removeDirectory = (dir: string) => {
    if (dir === ROOT_DIRECTORY) return;
    setAddedDirs((now) => now.filter((item) => item !== dir));
    store.edit({ files: writeDirectoryEnvVars(draft.files, dir, []) });
    if (directory === dir) setDirectory(ROOT_DIRECTORY);
    onCommit();
  };

  const confirmRenameDirectory = () => {
    const oldDir = renamingDir;
    setRenamingDir(null);
    if (!oldDir) return;
    const nextDir = normalizeDirectory(renameInput);
    setRenameInput("");
    if (!nextDir || nextDir === ROOT_DIRECTORY || nextDir === oldDir) return;
    setAddedDirs((now) => [...now.filter((item) => item !== oldDir && item !== nextDir), nextDir]);
    const activePairs =
      directory === oldDir
        ? nestedRows.filter((row) => row.name.trim() !== "").map((row) => ({ name: row.name.trim(), value: row.value }))
        : undefined;
    const nextFiles = renameDirectoryEnvFile(draft.files, oldDir, nextDir, activePairs);
    store.edit({ files: nextFiles });
    if (directory === oldDir) {
      setDirectory(nextDir);
      const nextPairs = readDirectoryEnvVars(nextFiles, nextDir);
      setNestedRows(
        ensureTrailingBlank(
          nextPairs.map((pair): VariableDraft => ({ id: rowId(), name: pair.name, value: pair.value })),
        ),
      );
    }
    onCommit();
  };

  const commitActiveRows = (nextList: VariableDraft[], immediate = false) => {
    const withBlank = ensureTrailingBlank(nextList);
    if (directory === ROOT_DIRECTORY) {
      setRootRows(withBlank);
      const vars = withBlank
        .filter((row) => row.name !== "" || row.value !== "")
        .map((row) => ({ id: row.id ?? rowId(), name: row.name, value: row.value }));
      store.edit({ variables: vars });
    } else {
      setNestedRows(withBlank);
      const pairs = withBlank
        .filter((row) => row.name.trim() !== "")
        .map((row) => ({ name: row.name.trim(), value: row.value }));
      store.edit({ files: writeDirectoryEnvVars(draft.files, directory, pairs) });
    }
    if (immediate) onCommit();
  };

  const updateRow = (id: string | undefined, patch: Partial<Pick<VariableDraft, "name" | "value">>) => {
    commitActiveRows(activeRows.map((row) => (row.id === id ? { ...row, ...patch } : row)));
  };

  const removeRow = (id: string | undefined) => {
    commitActiveRows(
      activeRows.filter((row) => row.id !== id),
      true,
    );
  };

  const addBlankRow = () => {
    const fresh: VariableDraft = { id: rowId(), name: "", value: "" };
    focusRowIdRef.current = fresh.id;
    if (directory === ROOT_DIRECTORY) setRootRows((now) => [...now, fresh]);
    else setNestedRows((now) => [...now, fresh]);
  };

  const pasteInto = (index: number, text: string): boolean => {
    const pairs = parseDotenv(text);
    if (!pairs) return false;
    const merged = mergeDotenv(
      activeRows,
      index,
      pairs,
      (pair): VariableDraft => ({ id: rowId(), name: pair.name, value: pair.value }),
      true,
    ).filter((row) => row.name !== "" || row.value !== "");
    commitActiveRows(merged, true);
    return true;
  };

  const moveToSecrets = (row: VariableDraft) => {
    const remaining = rootRows.filter((item) => item.id !== row.id);
    setRootRows(ensureTrailingBlank(remaining));
    store.edit({
      variables: remaining
        .filter((item) => item.name !== "" || item.value !== "")
        .map((item) => ({ id: item.id ?? rowId(), name: item.name, value: item.value })),
      secrets: [
        ...draft.secrets.filter((item) => item.name !== row.name),
        { id: rowId(), name: row.name, value: row.value },
      ],
    });
    onCommit();
  };

  const firstBlankIndex = activeRows.findIndex((row) => row.name === "" && row.value === "");

  return (
    <div className="project-setup-dir-env" data-project-setup-directory={directory || "/"}>
      <div className="project-setup-dir-bar" role="tablist" aria-label={t(L.envVariables)}>
        {directories.map((dir) => {
          const active = dir === directory;
          const isRoot = dir === ROOT_DIRECTORY;
          const isRenaming = !isRoot && renamingDir === dir;
          return (
            <span key={dir || "/"} className="project-setup-dir-tab-wrap" data-active={active ? "" : undefined}>
              {isRenaming ? (
                <Input
                  className="field project-setup-dir-input"
                  type="text"
                  ref={(node) => {
                    if (node && node.ownerDocument.activeElement !== node) {
                      node.focus();
                      if ("select" in node && typeof node.select === "function") node.select();
                    }
                  }}
                  aria-label={t(L.envVariables)}
                  data-project-setup-dir-rename={dir}
                  value={renameInput}
                  onKeyDown={(event) => {
                    if (event.key === "Escape") {
                      event.preventDefault();
                      setRenamingDir(null);
                      setRenameInput("");
                    } else if (event.key === "Enter") {
                      event.preventDefault();
                      confirmRenameDirectory();
                    }
                  }}
                  onBlur={confirmRenameDirectory}
                  onChange={(event) => setRenameInput(event.target.value)}
                />
              ) : (
                <>
                  <button
                    type="button"
                    role="tab"
                    className="project-setup-dir-tab"
                    aria-selected={active}
                    title={dir || "/"}
                    data-project-setup-dir={dir || "/"}
                    onClick={() => selectDirectory(dir)}
                    onDoubleClick={() => {
                      if (isRoot) return;
                      setAddingDir(false);
                      setRenamingDir(dir);
                      setRenameInput(dir);
                    }}
                  >
                    <Icon name="folder" className="project-setup-dir-icon" />
                    <span>{dir || "/"}</span>
                  </button>
                  {!isRoot && (
                    <button
                      type="button"
                      className="project-setup-dir-close"
                      aria-label={`${t(L.envRemove)} ${dir}`}
                      data-project-setup-dir-remove={dir}
                      onClick={() => removeDirectory(dir)}
                    >
                      <Icon name="xmark" />
                    </button>
                  )}
                </>
              )}
            </span>
          );
        })}
        {addingDir ? (
          <Input
            className="field project-setup-dir-input"
            type="text"
            ref={(node) => {
              if (node && node.ownerDocument.activeElement !== node) node.focus();
            }}
            placeholder="apps/web"
            aria-label="apps/web"
            data-project-setup-dir-input=""
            value={dirInput}
            onKeyDown={(event) => {
              if (event.key === "Escape") {
                event.preventDefault();
                setAddingDir(false);
                setDirInput("");
              } else if (event.key === "Enter") {
                event.preventDefault();
                confirmAddDirectory();
              }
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
            className="project-setup-dir-add"
            aria-label={t(L.envAdd)}
            data-project-setup-dir-add=""
            onClick={() => setAddingDir(true)}
          >
            <Icon name="plus" />
            {directories.length === 1 && <span>{t(L.envAdd)}</span>}
          </button>
        )}
      </div>

      <div className="project-setup-kv" data-project-setup-nested-rows={directory !== ROOT_DIRECTORY ? "" : undefined}>
        <div className="project-setup-kv-head">
          <span>{t(L.envKey)}</span>
          <span>{t(L.envValue)}</span>
          <Button
            type="button"
            variant="ghost"
            size="sm"
            icon
            className="project-setup-kv-eye"
            aria-label={t(revealAll ? "settingsWindow.menus.hide" : "settingsWindow.menus.show")}
            title={t(revealAll ? "settingsWindow.menus.hide" : "settingsWindow.menus.show")}
            aria-pressed={revealAll}
            data-project-setup-toggle-values=""
            onClick={() => setRevealAll((now) => !now)}
          >
            <Icon name={revealAll ? "eye.slash" : "eye"} />
          </Button>
        </div>
        <div className="project-setup-kv-rows">
          {activeRows.map((row, index) => {
            const isBlank = row.name === "" && row.value === "";
            const isFirstBlank = isBlank && index === firstBlankIndex;
            const isLastRow = index === activeRows.length - 1;
            const looksSecret = directory === ROOT_DIRECTORY && KEY_SHAPED.test(row.name.trim());
            const keyAttr = isFirstBlank ? "blank" : isBlank ? `blank-${index}` : row.name;
            return (
              <div
                className="project-setup-kv-item"
                key={row.id ?? index}
                data-project-setup-blank={isBlank ? "" : undefined}
              >
                <div className="project-setup-kv-row">
                  <input
                    type="text"
                    className="project-setup-kv-input project-setup-kv-input-key"
                    ref={
                      focusRowIdRef.current === row.id
                        ? (node) => {
                            if (!node) return;
                            focusRowIdRef.current = undefined;
                            node.focus();
                          }
                        : undefined
                    }
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    placeholder={t(L.envKey)}
                    aria-label={t(L.envKey)}
                    data-project-setup-nested-key={directory !== ROOT_DIRECTORY ? keyAttr : undefined}
                    data-project-setup-key={keyAttr}
                    value={row.name}
                    onPaste={(event) => {
                      if (pasteInto(index, event.clipboardData.getData("text/plain"))) event.preventDefault();
                    }}
                    onKeyDown={(event) => {
                      if (event.key === "Enter") {
                        event.preventDefault();
                        onCommit();
                      }
                    }}
                    onChange={(event) => updateRow(row.id, { name: event.target.value })}
                  />
                  <input
                    type={revealAll ? "text" : "password"}
                    className="project-setup-kv-input project-setup-kv-input-value"
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    placeholder={t(L.envValue)}
                    aria-label={t(L.envValue)}
                    data-project-setup-nested-value={directory !== ROOT_DIRECTORY ? keyAttr : undefined}
                    data-project-setup-value={keyAttr}
                    value={row.value}
                    onPaste={(event) => {
                      const text = event.clipboardData.getData("text/plain");
                      if ((DOTENV_LINE_BREAK.test(text.trim()) || (isBlank && !row.name)) && pasteInto(index, text)) {
                        event.preventDefault();
                      }
                    }}
                    onKeyDown={(event) => {
                      if (event.key === "Enter") {
                        event.preventDefault();
                        onCommit();
                      }
                    }}
                    onChange={(event) => updateRow(row.id, { value: event.target.value })}
                  />
                  {!isBlank ? (
                    <Button
                      type="button"
                      variant="ghost"
                      size="sm"
                      icon
                      className="project-setup-kv-action"
                      aria-label={`${t(L.envRemove)} ${row.name || t(L.envKey)}`}
                      onClick={() => removeRow(row.id)}
                    >
                      <Icon name="xmark" />
                    </Button>
                  ) : isLastRow ? (
                    <Button
                      type="button"
                      variant="ghost"
                      size="sm"
                      icon
                      className="project-setup-kv-action project-setup-kv-add"
                      aria-label={t(L.envAdd)}
                      title={t(L.envAdd)}
                      data-project-setup-add-row=""
                      onClick={addBlankRow}
                    >
                      <Icon name="plus" />
                    </Button>
                  ) : (
                    <span className="project-setup-kv-spacer" aria-hidden="true" />
                  )}
                </div>
                {looksSecret && (
                  <small className="project-setup-kv-secret-tip">
                    {t(L.envLooksSecret)}{" "}
                    <button type="button" className="env-link" onClick={() => moveToSecrets(row)}>
                      {t(L.envMoveToSecrets)}
                    </button>
                  </small>
                )}
              </div>
            );
          })}
        </div>
      </div>
    </div>
  );
}
