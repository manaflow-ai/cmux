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
import { useCallback, useEffect, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { EnvironmentNetwork, EnvironmentScript, EnvironmentValues } from "../../cloud/EnvironmentFields";
import { environmentPatch, type CloudEnvironment, type EnvironmentClient } from "../../cloud/environmentModel";
import { EnvironmentStore } from "../../cloud/environmentStore";
import { environmentErrorKeys, useEnvironmentReads } from "../../cloud/environmentView";
import { L } from "../../cloud/strings";
import type { Strings } from "../../shared/i18n";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useCardMemory, useSettingsSelector, useStore } from "../context";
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
const LOADING: Listing = { kind: "loading" };
/** The active team's name (Settings > Accounts > Active Team), which a team's environments belong to. */
const activeTeamOf = (state: SettingsState) => state.accounts?.teams?.options.find((option) => option.active)?.name;

/** What a person calls an environment. Each scope's Default is named for whose it is, Personal or the team's
 *  name (else "Team"), not "Default": both are named Default on the platform, and "Default · Default" twice told
 *  them apart only by a small Personal/Team line (Settings audit, Leo 2026-12-08). Any other keeps its name. */
export function environmentTitle(environment: CloudEnvironment, teamName: string | null | undefined): string {
  if (!environment.is_default) return environment.name;
  if (environment.scope !== "team") return t("settingsPage.cloudEnvironments.scopePersonal");
  const personal = t("settingsPage.cloudEnvironments.scopePersonal");
  return teamName && teamName !== personal ? teamName : t("settingsPage.cloudEnvironments.scopeTeam");
}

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
  const [client] = useState(() => settingsEnvironmentClient(store));
  const [editor] = useState(() => new EnvironmentStore(client));
  // The list a visit before showed draws at once (names, setup scripts and plain variables; a secret
  // never carries its value). The editor opens only once this visit's own list answers, and reads its
  // environment again, so it never starts from a remembered one.
  const [listed, setListing] = useCardMemory<Listing>("cloudEnvironments");
  const listing = listed ?? LOADING;
  const [fresh, setFresh] = useState(false);
  const [picked, setPicked] = useState<string | null>(focus);
  // A link that names another environment while the page is open (the composer's Open Projects & Setup again).
  const [linked, setLinked] = useState(focus);
  if (focus !== linked) {
    setLinked(focus);
    if (focus) setPicked(focus);
  }
  const [busy, setBusy] = useState(false);
  const [createFailed, setCreateFailed] = useState(false);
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
    if (mine === generation.current) {
      setListing(next);
      setFresh(true);
    }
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
    if (!shownId || !fresh) return;
    if (openId.current === shownId && editorState.open) return;
    const reopened = openId.current === shownId;
    openId.current = shownId;
    if (reopened) void refresh();
    void editor.open({ environmentId: shownId });
  }, [editor, editorState.open, refresh, shownId, fresh]);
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
  const refreshLabel = t("settingsPage.cloudEnvironments.refresh");
  const locked = busy || editorState.saving;
  const teamName = useSettingsSelector(activeTeamOf);
  return (
    <>
      <section>
        <GroupHeader title={title} help={t("settingsPage.cloudEnvironments.intro")}>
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
        <div className="rows models-rows models-connections project-setup-list">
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
          {/* An account has a handful of environments; the list is drawn whole. */}
          {environments.map((row) => (
            <EnvironmentRow
              key={row.id}
              row={row}
              teamName={teamName}
              selected={row.id === shownId}
              busy={locked}
              onPick={() => setPicked(row.id)}
            />
          ))}
          {createFailed && (
            <div className="row row-error" data-environments-create-error="">
              {t("settingsPage.cloudEnvironments.saveFailed")}
            </div>
          )}
          {listing.kind !== "unavailable" && <AddEnvironment busy={locked} onCreate={create} />}
        </div>
      </section>
      {shown && <EnvironmentEditor editor={editor} teamName={teamName} />}
    </>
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

/** The picked environment, every part on one page; its name heads it, Discard and Save beside it. */
function EnvironmentEditor({ editor, teamName }: { editor: EnvironmentStore; teamName: string | null | undefined }) {
  const state = useSyncExternalStore(editor.subscribe, editor.getSnapshot);
  const { readAgain, readStillTrying, deriveStillTrying } = useEnvironmentReads(editor, state);
  const { draft, original } = state;
  const strings = sheetStrings;
  const changed = !!draft && !!original && Object.keys(environmentPatch(original, draft)).length > 0;
  return (
    <section className="project-setup-editor">
      <form
        // Variable and secret values never go into a web swap's hand-off (swapHandoff.ts).
        data-cmux-sensitive=""
        onSubmit={(event) => {
          event.preventDefault();
          void editor.save();
        }}
      >
        {/* Just the name: the list above already says whose it is and that it is a Default. */}
        <GroupHeader
          title={original?.is_default ? environmentTitle(original, teamName) : draft?.name || original?.name || ""}
        >
          {draft && (
            <>
              {/* Discard reads the environment again: what is stored comes back, and typed values are dropped. */}
              <Button
                type="button"
                className="button"
                data-environments="discard"
                disabled={state.saving || !changed}
                onClick={editor.close}
              >
                {t(L.cancel)}
              </Button>
              <Button
                type="submit"
                className="button"
                variant="solid"
                data-environments="save"
                disabled={state.saving || !changed}
              >
                {t(state.saving ? L.envSaving : L.envSave)}
              </Button>
            </>
          )}
        </GroupHeader>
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
              {/* A Default can't be renamed or archived: no Name row, rather than a locked field saying so. */}
              {!original.is_default && (
                <div className="rows models-rows project-setup-part" data-project-setup-part="overview">
                  <div className="row">
                    <span className="row-main">
                      <div className="row-label">
                        <div className="row-title">{t(L.envName)}</div>
                      </div>
                      <span className="row-control">
                        <Input
                          className="field"
                          aria-label={t(L.envName)}
                          value={draft.name}
                          onChange={(event) => editor.edit({ name: event.target.value })}
                        />
                      </span>
                    </span>
                  </div>
                </div>
              )}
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
    </section>
  );
}

function EnvironmentRow({
  row,
  teamName,
  selected,
  busy,
  onPick,
}: {
  row: CloudEnvironment;
  teamName: string | null | undefined;
  selected: boolean;
  busy: boolean;
  onPick: () => void;
}) {
  // A Default's title already says whose it is; any other says it here.
  const details = [
    ...(row.is_default
      ? []
      : [
          t(
            row.scope === "team"
              ? "settingsPage.cloudEnvironments.scopeTeam"
              : "settingsPage.cloudEnvironments.scopePersonal",
          ),
        ]),
    t(
      row.setup_script === null
        ? "settingsPage.cloudEnvironments.setupDerived"
        : "settingsPage.cloudEnvironments.setupCustom",
    ),
  ];
  return (
    <Button
      bare
      type="button"
      className="row models-connection project-setup-row"
      aria-current={selected ? "true" : undefined}
      disabled={busy}
      data-environment={row.id}
      data-environment-default={row.is_default ? "" : undefined}
      onClick={onPick}
    >
      <span className="row-main">
        <span className="row-label">
          <span className="row-title">
            {environmentTitle(row, teamName)}
            {row.is_default && (
              <span className="badge project-setup-badge" data-environment-badge="default">
                {t("settingsPage.cloudEnvironments.default")}
              </span>
            )}
          </span>
          <span className="row-help" data-environment-details="">
            {details.join(" · ")}
          </span>
        </span>
        <span className="row-control project-setup-check" aria-hidden="true">
          {selected && <Icon name="check" />}
        </span>
      </span>
    </Button>
  );
}

/** Add environment: the list's last row; a name in place, then it is listed and opened. */
function AddEnvironment({ busy, onCreate }: { busy: boolean; onCreate: (name: string) => Promise<void> }) {
  const [name, setName] = useState<string | null>(null);
  if (name === null) {
    return (
      <Button
        variant="ghost"
        className="row models-add"
        data-environments="add"
        disabled={busy}
        onClick={() => setName("")}
      >
        <span className="row-main">
          <span className="models-add-mark" aria-hidden="true">
            <Icon name="plus" />
          </span>
          <span className="row-title">{t("settingsPage.cloudEnvironments.add")}</span>
        </span>
      </Button>
    );
  }
  const create = async () => {
    const trimmed = name.trim();
    if (!trimmed) return;
    try {
      await onCreate(trimmed);
      setName(null);
    } catch {
      // The name stays in the field; the list says the create failed.
    }
  };
  return (
    <form
      className="row"
      data-environments-form="new"
      data-cmux-sensitive=""
      onSubmit={(event) => {
        event.preventDefault();
        void create();
      }}
    >
      <div className="row-main">
        <Input
          className="field project-setup-new-name"
          data-environment-field="name"
          aria-label={t("settingsPage.cloudEnvironments.name")}
          placeholder={t("settingsPage.cloudEnvironments.name")}
          maxLength={80}
          value={name}
          onChange={(e) => setName(e.target.value)}
        />
        <div className="row-control">
          <Button
            type="button"
            className="button"
            data-environments="cancel"
            disabled={busy}
            onClick={() => setName(null)}
          >
            {t("settingsPage.cancel")}
          </Button>
          <Button
            type="submit"
            className="button"
            variant="solid"
            data-environments="create"
            disabled={busy || !name.trim()}
          >
            {t("settingsPage.cloudEnvironments.create")}
          </Button>
        </div>
      </div>
    </form>
  );
}
