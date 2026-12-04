// Settings > Cloud > Project & Setup: where a person sets up how their Cloud machines start. The account's Cloud
// environments on the left, the Default first; the one picked on the right with everything a new machine
// starts with, on one page: its name, setup script, environment variables (Key and Value boxes; ⌘V a .env
// fills them), network secrets (sent only to their hosts, in a request header, by the vault's edge: the
// machine never holds the value) and network access. The fields are the composer's Environment editor's
// (pages/cloud/EnvironmentFields.tsx) over the same EnvironmentStore, so both save the same way.
//
// Signed out, the page draws only the sign-in prompt and asks for nothing: variables and secrets belong to an
// account, so none is read or written before the app knows whose they are (projectSetup.ts). The app refuses
// the requests anyway while signed out (CloudEnvironmentRunner's `cloud_disabled`).
//
// Every request goes through `cmux.settings.cloud_environment` to the platform's `/v1/cloud-environments`, as
// the composer's do (#47676). The list is read when the page opens, on Refresh and after each save; it does not
// poll.
import { useCallback, useEffect, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import {
  EnvironmentName,
  EnvironmentNetwork,
  EnvironmentScript,
  EnvironmentValues,
} from "../../cloud/EnvironmentFields";
import type { CloudEnvironment, EnvironmentClient } from "../../cloud/environmentModel";
import { EnvironmentStore } from "../../cloud/environmentStore";
import { environmentErrorKeys, useEnvironmentReads } from "../../cloud/environmentView";
import { L } from "../../cloud/strings";
import type { Strings } from "../../shared/i18n";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useSettingsSelector, useStore } from "../context";
import type { SettingsState, SettingsStore } from "../store";
import { locale, t } from "../strings";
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

export function CloudEnvironmentsCard() {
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
    <section className="group project-setup" data-card="cloudEnvironments" data-access={access}>
      <h3 className="group-title">{t("settingsPage.projectSetup.title")}</h3>
      <p className="row-help">{t("settingsPage.cloudEnvironments.intro")}</p>
      {access === "checking" && (
        <div className="row">
          <output className="row-help">{t("settingsPage.cloudEnvironments.loading")}</output>
        </div>
      )}
      {access === "signIn" && <SignInPrompt />}
      {/* Mounted only once signed in: leaving it (a sign-out) closes the editor, which drops every value typed. */}
      {access === "open" && <ProjectSetup />}
    </section>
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
          <span className="row-help">{t("settingsPage.cloudEnvironments.unavailable")}</span>
          {cmux?.note && <span className="row-help">{cmux.note}</span>}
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

function ProjectSetup() {
  const store = useStore();
  const [client] = useState(() => settingsEnvironmentClient(store));
  const [editor] = useState(() => new EnvironmentStore(client));
  const [listing, setListing] = useState<Listing>({ kind: "loading" });
  const [picked, setPicked] = useState<string | null>(null);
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
      // Cloud is off by policy, or the app is signed out: the page explains instead of listing.
      next = failureCode(failure) === "cloud_disabled" ? { kind: "unavailable" } : { kind: "failed" };
    }
    if (mine === generation.current) setListing(next);
  }, [client]);
  useEffect(() => {
    void refresh();
    const reads = generation;
    // Leaving the page (or signing out) closes the editor: typed secret values are never kept, and a list read
    // still in flight lands nowhere.
    return () => {
      ++reads.current;
      editor.close();
    };
  }, [editor, refresh]);
  const environments = listing.kind === "listed" ? listing.environments : [];
  const shown = selectedEnvironment(environments, picked);
  const shownId = shown?.id;
  // The editor always shows the picked environment. A save closes the store (it is the sheet's model): the page
  // reads the list again, so names and setup summaries follow, and opens the same environment again.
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
  // Cloud is off by policy, or the app refused (signed out elsewhere): one line, and Refresh asks again.
  if (listing.kind === "unavailable") {
    return (
      <>
        <div className="row" data-environments-unavailable="">
          <span className="row-help">{t("settingsPage.cloudEnvironments.unavailable")}</span>
        </div>
        <RefreshButton busy={busy} onRefresh={() => void run(refresh)} />
      </>
    );
  }
  return (
    <div className="project-setup-layout">
      <nav className="project-setup-list" aria-label={t("settingsPage.projectSetup.title")}>
        <div className="rows">
          {listing.kind === "loading" && (
            <div className="row">
              <output className="row-help">{t("settingsPage.cloudEnvironments.loading")}</output>
            </div>
          )}
          {listing.kind === "listed" && environments.length === 0 && (
            <div className="row" data-environments-empty="">
              <span className="row-help">{t("settingsPage.cloudEnvironments.empty")}</span>
            </div>
          )}
          {environments.map((row) => (
            <EnvironmentRow
              key={row.id}
              row={row}
              selected={row.id === shownId}
              busy={busy || editorState.saving}
              onPick={() => setPicked(row.id)}
            />
          ))}
        </div>
        {listing.kind === "failed" && (
          <div className="row-error" data-environments-error="">
            {t("settingsPage.cloudEnvironments.loadFailed")}
          </div>
        )}
        {createFailed && (
          <div className="row-error" data-environments-create-error="">
            {t("settingsPage.cloudEnvironments.saveFailed")}
          </div>
        )}
        <AddEnvironment
          busy={busy || editorState.saving}
          onCreate={(name) =>
            run(async () => {
              setCreateFailed(false);
              try {
                // Made once, by this click; the page then lists it and opens it like any other.
                const created = await client.create!({ name, setup_script: null });
                setPicked(created.id);
                await refresh();
              } catch {
                setCreateFailed(true);
                throw new Error("create failed");
              }
            })
          }
        />
        <RefreshButton busy={busy} onRefresh={() => void run(refresh)} />
      </nav>
      {shown && <EnvironmentEditor editor={editor} />}
    </div>
  );
}

function RefreshButton({ busy, onRefresh }: { busy: boolean; onRefresh: () => void }) {
  return (
    <div className="host-footer">
      <Button type="button" className="button" data-environments="refresh" disabled={busy} onClick={onRefresh}>
        {t("settingsPage.cloudEnvironments.refresh")}
      </Button>
    </div>
  );
}

/** The picked environment, every part on one page. */
function EnvironmentEditor({ editor }: { editor: EnvironmentStore }) {
  const state = useSyncExternalStore(editor.subscribe, editor.getSnapshot);
  const { readAgain, readStillTrying, deriveStillTrying } = useEnvironmentReads(editor, state);
  const { draft, original } = state;
  const strings = sheetStrings;
  // The name row labels itself; every other part gets its title.
  const part = (key: string | null, children: ReactNode, name: string) => (
    <section className="project-setup-part" data-project-setup-part={name}>
      {key && <h4 className="project-setup-part-title">{t(key)}</h4>}
      {children}
    </section>
  );
  return (
    <form
      className="project-setup-editor"
      // Variable and secret values never go into a web swap's hand-off (swapHandoff.ts).
      data-cmux-sensitive=""
      onSubmit={(event) => {
        event.preventDefault();
        void editor.save();
      }}
    >
      <fieldset className="env-body" disabled={state.saving}>
        {state.loading && !readAgain && <output className="row-help">{t(L.loading)}</output>}
        {readStillTrying && <p className="env-note env-still-trying">{t(L.envStillLoading)}</p>}
        {draft && original && (
          <>
            {part(
              null,
              <EnvironmentName draft={draft} original={original} store={editor} strings={strings} />,
              "overview",
            )}
            {part(
              L.envScript,
              <EnvironmentScript
                state={state}
                store={editor}
                strings={strings}
                deriveStillTrying={deriveStillTrying}
              />,
              "script",
            )}
            {part(
              L.envVariables,
              <EnvironmentValues draft={draft} store={editor} strings={strings} secrets={false} />,
              "variables",
            )}
            {part(
              L.envSecrets,
              <EnvironmentValues draft={draft} store={editor} strings={strings} secrets />,
              "secrets",
            )}
            {part(null, <EnvironmentNetwork draft={draft} store={editor} strings={strings} />, "network")}
          </>
        )}
        {state.error && !readAgain && (
          <p role="alert" className="env-error">
            {t(environmentErrorKeys[state.error])}
          </p>
        )}
      </fieldset>
      {draft && (
        <footer className="host-actions project-setup-actions">
          {/* Discard reads the environment again: what is stored comes back, and typed values are dropped. */}
          <Button type="button" className="button" disabled={state.saving} onClick={editor.close}>
            {t(L.cancel)}
          </Button>
          <Button type="submit" className="button" variant="solid" data-environments="save" disabled={state.saving}>
            {t(state.saving ? L.envSaving : L.envSave)}
          </Button>
        </footer>
      )}
    </form>
  );
}

function EnvironmentRow({
  row,
  selected,
  busy,
  onPick,
}: {
  row: CloudEnvironment;
  selected: boolean;
  busy: boolean;
  onPick: () => void;
}) {
  const details = [
    t(
      row.scope === "team"
        ? "settingsPage.cloudEnvironments.scopeTeam"
        : "settingsPage.cloudEnvironments.scopePersonal",
    ),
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
      className="row project-setup-row"
      aria-current={selected ? "true" : undefined}
      disabled={busy}
      data-environment={row.id}
      data-environment-default={row.is_default ? "" : undefined}
      onClick={onPick}
    >
      <span className="row-label">
        <span className="row-title">
          {row.name}
          {row.is_default && (
            <span className="row-help" data-environment-badge="default">
              {" · "}
              {t("settingsPage.cloudEnvironments.default")}
            </span>
          )}
        </span>
        <span className="row-help" data-environment-details="">
          {details.join(" · ")}
        </span>
      </span>
    </Button>
  );
}

/** New environment: a name, then the page opens it. */
function AddEnvironment({ busy, onCreate }: { busy: boolean; onCreate: (name: string) => Promise<void> }) {
  const [name, setName] = useState<string | null>(null);
  if (name === null) {
    return (
      <div className="host-footer">
        <Button type="button" className="button" data-environments="add" disabled={busy} onClick={() => setName("")}>
          {t("settingsPage.cloudEnvironments.add")}
        </Button>
      </div>
    );
  }
  const create = async () => {
    const trimmed = name.trim();
    if (!trimmed) return;
    try {
      await onCreate(trimmed);
      setName(null);
    } catch {
      // The name stays in the field; the page says the create failed.
    }
  };
  return (
    <form
      className="host-form"
      data-environments-form="new"
      data-cmux-sensitive=""
      onSubmit={(event) => {
        event.preventDefault();
        void create();
      }}
    >
      <label className="host-field">
        <span className="row-help">{t("settingsPage.cloudEnvironments.name")}</span>
        <Input
          className="field"
          data-environment-field="name"
          aria-label={t("settingsPage.cloudEnvironments.name")}
          maxLength={80}
          value={name}
          onChange={(e) => setName(e.target.value)}
        />
      </label>
      <div className="host-actions">
        <Button type="submit" className="button" data-environments="create" disabled={busy || !name.trim()}>
          {t("settingsPage.cloudEnvironments.create")}
        </Button>
        <Button
          type="button"
          className="button"
          data-environments="cancel"
          disabled={busy}
          onClick={() => setName(null)}
        >
          {t("settingsPage.cancel")}
        </Button>
      </div>
    </form>
  );
}
