// Where a person sets up how their Cloud machines start: a compact list of their projects (local folders
// from `worktree.list` and configured Cloud environments, plus `No folder` for the account's Default and an
// Add project / repository picker), drilling into each project's dedicated setup subpage: environment variables
// (root `/` + nested directory `.env` tabs; ⌘V a `.env` fills rows at once), setup script, network access
// toggles, and host-routed network secrets. Drawn with Settings' native single-card hairline chrome (never
// containers inside containers).
//
// Signed out, it draws only the sign-in prompt and asks for nothing: variables and secrets belong to an account,
// so none is read or written before the app knows whose they are (projectSetup.ts).
//
// Every request goes through `cmux.settings.cloud_environment` to the platform's `/v1/cloud-environments`.
import { useCallback, useEffect, useId, useMemo, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import {
  nestedEnvDirectoriesFromFiles,
  normalizeDirectory,
  readDirectoryEnvVars,
  renameDirectoryEnvFile,
  ROOT_DIRECTORY,
  writeDirectoryEnvVars,
} from "../../cloud/environmentDirectories";
import { EnvironmentValues } from "../../cloud/EnvironmentFields";
import {
  environmentPatch,
  rowId,
  type CloudEnvironment,
  type EnvironmentClient,
  type EnvironmentDraft,
  type VariableDraft,
} from "../../cloud/environmentModel";
import { DOTENV_LINE_BREAK, KEY_SHAPED, mergeDotenv, parseDotenv } from "../../shared/dotenv";
import { motionMode } from "../../../ui/motion/motionMode";
import { EnvironmentStore, type EnvironmentState } from "../../cloud/environmentStore";
import { environmentErrorKeys, useEnvironmentReads } from "../../cloud/environmentView";
import { L } from "../../cloud/strings";
import type { Strings } from "../../shared/i18n";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator } from "../../../ui/Menu";
import { useSettingsSelector, useStore } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { Icon } from "../icons";
import type { SettingsState, SettingsStore, WorktreeProject } from "../store";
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

type ProjectPart = "variables" | "script" | "secrets" | "network";
const PROJECT_PARTS = new Set<ProjectPart>(["variables", "script", "secrets", "network"]);
const REPO_PATTERN = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;

function parseProjectFocus(focus: string | null): {
  openSubpage: boolean;
  envId: string | null;
  section: ProjectPart | null;
} {
  if (!focus || focus.includes(".") || focus === "cloudEnvironments") {
    return { openSubpage: false, envId: null, section: null };
  }
  if (PROJECT_PARTS.has(focus as ProjectPart)) {
    return { openSubpage: true, envId: null, section: focus as ProjectPart };
  }
  const dash = focus.lastIndexOf("-");
  if (dash > 0) {
    const suffix = focus.slice(dash + 1) as ProjectPart;
    if (PROJECT_PARTS.has(suffix)) return { openSubpage: true, envId: focus.slice(0, dash), section: suffix };
  }
  return { openSubpage: true, envId: focus, section: null };
}

function shortFolderPath(folderPath: string): string {
  return folderPath.replace(/^\/Users\/[^/]+(?=\/|$)/, "~").replace(/^\/home\/[^/]+(?=\/|$)/, "~");
}

function parentFolderPath(folderPath: string): string {
  const shortened = shortFolderPath(folderPath).replace(/\/+$/, "");
  const slash = shortened.lastIndexOf("/");
  if (slash <= 0) return shortened;
  return shortened.slice(0, slash);
}

function isWorktreeSubpath(folderPath: string): boolean {
  return /\/(?:\.cmux\/)?worktrees\//i.test(folderPath);
}

/** Collapses worktree checkouts to one clean primary project entry per name (matching the composer folder picker). */
function dedupeProjects(projects: readonly WorktreeProject[]): WorktreeProject[] {
  const byName = new Map<string, WorktreeProject>();
  for (const project of projects) {
    const key = project.name.trim().toLowerCase();
    if (!key) continue;
    const existing = byName.get(key);
    if (!existing) {
      byName.set(key, project);
      continue;
    }
    const existingIsWt = isWorktreeSubpath(existing.path);
    const nextIsWt = isWorktreeSubpath(project.path);
    if ((existingIsWt && !nextIsWt) || (existingIsWt === nextIsWt && project.path.length < existing.path.length)) {
      byName.set(key, project);
    }
  }
  return [...byName.values()];
}

function findMatchingEnvironment(
  project: WorktreeProject,
  environments: readonly CloudEnvironment[],
): CloudEnvironment | undefined {
  const name = project.name.trim().toLowerCase();
  if (!name) return undefined;
  return environments.find((env) => {
    if (env.is_default) return false;
    if (env.name.trim().toLowerCase() === name) return true;
    const repoLeaf = env.repo?.split("/").at(-1)?.trim().toLowerCase();
    return repoLeaf === name;
  });
}

function findMatchingProject(
  env: CloudEnvironment,
  projects: readonly WorktreeProject[],
): WorktreeProject | undefined {
  if (env.is_default) return undefined;
  const envName = env.name.trim().toLowerCase();
  const repoLeaf = env.repo?.split("/").at(-1)?.trim().toLowerCase();
  return projects.find((project) => {
    const pName = project.name.trim().toLowerCase();
    return pName === envName || (repoLeaf !== undefined && pName === repoLeaf);
  });
}

function compactEnvironmentMeta(row: CloudEnvironment): string {
  const parts: string[] = [];
  const varCount = row.env_vars.length;
  const nestedCount = nestedEnvDirectoriesFromFiles(row.files).length;
  if (varCount > 0) parts.push(`${varCount} ${varCount === 1 ? "var" : "vars"}`);
  if (nestedCount > 0) parts.push(`${nestedCount} .env`);
  if (row.network.mode === "limited") parts.push(t(L.envLimited));
  return parts.join(" · ");
}

/** `title`: the heading over the list; the host names it for where it is mounted. */
/** `focus`: the environment (and optional section) the page opens on (`projects/<envId>-<part>`). */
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

type AddMode = "repo" | "project" | null;

function Environments({ title, focus }: { title: string; focus: string | null }) {
  const store = useStore();
  const accounts = useSettingsSelector(accountsOf);
  const github = accounts?.github;
  const [client] = useState(() => settingsEnvironmentClient(store));
  const [editor] = useState(() => new EnvironmentStore(client));
  const [listing, setListing] = useState<Listing>({ kind: "loading" });
  const [projects, setProjects] = useState<WorktreeProject[]>([]);
  const [query, setQuery] = useState("");
  const initialFocus = parseProjectFocus(focus);
  const [subpageOpen, setSubpageOpen] = useState<boolean>(initialFocus.openSubpage);
  const [picked, setPicked] = useState<string | null>(initialFocus.envId);
  const [targetSection, setTargetSection] = useState<ProjectPart | null>(initialFocus.section);
  // A link that names another environment or section (or clears focus back to the list) while the page is open.
  const [linked, setLinked] = useState(focus);
  if (focus !== linked) {
    setLinked(focus);
    const parsed = parseProjectFocus(focus);
    setSubpageOpen(parsed.openSubpage);
    setPicked(parsed.envId);
    setTargetSection(parsed.section);
  }
  const [busy, setBusy] = useState(false);
  const [createFailed, setCreateFailed] = useState(false);
  const [addMode, setAddMode] = useState<AddMode>(null);
  const [addingName, setAddingName] = useState("");
  const [justSaved, setJustSaved] = useState(false);
  // Only the newest read lands: Refresh during the read a save starts must not let the older reply overwrite it.
  const generation = useRef(0);
  const refresh = useCallback(async () => {
    const mine = ++generation.current;
    const projectsPromise = store.worktreeProjects().catch(() => ({ projects: [], error: null, unavailable: true }));
    let next: Listing;
    try {
      next = { kind: "listed", environments: orderedEnvironments(await client.list()) };
    } catch (failure) {
      // Cloud is off by policy, or the app refused (signed out elsewhere): one line instead of the list.
      next = failureCode(failure) === "cloud_disabled" ? { kind: "unavailable" } : { kind: "failed" };
    }
    const worktreeResult = await projectsPromise;
    if (mine === generation.current) {
      setListing(next);
      setProjects(dedupeProjects(worktreeResult.projects));
    }
  }, [client, store]);
  useEffect(() => {
    void refresh();
    const reads = generation;
    // Leaving (or signing out) closes the editor: typed secret values are never kept, and a list read still in
    // flight lands nowhere.
    return () => {
      ++reads.current;
      editor.close();
    };
  }, [editor, refresh]);
  const environments = listing.kind === "listed" ? listing.environments : [];
  const shown = subpageOpen ? selectedEnvironment(environments, picked) : undefined;
  const shownId = shown?.id;
  const openId = useRef<string | undefined>(undefined);
  const editorState = useSyncExternalStore(editor.subscribe, editor.getSnapshot);
  useEffect(() => {
    if (!subpageOpen) {
      if (openId.current !== undefined || editorState.open) {
        openId.current = undefined;
        editor.close();
      }
      return;
    }
    if (!shownId || editorState.saving) return;
    if (openId.current === shownId && editorState.open) return;
    openId.current = shownId;
    setJustSaved(false);
    void editor.open({ environmentId: shownId });
  }, [editor, editorState.open, editorState.saving, shownId, subpageOpen]);

  const { draft, original } = editorState;
  const patchKeys = draft && original ? Object.keys(environmentPatch(original, draft)) : [];
  const changed = patchKeys.length > 0;

  // Scroll to a targeted section (e.g. Cloud options > Environment variables / Setup script / Network secrets) once loaded.
  const sectionRootRef = useRef<HTMLElement>(null);
  useEffect(() => {
    if (!subpageOpen || !targetSection || !draft || !original) return;
    const node = sectionRootRef.current?.querySelector<HTMLElement>(`[data-project-setup-part="${targetSection}"]`);
    if (node) {
      node.scrollIntoView?.({
        behavior: motionMode(node.ownerDocument, node) === "full" ? "smooth" : "auto",
        block: "start",
      });
      setTargetSection(null);
    }
  }, [draft, original, subpageOpen, targetSection]);

  // Save directly inside the user's gesture (blur, Enter, paste, button click, toggle). Never on a background timer:
  // `cmux.settings.cloud_environment` writes require an active user gesture (`cmux.settings.user_only`).
  const commitSave = useCallback(
    async ({ silentInvalid = false, silentGesture = false } = {}) => {
      const saved = await editor.save({ stayOpen: true, silentInvalid, silentGesture });
      if (saved) setJustSaved(true);
    },
    [editor],
  );

  const run = async (gesture: () => Promise<void>) => {
    setBusy(true);
    try {
      await gesture();
    } finally {
      setBusy(false);
    }
  };
  const create = (rawInput: string) =>
    run(async () => {
      setCreateFailed(false);
      const trimmed = rawInput.trim().replace(/\/+$/, "");
      const isRepo = REPO_PATTERN.test(trimmed);
      const isPath = trimmed.startsWith("/") || trimmed.startsWith("~/");
      const envName = isRepo || isPath ? (trimmed.split("/").at(-1) ?? trimmed) : trimmed;
      try {
        // Made once, by this click; then listed and opened in its subpage like any other.
        const created = await client.create!({ name: envName, setup_script: null });
        if (isRepo) {
          await client.update(created.id, { repo: trimmed }).catch(() => undefined);
        }
        openId.current = undefined;
        setPicked(created.id);
        setSubpageOpen(true);
        await refresh();
      } catch {
        setCreateFailed(true);
        throw new Error("create failed");
      }
    });
  const submitNew = async () => {
    const trimmed = addingName.trim();
    if (!trimmed) return;
    try {
      await create(trimmed);
      setAddMode(null);
      setAddingName("");
    } catch {
      // The name stays in the field; the row below reports the create failure.
    }
  };
  const openEnvironmentSubpage = (id: string) => {
    openId.current = undefined;
    setTargetSection(null);
    setPicked(id);
    setSubpageOpen(true);
  };
  const goBackToList = () => {
    if (changed) void commitSave({ silentInvalid: true, silentGesture: true });
    openId.current = undefined;
    setTargetSection(null);
    setSubpageOpen(false);
    setPicked(null);
    void refresh();
  };

  const refreshLabel = t("settingsPage.cloudEnvironments.refresh");
  const normalizedQuery = query.trim().toLowerCase();

  // Unified project rows (deduplicated local folders paired with their Cloud environment if one exists).
  const pairedEnvIds = new Set<string>();
  const projectRows = projects.map((project) => {
    const matched = findMatchingEnvironment(project, environments);
    if (matched) pairedEnvIds.add(matched.id);
    return { project, env: matched };
  });
  const unconfiguredProjects = projectRows.filter((item) => !item.env).map((item) => item.project);
  const defaultEnvironments = environments.filter((row) => row.is_default);
  const extraEnvironments = environments.filter((row) => !row.is_default && !pairedEnvIds.has(row.id));

  const filteredProjectRows = normalizedQuery
    ? projectRows.filter(
        ({ project, env }) =>
          project.name.toLowerCase().includes(normalizedQuery) ||
          project.path.toLowerCase().includes(normalizedQuery) ||
          (env?.repo?.toLowerCase().includes(normalizedQuery) ?? false),
      )
    : projectRows;
  const filteredExtraEnvironments = normalizedQuery
    ? extraEnvironments.filter(
        (row) =>
          row.name.toLowerCase().includes(normalizedQuery) ||
          (row.repo?.toLowerCase().includes(normalizedQuery) ?? false) ||
          (row.team_name?.toLowerCase().includes(normalizedQuery) ?? false),
      )
    : extraEnvironments;
  const filteredDefaultEnvironments = normalizedQuery
    ? defaultEnvironments.filter(
        (row) =>
          "no folder".includes(normalizedQuery) ||
          row.name.toLowerCase().includes(normalizedQuery) ||
          (row.team_name?.toLowerCase().includes(normalizedQuery) ?? false),
      )
    : defaultEnvironments;

  const canQuickCreate =
    listing.kind === "listed" &&
    normalizedQuery.length > 0 &&
    !environments.some(
      (row) =>
        row.name.trim().toLowerCase() === normalizedQuery || (row.repo?.trim().toLowerCase() ?? "") === normalizedQuery,
    ) &&
    !projects.some((project) => project.name.trim().toLowerCase() === normalizedQuery);

  const needsGitHubApp = Boolean(github && !github.signIn && github.connections.length === 0 && github.canConnect);

  // Subpage view: Capy-style clean project hero header + 4 single-container config sections.
  if (subpageOpen && listing.kind === "listed" && shown) {
    const teamLabel = shown.scope === "team" ? shown.team_name || t("settingsPage.cloudEnvironments.scopeTeam") : null;
    const matchedProject = findMatchingProject(shown, projects);
    const displayTitle = shown.is_default ? "No folder" : shown.name;
    const subtitle = matchedProject
      ? shortFolderPath(matchedProject.path)
      : shown.repo
        ? shown.repo
        : shown.is_default
          ? t("settingsPage.cloudEnvironments.intro")
          : null;
    return (
      <section ref={sectionRootRef} data-environments-view="detail" data-environment-active={shown.id}>
        <div className="project-setup-subpage-bar">
          <Button
            type="button"
            variant="ghost"
            className="button project-setup-back"
            data-environments="back"
            onClick={goBackToList}
          >
            <Icon name="chevron.backward" />
            <span>{t("settings.category.projects")}</span>
          </Button>
          <div className="group-actions">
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
            {changed && !editorState.saving && (
              <Button
                type="button"
                variant="solid"
                className="button"
                data-environments="save"
                onClick={() => void commitSave({ silentInvalid: false, silentGesture: false })}
              >
                {t(L.envSave)}
              </Button>
            )}
            <Button
              icon
              variant="ghost"
              data-environments="refresh"
              disabled={busy}
              onClick={() => {
                openId.current = undefined;
                void run(refresh);
              }}
              aria-label={refreshLabel}
            >
              <Icon name="reset" />
            </Button>
          </div>
        </div>
        <div className="project-setup-hero" data-project-setup-part="overview">
          <span className="project-setup-hero-icon" aria-hidden="true">
            <Icon name={shown.is_default ? "cloud" : shown.repo ? "link" : "folder"} />
          </span>
          <div className="project-setup-hero-text">
            <div className="project-setup-hero-title-row">
              <h2 className="project-setup-hero-title">{displayTitle}</h2>
              {teamLabel && <span className="badge">{teamLabel}</span>}
            </div>
            {subtitle && (
              <p className={matchedProject || shown.repo ? "row-help font-mono" : "row-help"}>{subtitle}</p>
            )}
          </div>
        </div>
        <EnvironmentEditor
          key={shown.id}
          editor={editor}
          onCommit={() => void commitSave({ silentInvalid: false, silentGesture: false })}
          onBlurCommit={() => void commitSave({ silentInvalid: true, silentGesture: true })}
        />
      </section>
    );
  }

  // List view: compact single-line project picker matching the composer's folder picker (+ Add project menu & No folder).
  const totalCount = projectRows.length + extraEnvironments.length + defaultEnvironments.length;
  return (
    <section ref={sectionRootRef} data-environments-view="list">
      <GroupHeader title={title} help={t("settingsPage.cloudEnvironments.intro")}>
        {listing.kind !== "unavailable" && (
          <Menu>
            <MenuButton
              className="button project-setup-add-menu-btn"
              data-menu="environments-add"
              disabled={busy}
              label={t("settingsPage.cloudEnvironments.add")}
            >
              <span>{t("settingsPage.cloudEnvironments.add")}</span>
              <Icon name="chevron.popup" className="project-setup-add-caret" />
            </MenuButton>
            <MenuPopup align="end" className="project-setup-add-menu">
              {unconfiguredProjects.slice(0, 8).map((project) => (
                <MenuItem
                  key={project.path}
                  data-value={`add-folder:${project.path}`}
                  onSelect={() => void create(project.name).catch(() => undefined)}
                >
                  <span className="project-setup-menu-row">
                    <Icon name="folder" className="project-setup-menu-icon" />
                    <span className="project-setup-menu-name">{project.name}</span>
                    <span className="project-setup-menu-detail font-mono">{parentFolderPath(project.path)}</span>
                  </span>
                </MenuItem>
              ))}
              {unconfiguredProjects.length > 0 && <MenuSeparator />}
              <MenuItem
                data-value="add-github-repo"
                onSelect={() => {
                  setAddMode("repo");
                  setAddingName("");
                }}
              >
                <span className="project-setup-menu-row">
                  <Icon name="link" className="project-setup-menu-icon" />
                  <span className="project-setup-menu-name">{t("settingsPage.cloudEnvironments.repo")}…</span>
                </span>
              </MenuItem>
              {needsGitHubApp && github && (
                <MenuItem
                  data-value="connect-github-app"
                  onSelect={() => void store.runAccounts({ action: "githubConnect" })}
                >
                  <span className="project-setup-menu-row">
                    <Icon name="arrow.up.right" className="project-setup-menu-icon" />
                    <span className="project-setup-menu-name">{github.connect} (GitHub App)</span>
                  </span>
                </MenuItem>
              )}
              <MenuItem
                data-value="add-custom-project"
                onSelect={() => {
                  setAddMode("project");
                  setAddingName("");
                }}
              >
                <span className="project-setup-menu-row">
                  <Icon name="plus" className="project-setup-menu-icon" />
                  <span className="project-setup-menu-name">Add project or folder…</span>
                </span>
              </MenuItem>
            </MenuPopup>
          </Menu>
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
      {listing.kind === "listed" && (totalCount > 2 || query.length > 0) && (
        <div className="search project-setup-search">
          <Icon name="search" />
          <Input
            type="search"
            className="field search-input"
            data-environments="search"
            aria-label={t("settingsPage.search")}
            placeholder="Search folders, repositories, or environments…"
            value={query}
            onChange={(event) => setQuery(event.target.value)}
          />
        </div>
      )}
      <div className="rows project-setup-list-card">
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
        {listing.kind === "listed" &&
          environments.length === 0 &&
          projectRows.length === 0 &&
          addMode === null && (
            <div className="row" data-environments-empty="">
              <span className="row-help">{t("settingsPage.cloudEnvironments.empty")}</span>
            </div>
          )}
        {addMode !== null && (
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
                aria-label={
                  addMode === "repo"
                    ? t("settingsPage.cloudEnvironments.repo")
                    : t("settingsPage.cloudEnvironments.name")
                }
                placeholder={
                  addMode === "repo"
                    ? t("settingsWindow.tokens.github.repositoryPlaceholder")
                    : `${t("settingsPage.cloudEnvironments.name")} or ${t("settingsWindow.tokens.github.repositoryPlaceholder")}`
                }
                maxLength={120}
                value={addingName}
                onChange={(e) => setAddingName(e.target.value)}
              />
              <div className="row-control">
                <Button
                  type="button"
                  className="button"
                  data-environments="cancel"
                  disabled={busy}
                  onClick={() => {
                    setAddMode(null);
                    setAddingName("");
                  }}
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
        {listing.kind === "listed" &&
          filteredProjectRows.map(({ project, env }) => {
            const meta = env ? compactEnvironmentMeta(env) : "";
            const teamLabel =
              env?.scope === "team" ? env.team_name || t("settingsPage.cloudEnvironments.scopeTeam") : null;
            return (
              <button
                key={project.path}
                type="button"
                className="row project-setup-list-row"
                data-environment-row={env?.id}
                data-project-folder-row={env ? undefined : project.path}
                disabled={busy}
                onClick={() => {
                  if (env) openEnvironmentSubpage(env.id);
                  else void create(project.name).catch(() => undefined);
                }}
              >
                <Icon name="folder" className="project-setup-list-icon" />
                <span className="project-setup-list-main">
                  <span className="project-setup-list-name">{project.name}</span>
                  <span className="project-setup-list-dot" aria-hidden="true">
                    ·
                  </span>
                  <span className="project-setup-list-detail font-mono">{parentFolderPath(project.path)}</span>
                  {teamLabel && <span className="badge">{teamLabel}</span>}
                </span>
                {meta && <span className="project-setup-list-meta">{meta}</span>}
                <Icon name="chevron.forward" className="project-setup-list-chevron" />
              </button>
            );
          })}
        {listing.kind === "listed" &&
          filteredExtraEnvironments.map((row) => {
            const meta = compactEnvironmentMeta(row);
            const teamLabel =
              row.scope === "team" ? row.team_name || t("settingsPage.cloudEnvironments.scopeTeam") : null;
            return (
              <button
                key={row.id}
                type="button"
                className="row project-setup-list-row"
                data-environment-row={row.id}
                disabled={busy}
                onClick={() => openEnvironmentSubpage(row.id)}
              >
                <Icon name={row.repo ? "link" : "folder"} className="project-setup-list-icon" />
                <span className="project-setup-list-main">
                  <span className="project-setup-list-name">{row.name}</span>
                  {row.repo && (
                    <>
                      <span className="project-setup-list-dot" aria-hidden="true">
                        ·
                      </span>
                      <span className="project-setup-list-detail font-mono">{row.repo}</span>
                    </>
                  )}
                  {teamLabel && <span className="badge">{teamLabel}</span>}
                </span>
                {meta && <span className="project-setup-list-meta">{meta}</span>}
                <Icon name="chevron.forward" className="project-setup-list-chevron" />
              </button>
            );
          })}
        {canQuickCreate && (
          <button
            type="button"
            className="row project-setup-list-row"
            data-environments="quick-create"
            disabled={busy}
            onClick={() => {
              const value = query.trim();
              setQuery("");
              void create(value).catch(() => undefined);
            }}
          >
            <Icon name="plus" className="project-setup-list-icon" />
            <span className="project-setup-list-main">
              <span className="project-setup-list-name">
                {t("settingsPage.cloudEnvironments.create")} “{query.trim()}”
              </span>
            </span>
            <Icon name="chevron.forward" className="project-setup-list-chevron" />
          </button>
        )}
        {listing.kind === "listed" && (
          <>
            {addMode === null && (
              <button
                type="button"
                className="row project-setup-list-row project-setup-list-action"
                data-environments="add-project-row"
                disabled={busy}
                onClick={() => {
                  setAddMode("project");
                  setAddingName("");
                }}
              >
                <Icon name="plus" className="project-setup-list-icon" />
                <span className="project-setup-list-main">
                  <span className="project-setup-list-name">Add project…</span>
                </span>
              </button>
            )}
            {filteredDefaultEnvironments.map((row) => {
              const meta = compactEnvironmentMeta(row);
              const teamLabel =
                row.scope === "team" ? row.team_name || t("settingsPage.cloudEnvironments.scopeTeam") : null;
              return (
                <button
                  key={row.id}
                  type="button"
                  className="row project-setup-list-row"
                  data-environment-row={row.id}
                  data-environment-no-folder=""
                  disabled={busy}
                  onClick={() => openEnvironmentSubpage(row.id)}
                >
                  <Icon name="folder" className="project-setup-list-icon" />
                  <span className="project-setup-list-main">
                    <span className="project-setup-list-name">No folder</span>
                    <span className="project-setup-list-dot" aria-hidden="true">
                      ·
                    </span>
                    <span className="project-setup-list-detail">{t("settingsPage.cloudEnvironments.default")}</span>
                    {teamLabel && <span className="badge">{teamLabel}</span>}
                  </span>
                  {meta && <span className="project-setup-list-meta">{meta}</span>}
                  <Icon name="chevron.forward" className="project-setup-list-chevron" />
                </button>
              );
            })}
          </>
        )}
      </div>
    </section>
  );
}

/** Standard Settings card section (`GroupHeader` with descriptor + single hairline `.rows` card). */
function SettingsCardPart({
  name,
  title,
  help,
  actions,
  cardClassName,
  children,
}: {
  name: string;
  title: string;
  help?: string;
  actions?: ReactNode;
  cardClassName?: string;
  children: ReactNode;
}) {
  return (
    <div className="group project-setup-section" data-project-setup-part={name}>
      <GroupHeader title={title} help={help}>
        {actions}
      </GroupHeader>
      <div className={cardClassName ? `rows ${cardClassName}` : "rows"}>{children}</div>
    </div>
  );
}

/** The picked project's setup cards, rendered with Settings' native `.group` / `.rows` / `.row` chrome. */
function EnvironmentEditor({
  editor,
  onCommit,
  onBlurCommit,
}: {
  editor: EnvironmentStore;
  onCommit: () => void;
  onBlurCommit: () => void;
}) {
  const state = useSyncExternalStore(editor.subscribe, editor.getSnapshot);
  const { readAgain, readStillTrying, deriveStillTrying } = useEnvironmentReads(editor, state);
  const { draft, original } = state;
  const strings = sheetStrings;
  const [revealVars, setRevealVars] = useState(false);
  return (
    <div className="project-setup-editor">
      <form
        // Variable and secret values never go into a web swap's hand-off (swapHandoff.ts).
        data-cmux-sensitive=""
        onBlur={(event) => {
          if (!event.currentTarget.contains(event.relatedTarget as Node | null)) onBlurCommit();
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
              <SettingsCardPart
                name="variables"
                title={t(L.envVariables)}
                help={t(L.envPasteHint)}
                cardClassName="project-setup-kv-card"
                actions={
                  <Button
                    type="button"
                    variant="ghost"
                    size="sm"
                    icon
                    className="project-setup-kv-eye"
                    aria-label={t(revealVars ? "settingsWindow.menus.hide" : "settingsWindow.menus.show")}
                    title={t(revealVars ? "settingsWindow.menus.hide" : "settingsWindow.menus.show")}
                    aria-pressed={revealVars}
                    data-project-setup-toggle-values=""
                    onClick={() => setRevealVars((now) => !now)}
                  >
                    <Icon name={revealVars ? "eye.slash" : "eye"} />
                  </Button>
                }
              >
                <DirectoryEnvironmentValues
                  key={original.id}
                  draft={draft}
                  store={editor}
                  revealAll={revealVars}
                  onCommit={onCommit}
                />
              </SettingsCardPart>
              <ProjectSetupScriptCard state={state} store={editor} deriveStillTrying={deriveStillTrying} />
              <ProjectNetworkCard draft={draft} store={editor} onCommit={onCommit} />
              <SettingsCardPart name="secrets" title={t(L.envSecrets)} help={t(L.envSecretHostsNote)}>
                <div className="row project-setup-secrets-row">
                  <EnvironmentValues draft={draft} store={editor} strings={strings} secrets />
                </div>
              </SettingsCardPart>
            </>
          )}
        </div>
      </form>
    </div>
  );
}

/** Flush single-container Settings card for the project's setup script (zero containers inside containers). */
function ProjectSetupScriptCard({
  state,
  store,
  deriveStillTrying,
}: {
  state: EnvironmentState;
  store: EnvironmentStore;
  deriveStillTrying: boolean;
}) {
  const script = state.draft?.script ?? state.derivedScript ?? "";
  const [copied, setCopied] = useState(false);
  const fileInputRef = useRef<HTMLInputElement>(null);
  return (
    <SettingsCardPart
      name="script"
      title={t(L.envScript)}
      help={t(L.envScriptNote)}
      cardClassName="project-setup-script-card"
      actions={
        <>
          {state.derivedScript !== undefined && state.draft?.script !== null && (
            <Button type="button" variant="ghost" className="button" onClick={() => store.edit({ script: null })}>
              {t(L.envScriptReset)}
            </Button>
          )}
          <Button type="button" variant="ghost" className="button" onClick={() => fileInputRef.current?.click()}>
            {t(L.envChooseFile)}
          </Button>
          <input
            ref={fileInputRef}
            type="file"
            hidden
            aria-label={t(L.envChooseFile)}
            onChange={(event) => {
              const file = event.target.files?.[0];
              if (file) void store.importScript(file);
              event.target.value = "";
            }}
          />
          <Button
            type="button"
            variant="ghost"
            className="button"
            onClick={() => {
              if (!navigator.clipboard) return store.error("copy");
              void navigator.clipboard.writeText(script).then(
                () => setCopied(true),
                () => store.error("copy"),
              );
            }}
          >
            {t(copied ? L.envCopied : L.envCopy)}
          </Button>
        </>
      }
    >
      <div className="env-code project-setup-script-flush">
        <textarea
          className="font-mono project-setup-script-textarea"
          aria-label={t(L.envScript)}
          rows={5}
          spellCheck={false}
          autoCapitalize="off"
          autoCorrect="off"
          placeholder={"#!/bin/bash\nbun install"}
          value={script}
          onChange={(event) => {
            setCopied(false);
            store.edit({ script: event.target.value });
          }}
        />
      </div>
      {state.deriving && !state.deriveFailed && <output className="row row-help">{t(L.loading)}</output>}
      {state.deriveFailed && deriveStillTrying && (
        <div className="row row-help env-derive-still-trying">{t(L.envDeriveStillTrying)}</div>
      )}
    </SettingsCardPart>
  );
}

/** Standardized Settings card for Network access using native Settings `Switch` toggles. */
function ProjectNetworkCard({
  draft,
  store,
  onCommit,
}: {
  draft: EnvironmentDraft;
  store: EnvironmentStore;
  onCommit: () => void;
}) {
  const fullId = useId();
  const packagesId = useId();
  const { network } = draft;
  const isFull = network.mode === "full";
  return (
    <SettingsCardPart
      name="network"
      title={t(L.envNetwork)}
      help="Control outbound internet access for Cloud machines in this environment."
    >
      <div className="row" data-project-setup-network-full="">
        <div className="row-main">
          <div className="row-label">
            <div className="row-title" id={fullId}>
              {t(L.envFull)}
            </div>
            <div className="row-help">
              {isFull ? "Machines can reach any host on the internet." : t(L.envLimited)}
            </div>
          </div>
          <div className="row-control">
            <Switch
              checked={isFull}
              disabled={false}
              labelId={fullId}
              onToggle={(on) => {
                store.edit({ network: { ...network, mode: on ? "full" : "limited" } });
                onCommit();
              }}
            />
          </div>
        </div>
      </div>
      {!isFull && (
        <>
          <div className="row" data-project-setup-network-packages="">
            <div className="row-main">
              <div className="row-label">
                <div className="row-title" id={packagesId}>
                  {t(L.envPackages)}
                </div>
                <div className="row-help">{t(L.envNetworkPending)}</div>
              </div>
              <div className="row-control">
                <Switch
                  checked={network.package_managers}
                  disabled={false}
                  labelId={packagesId}
                  onToggle={(on) => {
                    store.edit({ network: { ...network, package_managers: on } });
                    onCommit();
                  }}
                />
              </div>
            </div>
          </div>
          <div className="row project-setup-domains-row" data-project-setup-network-domains="">
            <div className="row-label">
              <div className="row-title">{t(L.envDomains)}</div>
              <div className="row-help">{t(L.envDomainsHint)}</div>
            </div>
            <textarea
              className="font-mono project-setup-domains-textarea"
              aria-label={t(L.envDomains)}
              rows={3}
              spellCheck={false}
              placeholder={"api.example.com\nregistry.npmjs.org"}
              value={network.domains.join("\n")}
              onChange={(event) => store.edit({ network: { ...network, domains: event.target.value.split("\n") } })}
            />
          </div>
        </>
      )}
    </SettingsCardPart>
  );
}

/** Root (`/`) + nested directory tabs (`apps/web`, `packages/api`, ...) with flat hairline table rows inside ONE card. */
function DirectoryEnvironmentValues({
  draft,
  store,
  revealAll,
  onCommit,
}: {
  draft: EnvironmentDraft;
  store: EnvironmentStore;
  revealAll: boolean;
  onCommit: () => void;
}) {
  const [directory, setDirectory] = useState<string>(ROOT_DIRECTORY);
  const [addedDirs, setAddedDirs] = useState<string[]>([]);
  const [addingDir, setAddingDir] = useState(false);
  const [dirInput, setDirInput] = useState("");
  const [renamingDir, setRenamingDir] = useState<string | null>(null);
  const [renameInput, setRenameInput] = useState("");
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
    <>
      <div className="project-setup-dir-row" data-project-setup-directory={directory || "/"}>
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
      </div>

      <div
        className="project-setup-kv"
        data-project-setup-nested-rows={directory !== ROOT_DIRECTORY ? "" : undefined}
      >
        <div className="project-setup-kv-head">
          <span>{t(L.envKey)}</span>
          <span>{t(L.envValue)}</span>
          <span aria-hidden="true" />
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
    </>
  );
}
