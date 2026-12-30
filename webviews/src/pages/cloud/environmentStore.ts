import {
  environmentDraft,
  droppedRoutes,
  environmentPatch,
  scriptFits,
  secretNeedsValue,
  secretRoutesSupported,
  SETUP_SCRIPT_BYTES,
  storedEnvironment,
  validateEnvironment,
  withRowIds,
  type CloudEnvironment,
  type EnvironmentClient,
  type EnvironmentDraft,
  type EnvironmentOpen,
  type EnvironmentSection,
} from "./environmentModel";

export type EnvironmentState = {
  open: boolean;
  section: EnvironmentSection;
  loading: boolean;
  saving: boolean;
  original?: CloudEnvironment;
  draft?: EnvironmentDraft;
  derivedScript?: string;
  deriving?: boolean;
  /** The suggested script's read failed; stays set across the re-reads until one answers. */
  deriveFailed?: boolean;
  error?:
    | "load"
    | "save"
    | "missing"
    | "name"
    | "names"
    | "script"
    | "file"
    | "copy"
    | "secret"
    | "retype"
    | "hosts"
    | "hostless"
    | "value"
    | "header"
    | "route"
    | "dropped"
    | "vaultDown"
    | "vaultHost"
    | "vaultText"
    | "vaultUnreadable"
    | "vaultRefused"
    | "click";
};

/** The platform's secret refusals (cmux-platform#1008), shown as the same sentence the editor's own check shows.
 *  `secret_value_required`: a value-less entry for a secret removed elsewhere since the sheet opened.
 *  `invalid_secret_route`: a header the request itself needs, a header without hosts, or a host given twice.
 *  `invalid_value`: a value or header format with a line break, control or non-ASCII character. */
const refusals: Record<string, EnvironmentState["error"]> = {
  "cloud_environment.secret_value_required": "secret",
  "cloud_environment.invalid_secret_route": "route",
  "cloud_environment.invalid_value": "value",
  // Saving a secret sent to hosts writes it to the secret store; its refusals (cmux-platform#1046). Another
  // vault.* code (one only a machine's start gives) stays the generic save error.
  "vault.unavailable": "vaultDown",
  "vault.unreachable": "vaultDown",
  "vault.upstream_failed": "vaultDown",
  "vault.not_configured": "vaultDown",
  "vault.pin_public_suffix": "vaultHost",
  "vault.secret_not_ascii": "vaultText",
  "vault.secret_unreadable": "vaultUnreadable",
  "vault.grant_refused": "vaultRefused",
  "vault.request_rejected": "vaultRefused",
  // The app saves an environment only on the person's own click (AgentPaneModel's cloud.environment gate);
  // a click another process posted is refused. Say so, instead of the generic "try again" that hides why.
  "transport.gesture_required": "click",
  "cmux.settings.user_only": "click",
};

const EMPTY_OPEN: EnvironmentOpen = {};
const EMPTY_SAVE_OPTS: { stayOpen?: boolean; silentInvalid?: boolean; silentGesture?: boolean } = {};

function findPersonalDefault(items: readonly CloudEnvironment[]): CloudEnvironment | undefined {
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.scope === "personal" && item.is_default) return item;
  }
  return undefined;
}

/** One draft for every entry point; stale reads never resurrect a closed or different editor. */
export class EnvironmentStore {
  private state: EnvironmentState = { open: false, section: "overview", loading: false, saving: false };
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private generation = 0;
  private fileGeneration = 0;
  private draftRevision = 0;
  private options: EnvironmentOpen = EMPTY_OPEN;
  constructor(private client: EnvironmentClient) {}
  getSnapshot = () => this.state;
  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };
  private notify() {
    const size = this.listeners.size;
    if (size === 0) return;
    if (size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    let snapshot = this.listenersSnapshot;
    if (snapshot === null) {
      snapshot = Array.from(this.listeners);
      this.listenersSnapshot = snapshot;
    }
    for (let i = 0; i < snapshot.length; i += 1) {
      const listener = snapshot[i]!;
      if (this.listeners.has(listener)) listener();
    }
  }
  private set(patch: Partial<EnvironmentState>) {
    // A secret value a server sends by mistake is dropped here, whichever read brought it.
    if (patch.original) patch = { ...patch, original: storedEnvironment(patch.original) };
    this.state = { ...this.state, ...patch };
    this.notify();
  }
  /**
   * Opens the editor and reads the environment. `again` (a re-read after a failed one) keeps the
   * failure until the read answers, so the sheet's quiet stretch spans its re-reads (EnvironmentSheet).
   */
  async open(options: EnvironmentOpen = EMPTY_OPEN, again = false) {
    if (this.state.saving) return;
    this.options = options;
    const generation = ++this.generation;
    const failed = again ? this.state.error : undefined;
    const nextState: EnvironmentState = {
      open: true,
      section: options.section ?? "overview",
      loading: true,
      saving: false,
    };
    if (failed) nextState.error = failed;
    this.state = nextState;
    this.notify();
    try {
      const created =
        options.create && this.client.create
          ? await this.client.create({ name: options.create.name, setup_script: null })
          : undefined;
      if (created) {
        // Made once: a retry or a later open edits it, never makes another.
        const { create: _made, ...rest } = options;
        this.options = { ...rest, environmentId: created.id };
        options.onCreated?.(created);
      }
      const environment =
        created ??
        (options.environmentId
          ? await this.client.get(options.environmentId)
          : findPersonalDefault(await this.client.list()));
      if (generation !== this.generation) return;
      if (!environment) return this.set({ loading: false, error: "missing" });
      this.set({ original: environment, draft: environmentDraft(environment), loading: false, error: undefined });
      if (environment.setup_script === null && options.repo) void this.derive();
    } catch {
      if (generation === this.generation) this.set({ loading: false, error: "load" });
    }
  }
  /**
   * Reads the environment again after a failed open. A read is asked again on its own by the sheet;
   * only a failed `create` waits for the person (`retryCreates`): asking again makes an environment.
   */
  retry = () => this.open(this.options, true);
  /** The failed open was making a new environment (`create`): its retry makes one, so the person chooses it. */
  get retryCreates(): boolean {
    return !!this.options.create && !!this.client.create;
  }
  close = () => {
    if (this.state.saving) return;
    ++this.generation;
    // In particular, never retain write-only secret values across openings.
    this.state = { open: false, section: "overview", loading: false, saving: false };
    this.notify();
  };
  section = (section: EnvironmentSection) => this.set({ section });
  edit = (patch: Partial<EnvironmentDraft>) => {
    const { draft } = this.state;
    if (!draft || this.state.saving) return;
    ++this.draftRevision;
    if (patch.secrets) patch = { ...patch, secrets: withRowIds(patch.secrets, draft.secrets) };
    if (patch.variables) patch = { ...patch, variables: withRowIds(patch.variables, draft.variables) };
    this.set({ draft: { ...draft, ...patch }, error: undefined });
  };
  error = (error: EnvironmentState["error"]) => this.set({ error });
  async derive() {
    const { original } = this.state;
    if (!original || !this.options.repo || this.state.deriving) return;
    const generation = this.generation;
    this.set({ deriving: true });
    try {
      const result = await this.client.derive({
        repo: this.options.repo,
        ref: this.options.ref,
        environment: original.id,
      });
      if (generation !== this.generation) return;
      if (!scriptFits(result.setup.script)) throw new Error("script size");
      this.set({ derivedScript: result.setup.script, deriving: false, deriveFailed: false });
    } catch {
      if (generation === this.generation) this.set({ deriving: false, deriveFailed: true });
    }
  }
  async importScript(file: Pick<File, "size" | "text">) {
    const fileGeneration = ++this.fileGeneration;
    if (file.size > SETUP_SCRIPT_BYTES) return this.error("script");
    const generation = this.generation;
    const revision = this.draftRevision;
    try {
      const script = await file.text();
      if (generation !== this.generation || fileGeneration !== this.fileGeneration || revision !== this.draftRevision)
        return;
      if (!scriptFits(script)) return this.error("script");
      this.edit({ script });
    } catch {
      if (generation === this.generation && fileGeneration === this.fileGeneration && revision === this.draftRevision)
        this.error("file");
    }
  }
  async save({
    stayOpen = false,
    silentInvalid = false,
    silentGesture = false,
  }: { stayOpen?: boolean; silentInvalid?: boolean; silentGesture?: boolean } = EMPTY_SAVE_OPTS): Promise<boolean> {
    const { original, draft, saving } = this.state;
    if (!original || !draft || saving) return false;
    const invalid = validateEnvironment(draft, { routes: secretRoutesSupported(original) });
    if (invalid) {
      if (!silentInvalid) this.error(invalid);
      return false;
    }
    if (draft.secrets.length > 0) {
      const originalByName = new Map<string, (typeof original.secrets)[number]>();
      for (let i = 0; i < original.secrets.length; i += 1) {
        const secret = original.secrets[i]!;
        if (!originalByName.has(secret.name)) originalByName.set(secret.name, secret);
      }
      let needsRetype = false;
      for (let i = 0; i < draft.secrets.length; i += 1) {
        const row = draft.secrets[i]!;
        const existing = originalByName.get(row.name);
        if (!row.value && !existing) {
          if (!silentInvalid) this.error("secret");
          return false;
        }
        if (!needsRetype && secretNeedsValue(row, existing)) {
          needsRetype = true;
        }
      }
      if (needsRetype) {
        if (!silentInvalid) this.error("retype");
        return false;
      }
    }
    const patch = environmentPatch(original, draft);
    let hasPatchKey = false;
    for (const key in patch) {
      if (Object.hasOwn(patch, key)) {
        hasPatchKey = true;
        break;
      }
    }
    if (!hasPatchKey) {
      if (!stayOpen) this.close();
      return false;
    }
    const generation = this.generation;
    const revisionAtStart = this.draftRevision;
    this.set({ saving: true, error: undefined });
    try {
      const reply = await this.client.update(original.id, patch);
      if (generation !== this.generation) return false;
      if (droppedRoutes(patch, reply).length) {
        // The service saved the value but not where it goes: it is a plain variable on the machine now. Keep
        // the sheet open on what is stored, so the person sees it and can remove it; never report success.
        // No automatic removal: a second write to a service that just misread the first is no safer.
        this.set({ saving: false, original: reply, draft: environmentDraft(reply), error: "dropped" });
        return false;
      }
      if (stayOpen) {
        let nextDraft = this.state.draft;
        if (this.draftRevision === revisionAtStart) {
          let nextSecrets = draft.secrets;
          for (let i = 0; i < draft.secrets.length; i += 1) {
            if (draft.secrets[i]!.value) {
              nextSecrets = draft.secrets.slice();
              for (let j = i; j < nextSecrets.length; j += 1) {
                const row = nextSecrets[j]!;
                if (row.value) nextSecrets[j] = { ...row, value: "" };
              }
              break;
            }
          }
          nextDraft = nextSecrets === draft.secrets ? draft : { ...draft, secrets: nextSecrets };
        }
        this.set({ saving: false, original: reply, draft: nextDraft, error: undefined });
        return true;
      }
      this.set({ saving: false });
      this.close();
      return true;
    } catch (error) {
      if (generation !== this.generation) return false;
      const code = error instanceof Object && "code" in error ? error.code : undefined;
      const mapped = (typeof code === "string" && Object.hasOwn(refusals, code) && refusals[code]) || "save";
      this.set({
        saving: false,
        error: silentGesture && mapped === "click" ? undefined : mapped,
      });
      return false;
    }
  }
}
