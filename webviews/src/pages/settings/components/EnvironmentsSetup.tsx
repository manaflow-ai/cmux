// Settings > Environments: compact single-line list of projects (deduplicated local folders from
// `worktree.list` + configured Cloud environments + `+ Add project…` + `No folder`), drilling into a
// clean project subpage built strictly with Settings' shared design tokens (`--font-ui`, `--font-mono`,
// `--text-*`, `--ds-space-*`, hairline single-container cards — zero containers inside containers).
//
// Deep links from the composer's Cloud options (`projects/<envId>-<part>`, `projects/project__<name>-<part>`,
// `projects/repo__<owner>__<name>-<part>`) land directly on that project's subpage and scroll to the exact
// section. For a folder/repo with no Cloud environment saved yet, the subpage opens immediately in a ready
// draft and creates the environment transparently on the first save gesture.
//
// Signed out, it draws only the sign-in prompt and asks for nothing.
import { useCallback, useEffect, useId, useMemo, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import {
  nestedEnvDirectoriesFromFiles,
  normalizeDirectory,
  readDirectoryEnvVars,
  renameDirectoryEnvFile,
  ROOT_DIRECTORY,
  writeDirectoryEnvVars,
} from "../../cloud/environmentDirectories";
import {
  DEFAULT_SECRET_HEADER,
  environmentPatch,
  headerIssue,
  headerText,
  hostsValid,
  rowId,
  secretHosts,
  secretNeedsValue,
  secretRoutesSupported,
  type CloudEnvironment,
  type EnvironmentClient,
  type EnvironmentDraft,
  type EnvironmentSecret,
  type SecretDraft,
  type VariableDraft,
} from "../../cloud/environmentModel";
import { DOTENV_LINE_BREAK, KEY_SHAPED, mergeDotenv, parseDotenv, type DotenvPair } from "../../shared/dotenv";
import { focusRoute } from "../../../ui/focusRoute";
import { motionMode } from "../../../ui/motion/motionMode";
import { GitHubMark, LockIcon } from "../../../agent-session/acpmux/GitHubIcons";
import { groupByRepo, type RepoFolder } from "../../../agent-session/acpmux/projectRepos";
import { EnvironmentStore, type EnvironmentState } from "../../cloud/environmentStore";
import { environmentErrorKeys, useEnvironmentReads } from "../../cloud/environmentView";
import { L } from "../../cloud/strings";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { Popover } from "../../../ui/Popover";
import { useSettingsRouter, useSettingsSelector, useStore, useCardMemory } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { Icon } from "../icons";
import { sectionHref } from "../router";
import type { ConnectedGitHubRepo, SettingsState, SettingsStore, WorktreeProject } from "../store";
import { t } from "../strings";
import { CmuxAccountButtons } from "./CmuxAccountButtons";
import { cmuxAccountView } from "./cmuxAccountView";
import { GroupHeader } from "./GroupHeader";
import { orderedEnvironments, projectSetupAccess, selectedEnvironment } from "./projectSetup";
import { SettingsProjectIcon } from "./SettingsProjectIcon";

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

type Listing =
  | { kind: "loading" }
  | { kind: "listed"; environments: CloudEnvironment[] }
  | { kind: "unavailable" }
  | { kind: "failed" };

const failureCode = (error: unknown) =>
  typeof error === "object" && error !== null && "code" in error ? String((error as { code: unknown }).code) : "";
const accountsOf = (state: SettingsState) => state.accounts;
const LOADING: Listing = { kind: "loading" };

type ProjectPart = "variables" | "script" | "secrets" | "network";
const PROJECT_PARTS = new Set<ProjectPart>(["variables", "script", "secrets", "network"]);
const REPO_PATTERN = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;

type PendingProject = {
  name: string;
  repo?: string;
  path?: string;
};

type ParsedFocus = {
  openSubpage: boolean;
  envId: string | null;
  pendingProject: PendingProject | null;
  section: ProjectPart | null;
};

function parseProjectFocus(focus: string | null): ParsedFocus {
  if (!focus || focus.includes(".") || focus === "cloudEnvironments") {
    return { openSubpage: false, envId: null, pendingProject: null, section: null };
  }
  if (PROJECT_PARTS.has(focus as ProjectPart)) {
    return { openSubpage: true, envId: null, pendingProject: null, section: focus as ProjectPart };
  }
  let head = focus;
  let section: ProjectPart | null = null;
  const dash = focus.lastIndexOf("-");
  if (dash > 0) {
    const suffix = focus.slice(dash + 1) as ProjectPart;
    if (PROJECT_PARTS.has(suffix)) {
      head = focus.slice(0, dash);
      section = suffix;
    }
  }
  if (head.startsWith("repo__")) {
    const parts = head.slice("repo__".length).split("__");
    const owner = parts[0]?.trim();
    const repoName = parts.slice(1).join("__").trim();
    if (owner && repoName) {
      return {
        openSubpage: true,
        envId: null,
        pendingProject: { name: repoName, repo: `${owner}/${repoName}` },
        section,
      };
    }
  }
  if (head.startsWith("project__")) {
    const name = head.slice("project__".length).trim();
    if (name) {
      return { openSubpage: true, envId: null, pendingProject: { name }, section };
    }
  }
  return { openSubpage: true, envId: head, pendingProject: null, section };
}

function normalizeMatchKey(raw: string): string {
  return raw
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "");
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

const EMPTY_ENVIRONMENTS: readonly CloudEnvironment[] = [];

function pathLeaf(value: string): string {
  const slash = value.lastIndexOf("/");
  return slash === -1 ? value : value.slice(slash + 1);
}

/** Collapses git worktrees and duplicate checkouts to one primary project entry per repository (matching the composer folder picker). */
function dedupeProjects(projects: readonly WorktreeProject[]): WorktreeProject[] {
  const folders: Array<RepoFolder & { project: WorktreeProject }> = [];
  for (let i = 0; i < projects.length; i++) {
    const project = projects[i]!;
    if (project.name.trim().length === 0) continue;
    folders.push({
      id: project.path,
      label: project.name,
      ...(project.repo ? { repo: project.repo } : {}),
      project,
    });
  }
  const grouped = groupByRepo(folders, undefined, "main");
  const byName = new Map<string, WorktreeProject>();
  for (const group of grouped) {
    const lead = group.lead.project;
    const repo = group.lead.repo ?? lead.repo;
    const candidate: WorktreeProject = {
      ...lead,
      name: group.name || lead.name,
      ...(repo ? { repo } : {}),
    };
    const key = candidate.repo?.github
      ? `github:${candidate.repo.github.toLowerCase()}`
      : candidate.repo?.root
        ? `root:${candidate.repo.root}`
        : `name:${candidate.name.trim().toLowerCase()}`;
    const existing = byName.get(key);
    if (!existing) {
      byName.set(key, candidate);
      continue;
    }
    const existingIsWt = isWorktreeSubpath(existing.path);
    const nextIsWt = isWorktreeSubpath(candidate.path);
    if ((existingIsWt && !nextIsWt) || (existingIsWt === nextIsWt && candidate.path.length < existing.path.length)) {
      byName.set(key, candidate);
    }
  }
  return [...byName.values()];
}

function findMatchingEnvironmentByName(
  name: string,
  repo: string | undefined,
  environments: readonly CloudEnvironment[],
): CloudEnvironment | undefined {
  const lower = name.trim().toLowerCase();
  const norm = normalizeMatchKey(name);
  const lowerRepo = repo?.trim().toLowerCase();
  if (lowerRepo) {
    const exactRepo = environments.find((env) => !env.is_default && env.repo?.trim().toLowerCase() === lowerRepo);
    if (exactRepo) return exactRepo;
  }
  return environments.find((env) => {
    if (env.is_default) return false;
    if (env.name.trim().toLowerCase() === lower) return true;
    if (norm && normalizeMatchKey(env.name) === norm) return true;
    const repoLeaf = env.repo ? pathLeaf(env.repo).trim().toLowerCase() : undefined;
    return repoLeaf === lower || (norm !== "" && repoLeaf !== undefined && normalizeMatchKey(repoLeaf) === norm);
  });
}

function findMatchingProject(
  name: string,
  repo: string | null | undefined,
  projects: readonly WorktreeProject[],
): WorktreeProject | undefined {
  const lower = name.trim().toLowerCase();
  const norm = normalizeMatchKey(name);
  const lowerRepo = repo?.trim().toLowerCase();
  if (lowerRepo) {
    const exactRepo = projects.find((project) => project.repo?.github?.trim().toLowerCase() === lowerRepo);
    if (exactRepo) return exactRepo;
  }
  const repoLeaf = repo ? pathLeaf(repo).trim().toLowerCase() : undefined;
  return projects.find((project) => {
    const pName = project.name.trim().toLowerCase();
    const repoName = project.repo?.name.trim().toLowerCase();
    return (
      pName === lower ||
      repoName === lower ||
      (norm !== "" &&
        (normalizeMatchKey(pName) === norm || (repoName !== undefined && normalizeMatchKey(repoName) === norm))) ||
      (repoLeaf !== undefined && (pName === repoLeaf || repoName === repoLeaf))
    );
  });
}

function primaryDefaultEnvironment(environments: readonly CloudEnvironment[]): CloudEnvironment | undefined {
  return (
    environments.find((row) => row.is_default && row.scope === "personal") ?? environments.find((row) => row.is_default)
  );
}

/** True when an environment has any saved configuration (vars, secrets, nested `.env`, setup script, or limited network). */
function hasEnvironmentSetup(row: CloudEnvironment): boolean {
  return (
    row.env_vars.length > 0 ||
    row.secrets.length > 0 ||
    (row.files?.length ?? 0) > 0 ||
    Boolean(row.setup_script?.trim()) ||
    row.network.mode !== "full"
  );
}

function compactEnvironmentMeta(row: CloudEnvironment): string {
  const parts: string[] = [];
  const varCount = row.env_vars.length;
  const secretCount = row.secrets.length;
  const nestedCount = nestedEnvDirectoriesFromFiles(row.files).length;
  if (varCount > 0) parts.push(`${varCount} ${varCount === 1 ? "var" : "vars"}`);
  if (secretCount > 0) parts.push(`${secretCount} ${secretCount === 1 ? "secret" : "secrets"}`);
  if (nestedCount > 0) parts.push(`${nestedCount} .env`);
  if (row.network.mode === "limited") parts.push(t(L.envLimited));
  return parts.join(" · ");
}

function syntheticProjectEnvironment(project: PendingProject): CloudEnvironment {
  const now = new Date(0).toISOString();
  return {
    id: `__pending__${project.name}`,
    scope: "personal",
    name: project.name,
    is_default: false,
    repo: project.repo ?? null,
    setup_script: null,
    env_vars: [],
    secrets: [],
    network: { mode: "full", package_managers: true, domains: [] },
    created_at: now,
    updated_at: now,
    updated_by: "",
    secret_routes: true,
  };
}

/** `title`: the heading over the list; the host names it for where it is mounted. */
/** `focus`: the environment (and optional section) the page opens on (`projects/<envId>-<part>`). */
type PendingBridge = {
  setPending: (value: PendingProject | null) => void;
  setOnCreated: (fn: ((created: CloudEnvironment) => void) | null) => void;
};

function createPendingEnvironmentStore(client: EnvironmentClient): { editor: EnvironmentStore; bridge: PendingBridge } {
  let pending: PendingProject | null = null;
  let onCreated: ((created: CloudEnvironment) => void) | null = null;
  const bridge: PendingBridge = {
    setPending: (value) => {
      pending = value;
    },
    setOnCreated: (fn) => {
      onCreated = fn;
    },
  };
  const adapter: EnvironmentClient = {
    list: () => client.list(),
    get: async (id) => {
      if (id.startsWith("__pending__") && pending) {
        return syntheticProjectEnvironment(pending);
      }
      return client.get(id);
    },
    update: async (id, patch) => {
      if (id.startsWith("__pending__") && pending) {
        const active = pending;
        const created = await client.create!({ name: active.name, setup_script: null });
        const fullPatch = active.repo && patch.repo === undefined ? { ...patch, repo: active.repo } : patch;
        const updated = hasOwnKeys(fullPatch) ? await client.update(created.id, fullPatch) : created;
        onCreated?.(updated);
        return updated;
      }
      return client.update(id, patch);
    },
    derive: (options) => client.derive(options),
    create: client.create,
  };
  return { editor: new EnvironmentStore(adapter), bridge };
}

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

/** Signed out: the account row's own actions (Sign In, or Open in Browser and Cancel while one runs), in its words. */
function SignInPrompt() {
  const store = useStore();
  const cmux = useSettingsSelector(accountsOf)?.cmux;
  const line = cmux ? (cmux.busy ? cmuxAccountView(cmux).title : cmux.note) : null;
  return (
    <div className="row" data-environments-unavailable="">
      <div className="row-main">
        <div className="row-label">
          <div className="row-title">{t("settingsPage.cloudEnvironments.unavailable")}</div>
          {line && <div className="row-help">{line}</div>}
        </div>
        {cmux && (
          <div className="row-control">
            <CmuxAccountButtons
              buttons={cmux.buttons.filter((button) => !button.destructive)}
              disabled={(button) => cmux.busy && button.id === "cmux.signIn"}
              onRun={(id) => void store.runAccounts({ action: id })}
            />
          </div>
        )}
      </div>
    </div>
  );
}

type AddMode = "repo" | "project" | null;

function Environments({ title, focus }: { title: string; focus: string | null }) {
  const store = useStore();
  const router = useSettingsRouter();
  const accounts = useSettingsSelector(accountsOf);
  const github = accounts?.github;
  const [client] = useState(() => settingsEnvironmentClient(store));
  // The list a visit before showed draws at once (names, setup scripts and plain variables; a secret
  // never carries its value). The editor opens only once this visit's own list answers, and reads its
  // environment again, so it never starts from a remembered one.
  const [listed, setListing] = useCardMemory<Listing>("cloudEnvironments");
  const listing = listed ?? LOADING;
  const [fresh, setFresh] = useState(false);
  const [projects, setProjects] = useState<WorktreeProject[]>([]);
  const [query, setQuery] = useState("");
  const initialFocus = parseProjectFocus(focus);
  const [subpageOpen, setSubpageOpen] = useState<boolean>(initialFocus.openSubpage);
  const [picked, setPicked] = useState<string | null>(initialFocus.envId);
  const [pendingProject, setPendingProject] = useState<PendingProject | null>(initialFocus.pendingProject);
  const [targetSection, setTargetSection] = useState<ProjectPart | null>(initialFocus.section);
  // A deep link that names another environment, folder, or section (or clears focus) while Settings is already open.
  const [linked, setLinked] = useState(focus);
  if (focus !== linked) {
    setLinked(focus);
    const parsed = parseProjectFocus(focus);
    setSubpageOpen(parsed.openSubpage);
    setPicked(parsed.envId);
    setPendingProject(parsed.pendingProject);
    setTargetSection(parsed.section);
  }
  const [busy, setBusy] = useState(false);
  const [createFailed, setCreateFailed] = useState(false);
  const [addMode, setAddMode] = useState<AddMode>(null);
  const [addingName, setAddingName] = useState("");
  const [justSaved, setJustSaved] = useState(false);
  const [addPickerOpen, setAddPickerOpen] = useState(false);
  const [pickerQuery, setPickerQuery] = useState("");
  const [gitHubRepos, setGitHubRepos] = useState<ConnectedGitHubRepo[]>([]);
  const [gitHubReposConnected, setGitHubReposConnected] = useState(false);
  const [gitHubReposTruncated, setGitHubReposTruncated] = useState(false);
  const [addPickerTrigger, setAddPickerTrigger] = useState<HTMLButtonElement | null>(null);
  const pickerSearchRef = useRef<HTMLInputElement>(null);

  // Client adapter that transparently creates an unconfigured project's Cloud environment on first save gesture.
  const [{ editor, bridge: pendingBridge }] = useState(() => createPendingEnvironmentStore(client));
  useEffect(() => {
    pendingBridge.setPending(pendingProject);
  }, [pendingBridge, pendingProject]);

  // Only the newest read lands: Refresh during an in-flight read must not let an older reply overwrite it.
  const generation = useRef(0);
  const refresh = useCallback(async () => {
    const mine = ++generation.current;
    const projectsPromise = store.worktreeProjects().catch(() => ({ projects: [], error: null, unavailable: true }));
    const gitHubReposPromise = store
      .worktreeGitHubRepos()
      .catch(() => ({ repos: [], truncated: false, connected: false, unsupported: true }));
    let next: Listing;
    try {
      next = { kind: "listed", environments: orderedEnvironments(await client.list()) };
    } catch (failure) {
      next = failureCode(failure) === "cloud_disabled" ? { kind: "unavailable" } : { kind: "failed" };
    }
    const [worktreeResult, reposResult] = await Promise.all([projectsPromise, gitHubReposPromise]);
    if (mine === generation.current) {
      setListing(next);
      setProjects(dedupeProjects(worktreeResult.projects));
      if (!reposResult.unsupported) {
        setGitHubRepos(reposResult.repos);
        setGitHubReposConnected(reposResult.connected);
        setGitHubReposTruncated(reposResult.truncated);
      }
      setFresh(true);
    }
  }, [client, setListing, store]);
  useEffect(() => {
    void refresh();
    const reads = generation;
    return () => {
      ++reads.current;
      editor.close();
    };
  }, [editor, refresh]);

  // When the Add project popover opens or its search changes on a truncated GitHub repo list, refresh connected repos.
  useEffect(() => {
    if (!addPickerOpen) return;
    const trimmed = pickerQuery.trim();
    if (trimmed && !gitHubReposTruncated) return;
    let live = true;
    void store
      .worktreeGitHubRepos(trimmed || undefined)
      .then((result) => {
        if (!live || result.unsupported) return;
        setGitHubRepos(result.repos);
        setGitHubReposConnected(result.connected);
        if (!trimmed) setGitHubReposTruncated(result.truncated);
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [addPickerOpen, gitHubReposTruncated, pickerQuery, store]);

  const environments = listing.kind === "listed" ? listing.environments : EMPTY_ENVIRONMENTS;

  // Resolve a deep-linked or clicked unconfigured project against existing environments/local folders.
  const resolvedPendingMatch =
    pendingProject && listing.kind === "listed"
      ? findMatchingEnvironmentByName(pendingProject.name, pendingProject.repo, environments)
      : undefined;
  const resolvedPendingProject =
    pendingProject && !resolvedPendingMatch
      ? (() => {
          const local = findMatchingProject(pendingProject.name, pendingProject.repo, projects);
          return local
            ? {
                ...pendingProject,
                name: local.name,
                path: pendingProject.path ?? local.path,
                repo: pendingProject.repo ?? local.repo?.github,
              }
            : pendingProject;
        })()
      : null;

  const shown: CloudEnvironment | undefined = subpageOpen
    ? resolvedPendingMatch
      ? resolvedPendingMatch
      : resolvedPendingProject
        ? syntheticProjectEnvironment(resolvedPendingProject)
        : selectedEnvironment(environments, picked)
    : undefined;
  const shownId = shown?.id;
  const openId = useRef<string | undefined>(undefined);
  const editorState = useSyncExternalStore(editor.subscribe, editor.getSnapshot);

  useEffect(() => {
    pendingBridge.setOnCreated((created) => {
      openId.current = created.id;
      setPendingProject(null);
      setPicked(created.id);
      void refresh();
    });
  });

  useEffect(() => {
    if (!subpageOpen) {
      if (openId.current !== undefined || editorState.open) {
        openId.current = undefined;
        editor.close();
      }
      return;
    }
    if (!shownId || !fresh || editorState.saving) return;
    if (openId.current === shownId && editorState.open) return;
    openId.current = shownId;
    setJustSaved(false);
    void editor.open({ environmentId: shownId });
  }, [editor, editorState.open, editorState.saving, fresh, shownId, subpageOpen]);

  const { draft, original } = editorState;
  const changed = Boolean(draft && original && hasOwnKeys(environmentPatch(original, draft)));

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

  // Save directly inside the user's gesture (blur, Enter, paste, button click, toggle).
  const commitSave = useCallback(
    async ({ silentInvalid = false, silentGesture = false } = {}) => {
      const saved = await editor.save({ stayOpen: true, silentInvalid, silentGesture });
      if (saved) setJustSaved(true);
    },
    [editor],
  );
  const run = (gesture: () => Promise<void>) => {
    setBusy(true);
    return gesture().finally(() => setBusy(false));
  };
  const create = (rawInput: string, linkedRepo?: string) =>
    run(async () => {
      setCreateFailed(false);
      const trimmed = rawInput.trim().replace(/\/+$/, "");
      const isRepo = REPO_PATTERN.test(trimmed);
      const isPath = trimmed.startsWith("/") || trimmed.startsWith("~/");
      const envName = isRepo || isPath ? pathLeaf(trimmed) : trimmed;
      const repoToLink = linkedRepo?.trim() || (isRepo ? trimmed : undefined);
      try {
        const created = await client.create!({ name: envName, setup_script: null });
        if (repoToLink) {
          await client.update(created.id, { repo: repoToLink }).catch(() => undefined);
        }
        openId.current = undefined;
        setPendingProject(null);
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
    setPendingProject(null);
    setPicked(id);
    setSubpageOpen(true);
  };
  const goBackToList = () => {
    if (changed) void commitSave({ silentInvalid: true, silentGesture: true });
    openId.current = undefined;
    setTargetSection(null);
    setSubpageOpen(false);
    setPendingProject(null);
    setPicked(null);
    if (focus) {
      try {
        router.history.replace(sectionHref("projects"));
      } catch {
        // Standalone mount without route transition.
      }
    }
    void refresh();
  };

  const pickFolderFromDisk = () =>
    run(async () => {
      setAddPickerOpen(false);
      setPickerQuery("");
      const { project } = await store.pickWorktreeFolder();
      if (!project) return;
      const existing = findMatchingEnvironmentByName(project.name, project.repo?.github, environments);
      if (existing) {
        openEnvironmentSubpage(existing.id);
        return;
      }
      await create(project.name, project.repo?.github);
    });

  const refreshLabel = t("settingsPage.cloudEnvironments.refresh");
  const normalizedQuery = query.trim().toLowerCase();
  const normalizedPickerQuery = pickerQuery.trim().toLowerCase();

  // Only environments that already have configuration (vars, secrets, nested .env, script, or limited network)
  // appear in the initial list; everything else is picked via `+ Add project…` or search.
  const {
    defaultEnv,
    defaultHasSetup,
    configuredRows,
    unconfiguredEnvRows,
    unconfiguredProjects,
    availableGitHubRepos,
  } = useMemo(() => {
    const nextDefaultEnv = primaryDefaultEnvironment(environments);
    const nextDefaultHasSetup = nextDefaultEnv !== undefined && hasEnvironmentSetup(nextDefaultEnv);
    const projectEnvironments: CloudEnvironment[] = [];
    const nextConfiguredRows: Array<{ env: CloudEnvironment; project: WorktreeProject | undefined }> = [];
    const nextUnconfiguredEnvRows: Array<{ env: CloudEnvironment; project: WorktreeProject | undefined }> = [];
    const pairedProjectPaths = new Set<string>();
    const knownRepoKeys = new Set<string>();
    for (let i = 0; i < environments.length; i++) {
      const env = environments[i]!;
      if (env.is_default) continue;
      projectEnvironments.push(env);
      if (env.repo) knownRepoKeys.add(env.repo.trim().toLowerCase());
      const project = findMatchingProject(env.name, env.repo, projects);
      if (project) pairedProjectPaths.add(project.path);
      if (hasEnvironmentSetup(env)) nextConfiguredRows.push({ env, project });
      else nextUnconfiguredEnvRows.push({ env, project });
    }
    const nextUnconfiguredProjects: WorktreeProject[] = [];
    for (let i = 0; i < projects.length; i++) {
      const project = projects[i]!;
      if (project.repo?.github) knownRepoKeys.add(project.repo.github.trim().toLowerCase());
      if (
        !pairedProjectPaths.has(project.path) &&
        !findMatchingEnvironmentByName(project.name, project.repo?.github, projectEnvironments)
      ) {
        nextUnconfiguredProjects.push(project);
      }
    }
    const nextAvailableGitHubRepos: ConnectedGitHubRepo[] = [];
    for (let i = 0; i < gitHubRepos.length; i++) {
      const repo = gitHubRepos[i]!;
      if (!knownRepoKeys.has(repo.fullName.toLowerCase())) nextAvailableGitHubRepos.push(repo);
    }
    return {
      defaultEnv: nextDefaultEnv,
      defaultHasSetup: nextDefaultHasSetup,
      configuredRows: nextConfiguredRows,
      unconfiguredEnvRows: nextUnconfiguredEnvRows,
      unconfiguredProjects: nextUnconfiguredProjects,
      availableGitHubRepos: nextAvailableGitHubRepos,
    };
  }, [environments, projects, gitHubRepos]);

  const matchesEnvOrProject = (env: CloudEnvironment, project: WorktreeProject | undefined, needle: string) =>
    env.name.toLowerCase().includes(needle) ||
    (env.repo?.toLowerCase().includes(needle) ?? false) ||
    (project?.name.toLowerCase().includes(needle) ?? false) ||
    (project?.path.toLowerCase().includes(needle) ?? false) ||
    (project?.repo?.github?.toLowerCase().includes(needle) ?? false);

  const filteredConfiguredRows = normalizedQuery
    ? configuredRows.filter(({ env, project }) => matchesEnvOrProject(env, project, normalizedQuery))
    : configuredRows;
  // Unconfigured environments, connected GitHub repos, and local projects surface when searching or in `+ Add project…`.
  const filteredUnconfiguredEnvRows = normalizedQuery
    ? unconfiguredEnvRows.filter(({ env, project }) => matchesEnvOrProject(env, project, normalizedQuery))
    : [];
  const filteredSearchGitHubRepos = normalizedQuery
    ? availableGitHubRepos.filter((repo) => repo.fullName.toLowerCase().includes(normalizedQuery))
    : [];
  const filteredUnconfiguredProjects = normalizedQuery
    ? unconfiguredProjects.filter(
        (project) =>
          project.name.toLowerCase().includes(normalizedQuery) ||
          project.path.toLowerCase().includes(normalizedQuery) ||
          (project.repo?.github?.toLowerCase().includes(normalizedQuery) ?? false),
      )
    : [];
  const showNoFolder =
    defaultEnv !== undefined &&
    (normalizedQuery
      ? "no folder".includes(normalizedQuery) || defaultEnv.name.toLowerCase().includes(normalizedQuery)
      : defaultHasSetup);

  const canQuickCreate =
    listing.kind === "listed" &&
    normalizedQuery.length > 0 &&
    !environments.some(
      (row) =>
        row.name.trim().toLowerCase() === normalizedQuery || (row.repo?.trim().toLowerCase() ?? "") === normalizedQuery,
    ) &&
    !projects.some(
      (project) =>
        project.name.trim().toLowerCase() === normalizedQuery ||
        (project.repo?.github?.trim().toLowerCase() ?? "") === normalizedQuery,
    ) &&
    !availableGitHubRepos.some((repo) => repo.fullName.toLowerCase() === normalizedQuery);

  // Connected items inside the searchable `+ Add project…` popover.
  const pickerShowNoFolder =
    defaultEnv !== undefined &&
    !defaultHasSetup &&
    (!normalizedPickerQuery ||
      "no folder".includes(normalizedPickerQuery) ||
      defaultEnv.name.toLowerCase().includes(normalizedPickerQuery));
  const pickerEnvRows = normalizedPickerQuery
    ? unconfiguredEnvRows.filter(({ env, project }) => matchesEnvOrProject(env, project, normalizedPickerQuery))
    : unconfiguredEnvRows;
  const pickerGitHubRepos = normalizedPickerQuery
    ? availableGitHubRepos.filter((repo) => repo.fullName.toLowerCase().includes(normalizedPickerQuery))
    : availableGitHubRepos;
  const pickerProjects = normalizedPickerQuery
    ? unconfiguredProjects.filter(
        (project) =>
          project.name.toLowerCase().includes(normalizedPickerQuery) ||
          project.path.toLowerCase().includes(normalizedPickerQuery) ||
          (project.repo?.github?.toLowerCase().includes(normalizedPickerQuery) ?? false),
      )
    : unconfiguredProjects;
  const pickerCanCreateTyped =
    normalizedPickerQuery.length > 0 &&
    !environments.some(
      (row) =>
        row.name.trim().toLowerCase() === normalizedPickerQuery ||
        (row.repo?.trim().toLowerCase() ?? "") === normalizedPickerQuery,
    ) &&
    !projects.some(
      (project) =>
        project.name.trim().toLowerCase() === normalizedPickerQuery ||
        (project.repo?.github?.trim().toLowerCase() ?? "") === normalizedPickerQuery,
    ) &&
    !availableGitHubRepos.some((repo) => repo.fullName.toLowerCase() === normalizedPickerQuery);
  const gitHubConnected = gitHubReposConnected || (github?.connections.length ?? 0) > 0;
  const canConnectGitHub = Boolean(github && !github.signIn && github.canConnect);

  // Subpage view: quiet breadcrumb back bar + clean project hero heading + 4 single-container config sections.
  if (subpageOpen && listing.kind === "listed" && shown) {
    const matchedProject =
      resolvedPendingProject?.path !== undefined
        ? (findMatchingProject(resolvedPendingProject.name, resolvedPendingProject.repo, projects) ?? {
            path: resolvedPendingProject.path,
            name: resolvedPendingProject.name,
            ...(resolvedPendingProject.repo
              ? {
                  repo: {
                    root: resolvedPendingProject.path,
                    top: resolvedPendingProject.path,
                    name: resolvedPendingProject.name,
                    github: resolvedPendingProject.repo,
                  },
                }
              : {}),
          })
        : findMatchingProject(shown.name, shown.repo, projects);
    const displayTitle = shown.is_default ? "No folder" : shown.name;
    const linkedRepo = shown.repo ?? matchedProject?.repo?.github ?? null;
    const subtitle = shown.is_default
      ? t("settingsPage.cloudEnvironments.intro")
      : linkedRepo && matchedProject
        ? `${linkedRepo} · ${shortFolderPath(matchedProject.path)}`
        : matchedProject
          ? shortFolderPath(matchedProject.path)
          : linkedRepo;
    return (
      <section ref={sectionRootRef} data-environments-view="detail" data-environment-active={shown.id}>
        <div className="project-setup-subpage-bar">
          <Button
            type="button"
            variant="ghost"
            size="sm"
            className="project-setup-back"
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
                size="sm"
                className="button"
                data-environments="save"
                onClick={() => void commitSave({ silentInvalid: false, silentGesture: false })}
              >
                {t(L.envSave)}
              </Button>
            )}
          </div>
        </div>
        <div className="project-setup-hero" data-project-setup-part="overview">
          <span className="project-setup-hero-icon" aria-hidden="true">
            {shown.is_default ? (
              <SettingsProjectIcon fallback="folder" variant="hero" />
            ) : (
              <SettingsProjectIcon
                path={matchedProject?.path}
                repo={linkedRepo}
                root={matchedProject?.repo?.root}
                variant="hero"
              />
            )}
          </span>
          <div className="project-setup-hero-text">
            <h2 className="project-setup-hero-title">{displayTitle}</h2>
            {subtitle && (
              <p className={matchedProject || linkedRepo ? "row-help project-setup-mono" : "row-help"}>{subtitle}</p>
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

  // List view: quiet header, search bar always first (including while loading), searchable `+ Add project…` picker
  // pinned at top, followed only by configured environments linked with their local project/repo icons and metadata.
  return (
    <section ref={sectionRootRef} data-environments-view="list">
      <GroupHeader title={title} help={t("settingsPage.cloudEnvironments.intro")} />
      {(listing.kind === "loading" || listing.kind === "listed") && (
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
            <div className="row-main">
              <span className="row-help">{t("settingsPage.cloudEnvironments.unavailable")}</span>
              <div className="row-control">
                <Button
                  type="button"
                  variant="ghost"
                  size="sm"
                  className="project-setup-quiet-btn"
                  data-environments="refresh"
                  disabled={busy}
                  onClick={() => void run(refresh)}
                >
                  {refreshLabel}
                </Button>
              </div>
            </div>
          </div>
        )}
        {listing.kind === "failed" && (
          <div className="row row-error" data-environments-error="">
            <div className="row-main">
              <span>{t("settingsPage.cloudEnvironments.loadFailed")}</span>
              <div className="row-control">
                <Button
                  type="button"
                  variant="ghost"
                  size="sm"
                  className="project-setup-quiet-btn"
                  data-environments="refresh"
                  disabled={busy}
                  onClick={() => void run(refresh)}
                >
                  {refreshLabel}
                </Button>
              </div>
            </div>
          </div>
        )}
        {listing.kind === "listed" && environments.length === 0 && addMode === null && (
          <div className="row" data-environments-empty="">
            <span className="row-help">{t("settingsPage.cloudEnvironments.empty")}</span>
          </div>
        )}
        {listing.kind === "listed" && addMode === null && !normalizedQuery && (
          <>
            <button
              ref={setAddPickerTrigger}
              type="button"
              className="row project-setup-list-row project-setup-list-action"
              data-menu="environments-add-row"
              aria-expanded={addPickerOpen}
              disabled={busy}
              onClick={() => setAddPickerOpen((open) => !open)}
            >
              <span className="project-setup-badge project-setup-badge--list" aria-hidden="true">
                <Icon name="plus" className="project-setup-list-icon" />
              </span>
              <span className="project-setup-list-main">
                <span className="project-setup-list-name">Add project…</span>
              </span>
            </button>
            <Popover
              open={addPickerOpen}
              onOpenChange={(open) => {
                setAddPickerOpen(open);
                if (!open) setPickerQuery("");
              }}
              anchor={addPickerTrigger}
              align="start"
              label="Add project"
              className="project-setup-picker-popover"
              initialFocus={pickerSearchRef}
            >
              <div className="project-setup-picker">
                <div className="project-setup-picker-search">
                  <Icon name="search" className="project-setup-picker-search-icon" />
                  <input
                    ref={pickerSearchRef}
                    type="search"
                    className="project-setup-picker-search-input"
                    data-environments-picker="search"
                    aria-label={t("settingsPage.search")}
                    placeholder="Search folders or GitHub repos…"
                    value={pickerQuery}
                    onChange={(event) => setPickerQuery(event.target.value)}
                  />
                </div>
                <div className="project-setup-picker-actions">
                  <button
                    type="button"
                    className="project-setup-picker-item"
                    data-value="pick-folder"
                    disabled={busy}
                    onClick={() => void pickFolderFromDisk().catch(() => undefined)}
                  >
                    <span className="project-setup-badge project-setup-badge--menu" aria-hidden="true">
                      <Icon name="plus" className="project-setup-menu-icon" />
                    </span>
                    <span className="project-setup-menu-name">Add folder…</span>
                  </button>
                  <button
                    type="button"
                    className="project-setup-picker-item"
                    data-value="connect-github-app"
                    disabled={busy}
                    onClick={() => {
                      setAddPickerOpen(false);
                      setPickerQuery("");
                      if (canConnectGitHub) {
                        void store.runAccounts({ action: "githubConnect" });
                      } else {
                        setAddMode("repo");
                        setAddingName("");
                      }
                    }}
                  >
                    <span className="project-setup-badge project-setup-badge--menu" aria-hidden="true">
                      <GitHubMark size={14} />
                    </span>
                    <span className="project-setup-menu-name">
                      {gitHubConnected ? "Add GitHub repositories…" : "Connect GitHub repositories…"}
                    </span>
                    {canConnectGitHub && <Icon name="arrow.up.right" className="project-setup-picker-ext" />}
                  </button>
                </div>
                <div className="project-setup-picker-list">
                  {pickerShowNoFolder && defaultEnv && (
                    <button
                      type="button"
                      className="project-setup-picker-item"
                      data-value="add-no-folder"
                      onClick={() => {
                        setAddPickerOpen(false);
                        setPickerQuery("");
                        openEnvironmentSubpage(defaultEnv.id);
                      }}
                    >
                      <SettingsProjectIcon fallback="folder" variant="menu" />
                      <span className="project-setup-menu-name">No folder</span>
                      <span className="project-setup-menu-detail">{t("settingsPage.cloudEnvironments.default")}</span>
                    </button>
                  )}
                  {/* visible-only-ok: capped scrollable picker list (<= 40 items) */}
                  {pickerEnvRows.slice(0, 20).map(({ env, project }) => (
                    <button
                      key={env.id}
                      type="button"
                      className="project-setup-picker-item"
                      data-value={`add-env:${env.id}`}
                      onClick={() => {
                        setAddPickerOpen(false);
                        setPickerQuery("");
                        openEnvironmentSubpage(env.id);
                      }}
                    >
                      <SettingsProjectIcon
                        path={project?.path}
                        repo={env.repo ?? project?.repo?.github}
                        root={project?.repo?.root}
                        variant="menu"
                      />
                      <span className="project-setup-menu-name">{env.name}</span>
                      <span className="project-setup-menu-detail project-setup-mono">
                        {env.repo ?? project?.repo?.github ?? (project ? parentFolderPath(project.path) : "")}
                      </span>
                    </button>
                  ))}
                  {/* visible-only-ok: capped scrollable picker list (<= 40 connected GitHub repos) */}
                  {pickerGitHubRepos.slice(0, 40).map((repo) => {
                    const leaf = pathLeaf(repo.fullName);
                    return (
                      <button
                        key={repo.fullName}
                        type="button"
                        className="project-setup-picker-item"
                        data-value={`add-repo:${repo.fullName}`}
                        onClick={() => {
                          setAddPickerOpen(false);
                          setPickerQuery("");
                          void create(repo.fullName, repo.fullName).catch(() => undefined);
                        }}
                      >
                        <SettingsProjectIcon repo={repo.fullName} variant="menu" />
                        <span className="project-setup-menu-name">{leaf}</span>
                        {repo.isPrivate && (
                          <span className="project-setup-picker-lock" aria-hidden="true">
                            <LockIcon />
                          </span>
                        )}
                        <span className="project-setup-menu-detail project-setup-mono">{repo.fullName}</span>
                      </button>
                    );
                  })}
                  {/* visible-only-ok: capped scrollable picker list (<= 40 local projects) */}
                  {pickerProjects.slice(0, 40).map((project) => (
                    <button
                      key={project.path}
                      type="button"
                      className="project-setup-picker-item"
                      data-value={`add-folder:${project.path}`}
                      onClick={() => {
                        setAddPickerOpen(false);
                        setPickerQuery("");
                        void create(project.name, project.repo?.github).catch(() => undefined);
                      }}
                    >
                      <SettingsProjectIcon
                        path={project.path}
                        repo={project.repo?.github}
                        root={project.repo?.root}
                        variant="menu"
                      />
                      <span className="project-setup-menu-name">{project.name}</span>
                      <span className="project-setup-menu-detail project-setup-mono">
                        {project.repo?.github ?? parentFolderPath(project.path)}
                      </span>
                    </button>
                  ))}
                  {pickerCanCreateTyped && (
                    <button
                      type="button"
                      className="project-setup-picker-item"
                      data-value="add-typed"
                      onClick={() => {
                        const value = pickerQuery.trim();
                        setAddPickerOpen(false);
                        setPickerQuery("");
                        void create(value).catch(() => undefined);
                      }}
                    >
                      <span className="project-setup-badge project-setup-badge--menu" aria-hidden="true">
                        <Icon name="plus" className="project-setup-menu-icon" />
                      </span>
                      <span className="project-setup-menu-name">
                        {t("settingsPage.cloudEnvironments.create")} “{pickerQuery.trim()}”
                      </span>
                    </button>
                  )}
                </div>
              </div>
            </Popover>
          </>
        )}
        {listing.kind === "listed" && showNoFolder && defaultEnv && (
          <button
            key={defaultEnv.id}
            type="button"
            className="row project-setup-list-row"
            data-environment-row={defaultEnv.id}
            data-environment-no-folder=""
            disabled={busy}
            onClick={() => openEnvironmentSubpage(defaultEnv.id)}
          >
            <SettingsProjectIcon fallback="folder" variant="list" />
            <span className="project-setup-list-main">
              <span className="project-setup-list-name">No folder</span>
              <span className="project-setup-list-dot" aria-hidden="true">
                ·
              </span>
              <span className="project-setup-list-detail">{t("settingsPage.cloudEnvironments.default")}</span>
            </span>
            {compactEnvironmentMeta(defaultEnv) && (
              <span className="project-setup-list-meta">{compactEnvironmentMeta(defaultEnv)}</span>
            )}
            <Icon name="chevron.forward" className="project-setup-list-chevron" />
          </button>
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
          filteredConfiguredRows.map(({ env, project }) => {
            const meta = compactEnvironmentMeta(env);
            const linkedRepo = env.repo ?? project?.repo?.github ?? null;
            const detail = linkedRepo ?? (project ? parentFolderPath(project.path) : null);
            return (
              <button
                key={env.id}
                type="button"
                className="row project-setup-list-row"
                data-environment-row={env.id}
                disabled={busy}
                onClick={() => openEnvironmentSubpage(env.id)}
              >
                <SettingsProjectIcon path={project?.path} repo={linkedRepo} root={project?.repo?.root} variant="list" />
                <span className="project-setup-list-main">
                  <span className="project-setup-list-name">{env.name}</span>
                  {detail && (
                    <>
                      <span className="project-setup-list-dot" aria-hidden="true">
                        ·
                      </span>
                      <span className="project-setup-list-detail project-setup-mono">{detail}</span>
                    </>
                  )}
                </span>
                {meta && <span className="project-setup-list-meta">{meta}</span>}
                <Icon name="chevron.forward" className="project-setup-list-chevron" />
              </button>
            );
          })}
        {listing.kind === "listed" &&
          filteredUnconfiguredEnvRows.map(({ env, project }) => {
            const linkedRepo = env.repo ?? project?.repo?.github ?? null;
            const detail = linkedRepo ?? (project ? parentFolderPath(project.path) : null);
            return (
              <button
                key={env.id}
                type="button"
                className="row project-setup-list-row"
                data-environment-row={env.id}
                disabled={busy}
                onClick={() => openEnvironmentSubpage(env.id)}
              >
                <SettingsProjectIcon path={project?.path} repo={linkedRepo} root={project?.repo?.root} variant="list" />
                <span className="project-setup-list-main">
                  <span className="project-setup-list-name">{env.name}</span>
                  {detail && (
                    <>
                      <span className="project-setup-list-dot" aria-hidden="true">
                        ·
                      </span>
                      <span className="project-setup-list-detail project-setup-mono">{detail}</span>
                    </>
                  )}
                </span>
                <span className="project-setup-list-meta">Set up</span>
                <Icon name="chevron.forward" className="project-setup-list-chevron" />
              </button>
            );
          })}
        {listing.kind === "listed" &&
          filteredSearchGitHubRepos.map((repo) => {
            const leaf = pathLeaf(repo.fullName);
            return (
              <button
                key={repo.fullName}
                type="button"
                className="row project-setup-list-row"
                data-project-repo-row={repo.fullName}
                disabled={busy}
                onClick={() => void create(repo.fullName, repo.fullName).catch(() => undefined)}
              >
                <SettingsProjectIcon repo={repo.fullName} variant="list" />
                <span className="project-setup-list-main">
                  <span className="project-setup-list-name">{leaf}</span>
                  <span className="project-setup-list-dot" aria-hidden="true">
                    ·
                  </span>
                  <span className="project-setup-list-detail project-setup-mono">{repo.fullName}</span>
                </span>
                <span className="project-setup-list-meta">Set up</span>
                <Icon name="chevron.forward" className="project-setup-list-chevron" />
              </button>
            );
          })}
        {listing.kind === "listed" &&
          filteredUnconfiguredProjects.map((project) => (
            <button
              key={project.path}
              type="button"
              className="row project-setup-list-row"
              data-project-folder-row={project.path}
              disabled={busy}
              onClick={() => void create(project.name, project.repo?.github).catch(() => undefined)}
            >
              <SettingsProjectIcon
                path={project.path}
                repo={project.repo?.github}
                root={project.repo?.root}
                variant="list"
              />
              <span className="project-setup-list-main">
                <span className="project-setup-list-name">{project.name}</span>
                <span className="project-setup-list-dot" aria-hidden="true">
                  ·
                </span>
                <span className="project-setup-list-detail project-setup-mono">
                  {project.repo?.github ?? parentFolderPath(project.path)}
                </span>
              </span>
              <span className="project-setup-list-meta">Set up</span>
              <Icon name="chevron.forward" className="project-setup-list-chevron" />
            </button>
          ))}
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
            <span className="project-setup-badge project-setup-badge--list" aria-hidden="true">
              <Icon name="plus" className="project-setup-list-icon" />
            </span>
            <span className="project-setup-list-main">
              <span className="project-setup-list-name">
                {t("settingsPage.cloudEnvironments.create")} “{query.trim()}”
              </span>
            </span>
            <Icon name="chevron.forward" className="project-setup-list-chevron" />
          </button>
        )}
      </div>
    </section>
  );
}

/** Settings section with clean title, helpful descriptor, quiet right actions, and ONE hairline `.rows` card. */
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
      <div className="project-setup-section-head">
        <div className="project-setup-section-copy">
          <h3 className="project-setup-section-title">{title}</h3>
          {help && <p className="row-help">{help}</p>}
        </div>
        {actions && <div className="project-setup-section-actions">{actions}</div>}
      </div>
      <div className={cardClassName ? `rows ${cardClassName}` : "rows"}>{children}</div>
    </div>
  );
}

/** The picked project's setup cards, rendered with Settings' native typography and hairline single-card chrome. */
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
                    className="project-setup-quiet-btn"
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
              <ProjectSecretsCard draft={draft} original={original} store={editor} onCommit={onCommit} />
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
            <Button
              type="button"
              variant="ghost"
              size="sm"
              className="project-setup-quiet-btn"
              onClick={() => store.edit({ script: null })}
            >
              {t(L.envScriptReset)}
            </Button>
          )}
          <Button
            type="button"
            variant="ghost"
            size="sm"
            className="project-setup-quiet-btn"
            onClick={() => fileInputRef.current?.click()}
          >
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
            size="sm"
            className="project-setup-quiet-btn"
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
          className="project-setup-script-textarea"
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
              Full internet access
            </div>
            <div className="row-help">
              {isFull
                ? "Machines can reach any host on the internet."
                : "Only allow package managers and domains listed below."}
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
              className="project-setup-domains-textarea"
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

/** Settings-native Network secrets card with cohesive secret entries and bottom `+ Add secret` footer action. */
function ProjectSecretsCard({
  draft,
  original,
  store,
  onCommit,
}: {
  draft: EnvironmentDraft;
  original: CloudEnvironment;
  store: EnvironmentStore;
  onCommit: () => void;
}) {
  const routes = secretRoutesSupported(original);
  const existing = original.secrets;
  const rows: SecretDraft[] = draft.secrets;
  const fileInputRef = useRef<HTMLInputElement>(null);
  const focusKeyIdRef = useRef<string | undefined>(undefined);

  const commitSecrets = (next: SecretDraft[], immediate = false) => {
    store.edit({ secrets: next });
    if (immediate) onCommit();
  };

  const editRow = (id: string | undefined, patch: Partial<SecretDraft>) => {
    commitSecrets(rows.map((row) => (row.id === id ? { ...row, ...patch } : row)));
  };

  const addSecretRow = () => {
    const id = rowId();
    focusKeyIdRef.current = id;
    commitSecrets([...rows, { id, name: "", value: "" }]);
  };

  const fillDotenv = (index: number, text: string, replaceAt: boolean): boolean => {
    const pairs = parseDotenv(text);
    if (!pairs) return false;
    const fresh = (pair: DotenvPair): SecretDraft => ({ id: rowId(), name: pair.name, value: pair.value });
    if (rows.length === 0) {
      commitSecrets(pairs.map(fresh));
      return true;
    }
    const fixed = existing.some((item) => item.name === rows[index]?.name);
    commitSecrets(mergeDotenv(rows, index, pairs, fresh, replaceAt && !fixed));
    return true;
  };

  return (
    <SettingsCardPart
      name="secrets"
      title={t(L.envSecrets)}
      help={t(L.envSecretHostsNote)}
      cardClassName="project-setup-kv-card"
      actions={
        <>
          <Button
            type="button"
            variant="ghost"
            size="sm"
            className="project-setup-quiet-btn"
            onClick={() => fileInputRef.current?.click()}
          >
            {t(L.envImportDotenv)}
          </Button>
          <input
            ref={fileInputRef}
            type="file"
            hidden
            aria-label={t(L.envImportDotenv)}
            onChange={(event) => {
              const file = event.target.files?.[0];
              event.target.value = "";
              if (!file) return;
              void file.text().then(
                (text) => {
                  if (!fillDotenv(Math.max(0, rows.length - 1), text, false)) store.error("file");
                },
                () => store.error("file"),
              );
            }}
          />
        </>
      }
    >
      <div className="project-setup-kv">
        {rows.length > 0 && (
          <>
            <div className="project-setup-kv-head">
              <span>{t(L.envKey)}</span>
              <span>{t(L.envValue)}</span>
              <span aria-hidden="true" />
            </div>
            <div className="project-setup-kv-rows">
              {/* visible-only-ok: one Cloud environment's secrets (small bounded table) */}
              {rows.map((row, index) => {
                const stored = existing.find((item) => item.name === row.name);
                return (
                  <div className="project-setup-kv-item project-setup-secret-entry" key={row.id ?? index}>
                    <div className="project-setup-kv-row">
                      <input
                        ref={(node) => {
                          if (node && row.id && focusKeyIdRef.current === row.id) {
                            focusKeyIdRef.current = undefined;
                            focusRoute(node, "person", "new network secret row added");
                          }
                        }}
                        type="text"
                        className="project-setup-kv-input project-setup-kv-input-key"
                        aria-label={t(L.envSecretName)}
                        autoComplete="off"
                        autoCapitalize="off"
                        autoCorrect="off"
                        spellCheck={false}
                        placeholder="API_TOKEN"
                        value={row.name}
                        readOnly={stored !== undefined}
                        onPaste={(event) => {
                          if (fillDotenv(index, event.clipboardData.getData("text/plain"), true))
                            event.preventDefault();
                        }}
                        onKeyDown={(event) => {
                          if (event.key === "Enter") {
                            event.preventDefault();
                            onCommit();
                          }
                        }}
                        onChange={(event) => editRow(row.id, { name: event.target.value })}
                        onBlur={(event) => {
                          const trimmed = event.target.value.trim();
                          if (trimmed !== row.name) editRow(row.id, { name: trimmed });
                        }}
                      />
                      <input
                        type="password"
                        className="project-setup-kv-input project-setup-kv-input-value"
                        aria-label={t(L.envSecretValue)}
                        autoComplete="off"
                        autoCapitalize="off"
                        autoCorrect="off"
                        spellCheck={false}
                        placeholder={stored ? "••••••••" : "sk-..."}
                        value={row.value}
                        aria-invalid={
                          (routes && (!headerText(row.value) || secretNeedsValue(row, stored))) || undefined
                        }
                        onPaste={(event) => {
                          const text = event.clipboardData.getData("text/plain");
                          if (DOTENV_LINE_BREAK.test(text.trim()) && fillDotenv(index, text, true))
                            event.preventDefault();
                        }}
                        onKeyDown={(event) => {
                          if (event.key === "Enter") {
                            event.preventDefault();
                            onCommit();
                          }
                        }}
                        onChange={(event) => editRow(row.id, { value: event.target.value })}
                      />
                      <Button
                        type="button"
                        variant="ghost"
                        size="sm"
                        icon
                        className="project-setup-kv-action"
                        aria-label={`${t(L.envRemove)} ${row.name || t(L.envSecretName)}`}
                        onClick={() =>
                          commitSecrets(
                            rows.filter((item) => item.id !== row.id),
                            true,
                          )
                        }
                      >
                        <Icon name="xmark" />
                      </Button>
                    </div>
                  </div>
                );
              })}
            </div>
          </>
        )}
        <button
          type="button"
          className="project-setup-kv-footer-add env-add"
          data-secret-rows={rows.length}
          onClick={addSecretRow}
        >
          <Icon name="plus" className="project-setup-kv-footer-icon" />
          <span>{t(L.envAdd)}</span>
        </button>
        {routes && rows.length > 0 && (
          <div className="project-setup-secret-routes">
            {/* visible-only-ok: one Cloud environment's secret delivery routes (small bounded table) */}
            {rows.map((row, index) => {
              const stored = existing.find((item) => item.name === row.name);
              return (
                <ProjectSecretRouteRow
                  key={row.id ?? index}
                  row={row}
                  stored={stored}
                  secretLabel={rows.length > 1 ? row.name || undefined : undefined}
                  onChange={(patch) => editRow(row.id, patch)}
                />
              );
            })}
          </div>
        )}
      </div>
    </SettingsCardPart>
  );
}

function ProjectSecretRouteRow({
  row,
  stored,
  secretLabel,
  onChange,
}: {
  row: SecretDraft;
  stored?: EnvironmentSecret;
  secretLabel?: string;
  onChange(patch: Partial<SecretDraft>): void;
}) {
  const [editingHosts, setEditingHosts] = useState(false);
  const [headerOpen, setHeaderOpen] = useState(false);
  const header = row.header ?? DEFAULT_SECRET_HEADER;
  const hostsBad = !editingHosts && !hostsValid(row.hosts);
  const hostless =
    !editingHosts && !secretHosts(row.hosts).length && (stored !== undefined || row.name !== "" || row.value !== "");
  const headerProblem = headerIssue(row.header);
  const valueBad = !headerText(row.value);
  const retype = secretNeedsValue(row, stored);
  const issueKey = hostsBad
    ? L.envInvalidHosts
    : hostless
      ? L.envSecretNoHosts
      : valueBad
        ? L.envInvalidValue
        : headerProblem === "route"
          ? L.envReservedHeader
          : headerProblem
            ? L.envInvalidHeader
            : retype
              ? L.envSecretRetype
              : undefined;

  return (
    <div className="project-setup-secret-route">
      <div className="project-setup-secret-hosts">
        {secretLabel && <span className="project-setup-secret-key project-setup-mono">{secretLabel}</span>}
        <span className="project-setup-secret-label">{t(L.envSecretHosts)}</span>
        <input
          type="text"
          className="project-setup-secret-host-input"
          aria-label={t(L.envSecretHosts)}
          autoComplete="off"
          autoCapitalize="off"
          autoCorrect="off"
          spellCheck={false}
          placeholder="api.example.com"
          value={row.hosts ?? ""}
          aria-invalid={hostsBad || hostless || undefined}
          onFocus={() => setEditingHosts(true)}
          onBlur={() => setEditingHosts(false)}
          onChange={(event) => onChange({ hosts: event.target.value })}
        />
        <button
          type="button"
          className="project-setup-secret-header-toggle"
          aria-expanded={headerOpen}
          onClick={() => setHeaderOpen((open) => !open)}
        >
          <Icon
            name="chevron.forward"
            className={headerOpen ? "project-setup-secret-chevron is-open" : "project-setup-secret-chevron"}
          />
          <span>{t(L.envSecretHeader)}</span>
          <span className="project-setup-mono project-setup-secret-header-preview">
            {header.name}: {header.format}
          </span>
        </button>
      </div>
      {headerOpen && (
        <div className="project-setup-secret-header-fields">
          <label className="project-setup-secret-header-field">
            <span className="project-setup-secret-label">{t(L.envSecretHeaderName)}</span>
            <input
              type="text"
              className="project-setup-secret-subinput"
              aria-label={t(L.envSecretHeaderName)}
              placeholder={DEFAULT_SECRET_HEADER.name}
              spellCheck={false}
              value={header.name}
              onChange={(event) => onChange({ header: { ...header, name: event.target.value } })}
            />
          </label>
          <label className="project-setup-secret-header-field">
            <span className="project-setup-secret-label">{t(L.envSecretHeaderFormat)}</span>
            <input
              type="text"
              className="project-setup-secret-subinput"
              aria-label={t(L.envSecretHeaderFormat)}
              placeholder={DEFAULT_SECRET_HEADER.format}
              spellCheck={false}
              value={header.format}
              onChange={(event) => onChange({ header: { ...header, format: event.target.value } })}
            />
          </label>
        </div>
      )}
      {issueKey && <p className="project-setup-secret-error">{t(issueKey)}</p>}
    </div>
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
    const seen = new Set<string>([ROOT_DIRECTORY]);
    const out: string[] = [ROOT_DIRECTORY];
    for (let i = 0; i < stored.length; i++) {
      const dir = stored[i]!;
      if (!seen.has(dir)) {
        seen.add(dir);
        out.push(dir);
      }
    }
    for (let i = 0; i < addedDirs.length; i++) {
      const dir = addedDirs[i]!;
      if (!seen.has(dir)) {
        seen.add(dir);
        out.push(dir);
      }
    }
    return out;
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
    let activePairs: Array<{ name: string; value: string }> | undefined;
    if (directory === oldDir) {
      activePairs = [];
      for (let i = 0; i < nestedRows.length; i++) {
        const row = nestedRows[i]!;
        const trimmedName = row.name.trim();
        if (trimmedName !== "") activePairs.push({ name: trimmedName, value: row.value });
      }
    }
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
      const vars: VariableDraft[] = [];
      for (let i = 0; i < withBlank.length; i++) {
        const row = withBlank[i]!;
        if (row.name !== "" || row.value !== "") {
          vars.push({ id: row.id ?? rowId(), name: row.name, value: row.value });
        }
      }
      store.edit({ variables: vars });
    } else {
      setNestedRows(withBlank);
      const pairs: Array<{ name: string; value: string }> = [];
      for (let i = 0; i < withBlank.length; i++) {
        const row = withBlank[i]!;
        const trimmedName = row.name.trim();
        if (trimmedName !== "") pairs.push({ name: trimmedName, value: row.value });
      }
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
                        focusRoute(node, "person", "rename nested env folder");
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
                if (node && node.ownerDocument.activeElement !== node) {
                  focusRoute(node, "person", "add nested env folder");
                }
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
              <span>{directories.length === 1 ? "Add folder" : t(L.envAdd)}</span>
            </button>
          )}
        </div>
      </div>

      <div className="project-setup-kv" data-project-setup-nested-rows={directory !== ROOT_DIRECTORY ? "" : undefined}>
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
                    ref={(node) => {
                      if (!node || focusRowIdRef.current !== row.id) return;
                      focusRowIdRef.current = undefined;
                      focusRoute(node, "person", "new env variable row added");
                    }}
                    autoComplete="off"
                    autoCapitalize="off"
                    autoCorrect="off"
                    spellCheck={false}
                    placeholder="NODE_ENV"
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
                    placeholder="production"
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
                    <button type="button" className="project-setup-inline-link" onClick={() => moveToSecrets(row)}>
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

function hasOwnKeys(obj: object): boolean {
  for (const key in obj) {
    if (Object.hasOwn(obj, key)) return true;
  }
  return false;
}
