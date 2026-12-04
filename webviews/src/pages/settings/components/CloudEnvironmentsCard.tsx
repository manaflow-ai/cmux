import { useCallback, useEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { Select } from "../../../ui/Select";
import { useStore } from "../context";
import { Icon } from "../icons";
import type { CloudEnvironmentRow, CloudEnvironmentsRun, CloudEnvironmentsState } from "../ops";
import { t } from "../strings";
import { STATUS } from "./cloudEnvironmentStatus";
import {
  addRun,
  editorStore,
  editRun,
  hostList,
  keyShaped,
  setsUpOnStart,
  variableValue,
  type DraftVariable,
  type EnvironmentDraft,
  type SaveProblem,
} from "./cloudEnvironmentRun";
import { parseDotenv, pasteVariables } from "./dotenv";
import { GroupHeader } from "./GroupHeader";
import { SettingsErrorRow } from "./SettingsErrorRow";
import { EmptyCallout } from "./EmptyCallout";

const FAILURE = {
  refresh: "settingsPage.cloudEnvironments.loadFailed",
  save: "settingsPage.cloudEnvironments.saveFailed",
  build: "settingsPage.cloudEnvironments.buildFailed",
  delete: "settingsPage.cloudEnvironments.deleteFailed",
};

export function CloudEnvironmentsCard() {
  const store = useStore();
  const [state, setState] = useState<CloudEnvironmentsState | null>(null);
  const [failure, setFailure] = useState<CloudEnvironmentsRun["action"] | null>(null);
  /** The server's own sentence for a refused Save, Build or Delete; shown after the card's words. */
  const [reason, setReason] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [unsupported, setUnsupported] = useState(false);
  const [adding, setAdding] = useState(false);
  const inFlight = useRef(false);
  const run = useCallback(
    async (gesture: CloudEnvironmentsRun) => {
      if (inFlight.current) return false;
      inFlight.current = true;
      setBusy(true);
      setFailure(null);
      setReason(null);
      try {
        const result = await store.runEnvironments(gesture);
        if (result.state) setState(result.state);
        setUnsupported(result.unsupported);
        if (result.failed) setFailure(gesture.action);
        setReason(result.reason ?? null);
        return !result.failed && !result.unsupported;
      } finally {
        inFlight.current = false;
        setBusy(false);
      }
    },
    [store],
  );
  useEffect(() => {
    void run({ action: "refresh" });
  }, [run]);
  const refresh = () => void run({ action: "refresh" });
  const loading = state === null && !failure && !unsupported;
  const available = state?.available === true && !unsupported;
  const refreshLabel = t("settingsPage.cloudEnvironments.refresh");
  return (
    <section className="group" data-card="cloudEnvironments" aria-busy={busy || loading}>
      <GroupHeader title={t("settingsPage.cloudEnvironments.title")} help={t("settingsPage.cloudEnvironments.help")}>
        {available && (
          <>
            {!failure && (
              <Button
                icon
                variant="ghost"
                data-environments="refresh"
                disabled={busy}
                onClick={refresh}
                aria-label={refreshLabel}
                title={refreshLabel}
              >
                <Icon name="reset" />
              </Button>
            )}
            <Button variant="ghost" data-environments="add" disabled={busy || adding} onClick={() => setAdding(true)}>
              {t("settingsPage.cloudEnvironments.add")}
            </Button>
          </>
        )}
      </GroupHeader>
      <div className="rows models-rows">
        {loading && <output className="row row-help">{t("settingsPage.cloudEnvironments.loading")}</output>}
        {unsupported && (
          <div className="row row-callout" data-environments-unsupported="">
            <EmptyCallout icon="cloud" body={t("settingsPage.cloudEnvironments.unsupported")} />
          </div>
        )}
        {state && !available && !unsupported && !failure && (
          <div className="row row-callout" data-environments-unavailable="">
            <EmptyCallout
              icon="cloud"
              body={t("settingsPage.cloudEnvironments.unavailable")}
              hint="Prebuild repositories and scripts so new Cloud machines start ready."
            />
          </div>
        )}
        {failure && (
          <SettingsErrorRow
            message={reason ? `${t(FAILURE[failure])} ${reason}` : t(FAILURE[failure])}
            retry={failure === "refresh" && !busy ? refresh : undefined}
          />
        )}
        {available && !failure && state.environments.length === 0 && !adding && (
          <div className="row row-callout" data-environments-empty="">
            <EmptyCallout icon="cloud" body={t("settingsPage.cloudEnvironments.empty")} />
          </div>
        )}
        {available && state.environments.map((row) => <EnvironmentRow key={row.id} row={row} busy={busy} run={run} />)}
        {available && adding && (
          <div className="row">
            <EnvironmentForm
              busy={busy}
              onSave={async (draft) => {
                const gesture = addRun(draft);
                if ("problem" in gesture) return gesture;
                if (await run(gesture)) setAdding(false);
              }}
              onCancel={() => setAdding(false)}
            />
          </div>
        )}
      </div>
    </section>
  );
}

type Run = (gesture: CloudEnvironmentsRun) => Promise<boolean>;

function EnvironmentRow({ row, busy, run }: { row: CloudEnvironmentRow; busy: boolean; run: Run }) {
  // Nothing to build without a repository: its setup runs on each new machine, so the row says so and has no Build.
  const onStart = setsUpOnStart(row);
  const status = STATUS[onStart ? "on_start" : row.status];
  // The row as Edit opened it: Save sends only what the person changed from this, so a refresh
  // that brings a teammate's edit in while the form is open never sends the old values back.
  const [editing, setEditing] = useState<CloudEnvironmentRow | null>(null);
  return (
    <div className="row" data-environment={row.id}>
      <div className="row-main">
        <span className="row-label">
          <span className="row-title">{row.name}</span>
          <span className="row-help" data-environment-status={row.status}>
            {" "}
            {status ? t(status) : row.status}
            {row.repo ? ` · ${row.repo}` : ""}
          </span>
          {row.error && <span className="row-help"> {row.error}</span>}
          {row.log_tail && (
            <details data-environment-log="">
              <summary>{t("settingsPage.cloudEnvironments.logTail")}</summary>
              <pre>{row.log_tail}</pre>
            </details>
          )}
        </span>
        <span className="row-control">
          <Button
            type="button"
            className="button"
            data-environment-action="edit"
            disabled={busy || editing !== null}
            onClick={() => setEditing(row)}
          >
            {t("settingsPage.cloudEnvironments.edit")}
          </Button>
          {!onStart && (
            <Button
              type="button"
              className="button"
              data-environment-action="build"
              disabled={busy || row.status === "building" || row.status === "ready"}
              onClick={() => void run({ action: "build", id: row.id })}
            >
              {t("settingsPage.cloudEnvironments.build")}
            </Button>
          )}
          <Button
            type="button"
            className="button"
            data-environment-action="delete"
            disabled={busy || row.status === "building"}
            onClick={() => void run({ action: "delete", id: row.id })}
          >
            {t("settingsPage.cloudEnvironments.delete")}
          </Button>
        </span>
      </div>
      {editing !== null && (
        <EnvironmentForm
          row={editing}
          busy={busy}
          onSave={async (draft) => {
            const gesture = editRun(editing, draft);
            if ("problem" in gesture) return gesture;
            if (await run(gesture)) setEditing(null);
          }}
          onCancel={() => setEditing(null)}
        />
      )}
    </div>
  );
}

const PROBLEM: Record<SaveProblem["problem"], string> = {
  secretValue: "settingsPage.cloudEnvironments.problem.secretValue",
  secretHost: "settingsPage.cloudEnvironments.problem.secretHost",
  keyShaped: "settingsPage.cloudEnvironments.problem.keyShaped",
};

type Secret = Extract<DraftVariable, { secret: string }>;

/** The Add and Edit form: name, repository, the setup script on its own lines, and the variables. On an environment of
 * the composer's store (every new one) a secret is a value sent only to its hosts, as the composer's Environment editor
 * keeps it; on an older CloudDO environment it names a vault item. */
export function EnvironmentForm({
  row,
  busy,
  onSave,
  onCancel,
}: {
  row?: CloudEnvironmentRow;
  busy: boolean;
  /** Answers why the Save can't go yet (nothing was sent), or nothing. */
  onSave: (draft: EnvironmentDraft) => void | SaveProblem | Promise<void | SaveProblem>;
  onCancel: () => void;
}) {
  const [name, setName] = useState(row?.name ?? "");
  const [repo, setRepo] = useState(row?.repo ?? "");
  const [setup, setSetup] = useState(row?.setup_script ?? "");
  const [env, setEnv] = useState<DraftVariable[]>(row?.env ?? []);
  const [problem, setProblem] = useState<SaveProblem | null>(null);
  // The hosts field's text as typed (a trailing comma stays while typing); the variable keeps the parsed list.
  const [hostText, setHostText] = useState<Record<number, string>>({});
  const vaultItems = !editorStore(row?.id);
  const storedSecret = (variable: DraftVariable) =>
    "secret" in variable && (row?.env ?? []).some((old) => "secret" in old && old.name === variable.name);
  const setVariable = (index: number, next: DraftVariable) => {
    setProblem(null);
    setEnv((rows) => rows.map((variable, at) => (at === index ? next : variable)));
  };
  const kinds = [
    { value: "value", label: t("settingsPage.cloudEnvironments.variableValue") },
    { value: "secret", label: t("settingsPage.cloudEnvironments.variableSecret") },
  ];
  /** A kind switch keeps what was typed: a value becomes the new secret's value, a new secret's value a value. */
  const switchKind = (variable: DraftVariable, kind: string): DraftVariable => {
    if (vaultItems)
      return kind === "secret"
        ? { name: variable.name, secret: variableValue(variable) }
        : { name: variable.name, value: variableValue(variable) };
    if (kind === "secret")
      return "secret" in variable
        ? variable
        : { name: variable.name, secret: variable.name, hosts: [], typed: variable.value };
    return "secret" in variable ? { name: variable.name, value: variable.typed ?? "" } : variable;
  };
  const save = async () => {
    const answer = await onSave({
      name: name.trim(),
      repo: repo.trim(),
      setup_script: setup,
      env: env.map((variable) =>
        "secret" in variable && !vaultItems
          ? { ...variable, name: variable.name.trim(), secret: variable.name.trim() }
          : { ...variable, name: variable.name.trim() },
      ),
    });
    setProblem(answer ?? null);
  };
  return (
    <div className="host-form environment-form" data-environments-form={row?.id ?? "new"} data-cmux-sensitive="">
      <label className="host-field">
        <span className="row-help">{t("settingsPage.cloudEnvironments.name")}</span>
        <Input
          className="field"
          data-environment-field="name"
          aria-label={t("settingsPage.cloudEnvironments.name")}
          value={name}
          onChange={(e) => setName(e.target.value)}
        />
      </label>
      <label className="host-field">
        <span className="row-help">{t("settingsPage.cloudEnvironments.repo")}</span>
        <Input
          className="field"
          data-environment-field="repo"
          aria-label={t("settingsPage.cloudEnvironments.repo")}
          placeholder="owner/name"
          value={repo}
          onChange={(e) => setRepo(e.target.value)}
        />
      </label>
      <label className="environment-field">
        <span className="row-help">{t("settingsPage.cloudEnvironments.setup")}</span>
        <textarea
          className="field environment-script font-mono"
          data-environment-field="setup"
          aria-label={t("settingsPage.cloudEnvironments.setup")}
          placeholder="bun install"
          rows={4}
          spellCheck={false}
          value={setup}
          onChange={(e) => setSetup(e.target.value)}
        />
      </label>
      <div className="environment-field" data-environment-variables="">
        <span className="row-help">{t("settingsPage.cloudEnvironments.variables")}</span>
        {env.map((variable, index) => {
          const secret = "secret" in variable;
          const stored = !vaultItems && storedSecret(variable);
          return (
            <div
              className="environment-variable"
              data-environment-variable={index}
              data-variable-kind={secret ? "secret" : "value"}
              key={index}
            >
              <Input
                className="field font-mono"
                data-variable-field="name"
                aria-label={t("settingsPage.cloudEnvironments.name")}
                placeholder="NAME"
                value={variable.name}
                // A stored secret's name is its identity in the store: remove it and add another to rename it.
                readOnly={stored}
                onChange={(e) => setVariable(index, { ...variable, name: e.target.value })}
                onPaste={(e) => {
                  // A pasted .env fills one row per KEY=value, as Vercel's Environment Variables page does. A key's
                  // name becomes a secret holding the pasted value, waiting for the host it is sent to.
                  const pairs = parseDotenv(e.clipboardData.getData("text/plain"));
                  if (!pairs) return;
                  e.preventDefault();
                  setProblem(null);
                  setHostText({});
                  setEnv((rows) =>
                    pasteVariables(rows, index, pairs).map((pasted): DraftVariable =>
                      !vaultItems &&
                      "value" in pasted &&
                      !("secret" in pasted) &&
                      keyShaped(pasted.name) &&
                      !rows.includes(pasted as DraftVariable)
                        ? { name: pasted.name, secret: pasted.name, hosts: [], typed: pasted.value }
                        : pasted,
                    ),
                  );
                }}
              />
              <Select
                className="environment-variable-kind"
                buttonClassName="ui-btn"
                label={t("settingsPage.cloudEnvironments.variables")}
                value={secret ? "secret" : "value"}
                options={kinds}
                closeOnPick
                onChange={(kind) => setVariable(index, switchKind(variable, kind))}
              />
              {secret && !vaultItems ? (
                <Input
                  className="field font-mono"
                  type="password"
                  autoComplete="off"
                  data-variable-field="value"
                  aria-label={t("settingsPage.cloudEnvironments.variableSecret")}
                  // The stored value is never read back: an empty field keeps it.
                  placeholder={stored ? t("settingsPage.cloudEnvironments.secretKept") : ""}
                  value={(variable as Secret).typed ?? ""}
                  onChange={(e) => setVariable(index, { ...(variable as Secret), typed: e.target.value })}
                />
              ) : (
                <Input
                  className="field font-mono"
                  data-variable-field="value"
                  aria-label={
                    secret
                      ? t("settingsPage.cloudEnvironments.variableSecret")
                      : t("settingsPage.cloudEnvironments.variableValue")
                  }
                  placeholder={secret ? "openai" : ""}
                  value={variableValue(variable)}
                  onChange={(e) =>
                    setVariable(
                      index,
                      secret
                        ? { name: variable.name, secret: e.target.value }
                        : { name: variable.name, value: e.target.value },
                    )
                  }
                />
              )}
              <Button
                type="button"
                className="button"
                data-variable-action="remove"
                onClick={() => {
                  setProblem(null);
                  setEnv((rows) => rows.filter((_, at) => at !== index));
                  setHostText({});
                }}
              >
                {t("settingsPage.remove")}
              </Button>
              {secret && !vaultItems && (
                <Input
                  className="field font-mono environment-variable-hosts"
                  data-variable-field="hosts"
                  aria-label={t("settingsPage.cloudEnvironments.secretHosts")}
                  title={t("settingsPage.cloudEnvironments.secretHosts")}
                  placeholder={`${t("settingsPage.cloudEnvironments.secretHosts")}: api.openai.com`}
                  value={hostText[index] ?? ((variable as Secret).hosts ?? []).join(", ")}
                  onChange={(e) => {
                    const text = e.target.value;
                    setHostText((typed) => ({ ...typed, [index]: text }));
                    setVariable(index, { ...(variable as Secret), hosts: hostList(text) });
                  }}
                />
              )}
            </div>
          );
        })}
        <span>
          <Button
            type="button"
            className="button"
            data-environment-action="add-variable"
            onClick={() => setEnv((rows) => [...rows, { name: "", value: "" }])}
          >
            {t("settingsPage.cloudEnvironments.addVariable")}
          </Button>
        </span>
      </div>
      {problem && (
        <span className="row-error" role="alert" data-environment-problem={problem.problem}>
          {t(PROBLEM[problem.problem], problem.name)}
        </span>
      )}
      <div className="host-actions">
        <Button
          type="button"
          className="button"
          data-environments="save"
          disabled={busy || !name.trim()}
          onClick={() => void save()}
        >
          {t("settingsPage.cloudEnvironments.save")}
        </Button>
        <Button type="button" className="button" data-environments="cancel" disabled={busy} onClick={onCancel}>
          {t("settingsPage.cancel")}
        </Button>
      </div>
    </div>
  );
}
