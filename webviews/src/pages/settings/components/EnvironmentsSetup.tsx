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
import { useCallback, useEffect, useId, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { EnvironmentNetwork, EnvironmentScript, EnvironmentValues } from "../../cloud/EnvironmentFields";
import { environmentPatch, type CloudEnvironment, type EnvironmentClient } from "../../cloud/environmentModel";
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
  // Only the newest read lands: Refresh during the read a save starts must not let the older reply overwrite it.
  const generation = useRef(0);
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
      ++reads.current;
      editor.close();
    };
  }, [editor, refresh]);
  const environments = listing.kind === "listed" ? listing.environments : [];
  const shown = selectedEnvironment(environments, picked);
  const shownId = shown?.id;
  // The editor always shows the picked environment. A save or Discard closes the store (it is the sheet's model):
  // the list is read again, so names and setup summaries follow, and the same environment opens again.
  const openId = useRef<string | undefined>(undefined);
  const editorState = useSyncExternalStore(editor.subscribe, editor.getSnapshot);
  useEffect(() => {
    if (!shownId) return;
    if (openId.current === shownId && editorState.open) return;
    const reopened = openId.current === shownId;
    openId.current = shownId;
    if (reopened) void refresh();
    void editor.open({ environmentId: shownId });
  }, [editor, editorState.open, refresh, shownId]);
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
  const locked = busy || editorState.saving;
  const scopeLabel = (row: CloudEnvironment) =>
    row.team_name ||
    t(
      row.scope === "team"
        ? "settingsPage.cloudEnvironments.scopeTeam"
        : "settingsPage.cloudEnvironments.scopePersonal",
    );
  const optionLabel = (row: CloudEnvironment) => {
    const parts = [row.name];
    if (row.is_default && row.name.trim().toLowerCase() !== "default") {
      parts.push(t("settingsPage.cloudEnvironments.default"));
    }
    parts.push(scopeLabel(row));
    return parts.join(" · ");
  };
  const { draft, original } = editorState;
  const changed = !!draft && !!original && Object.keys(environmentPatch(original, draft)).length > 0;
  return (
    <section>
      <GroupHeader title={title}>
        {draft && (
          <>
            <Button
              type="button"
              className="button"
              data-environments="discard"
              disabled={editorState.saving || !changed}
              onClick={editor.close}
            >
              {t(L.cancel)}
            </Button>
            <Button
              type="button"
              className="button"
              variant="solid"
              data-environments="save"
              disabled={editorState.saving || !changed}
              onClick={() => void editor.save()}
            >
              {t(editorState.saving ? L.envSaving : L.envSave)}
            </Button>
          </>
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
        {listing.kind === "listed" && environments.length === 0 && (
          <div className="row" data-environments-empty="">
            <span className="row-help">{t("settingsPage.cloudEnvironments.empty")}</span>
          </div>
        )}
        {listing.kind !== "unavailable" &&
          (addingName === null ? (
            <div className="row">
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title" id={pickerLabelId}>
                    {t("settingsPage.cloudEnvironments.name")}
                  </div>
                  {shown && (
                    <div className="row-help" data-environment-details="">
                      {scopeLabel(shown)}
                    </div>
                  )}
                </div>
                <div className="row-control">
                  {environments.length > 0 && (
                    <Select value={shownId ?? ""} disabled={locked} labelId={pickerLabelId} onChange={setPicked}>
                      {environments.map((row) => (
                        <option key={row.id} value={row.id}>
                          {optionLabel(row)}
                        </option>
                      ))}
                    </Select>
                  )}
                  <Button
                    type="button"
                    className="button"
                    data-environments="add"
                    disabled={locked}
                    onClick={() => setAddingName("")}
                  >
                    {t("settingsPage.cloudEnvironments.add")}
                  </Button>
                </div>
              </div>
            </div>
          ) : (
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
                    disabled={locked}
                    onClick={() => setAddingName(null)}
                  >
                    {t("settingsPage.cancel")}
                  </Button>
                  <Button
                    type="submit"
                    className="button"
                    variant="solid"
                    data-environments="create"
                    disabled={locked || !addingName.trim()}
                  >
                    {t("settingsPage.cloudEnvironments.create")}
                  </Button>
                </div>
              </div>
            </form>
          ))}
        {createFailed && (
          <div className="row row-error" data-environments-create-error="">
            {t("settingsPage.cloudEnvironments.saveFailed")}
          </div>
        )}
      </div>
      {shown && <EnvironmentEditor editor={editor} />}
    </section>
  );
}

/** One part of the picked environment: its own hairline list, as wide as every other, titled inside. */
function Part({ name, title, children }: { name: string; title: string; children: ReactNode }) {
  return (
    <div className="rows models-rows project-setup-part" data-project-setup-part={name}>
      <div className="row project-setup-part-head">
        <div className="row-title">{title}</div>
      </div>
      <div className="row project-setup-part-body">{children}</div>
    </div>
  );
}

/** The picked environment's setup fields, directly below the picker with no duplicate heading. */
function EnvironmentEditor({ editor }: { editor: EnvironmentStore }) {
  const state = useSyncExternalStore(editor.subscribe, editor.getSnapshot);
  const { readAgain, readStillTrying, deriveStillTrying } = useEnvironmentReads(editor, state);
  const { draft, original } = state;
  const strings = sheetStrings;
  return (
    <div className="project-setup-editor">
      <form
        // Variable and secret values never go into a web swap's hand-off (swapHandoff.ts).
        data-cmux-sensitive=""
        onSubmit={(event) => {
          event.preventDefault();
          void editor.save();
        }}
      >
        <fieldset className="project-setup-parts" disabled={state.saving}>
          {state.loading && !readAgain && (
            <div className="rows models-rows">
              <output className="row row-help">{t(L.loading)}</output>
            </div>
          )}
          {readStillTrying && <p className="row-help env-still-trying">{t(L.envStillLoading)}</p>}
          {state.error && !readAgain && (
            <p role="alert" className="row-error">
              {t(environmentErrorKeys[state.error])}
            </p>
          )}
          {draft && original && (
            <>
              <div className="rows models-rows project-setup-part" data-project-setup-part="overview">
                <div className="row">
                  <span className="row-main">
                    <div className="row-label">
                      <div className="row-title">{t(L.envName)}</div>
                      {original.is_default && <div className="row-help">{t(L.envDefaultLocked)}</div>}
                    </div>
                    <span className="row-control">
                      <Input
                        className="field"
                        aria-label={t(L.envName)}
                        value={draft.name}
                        readOnly={original.is_default}
                        onChange={(event) => editor.edit({ name: event.target.value })}
                      />
                    </span>
                  </span>
                </div>
              </div>
              <Part name="script" title={t(L.envScript)}>
                <EnvironmentScript
                  state={state}
                  store={editor}
                  strings={strings}
                  deriveStillTrying={deriveStillTrying}
                />
              </Part>
              <Part name="variables" title={t(L.envVariables)}>
                <EnvironmentValues draft={draft} store={editor} strings={strings} secrets={false} />
              </Part>
              <Part name="secrets" title={t(L.envSecrets)}>
                <EnvironmentValues draft={draft} store={editor} strings={strings} secrets />
              </Part>
              <Part name="network" title={t(L.envNetwork)}>
                <EnvironmentNetwork draft={draft} store={editor} strings={strings} />
              </Part>
            </>
          )}
        </fieldset>
      </form>
    </div>
  );
}
