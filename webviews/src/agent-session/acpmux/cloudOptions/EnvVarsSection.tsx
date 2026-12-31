import { useEffect, useId, useState } from "react";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import { Button } from "../../../ui/Button";
import { Switch } from "../../../ui/Switch";
import { openCloudEnvironment } from "../cloudEnvironment";
import { AUTO_ENVIRONMENT, autoEditEnvironment } from "../cloudEnvironmentChoice";
import { LockIcon } from "../GitHubIcons";
import { useT } from "../i18n";
import { postNative } from "../native";
import {
  dependencyEnvironments,
  dependencyPicked,
  folderPicked,
  isFolderSecret,
  readFolderEnv,
  withAllFolder,
  withDependency,
  withFolder,
  type FolderEnvAnswer,
  folderSendable,
} from "./envVars";
import type { CloudOptionsSectionProps } from "./types";
import "./envVarsSection.css";

type Post = (method: string, params: Record<string, unknown>) => Promise<unknown>;

export type EnvVarsSectionProps = CloudOptionsSectionProps & {
  /// The chat's folder on this Mac (the composer's project); none: no folder section.
  cwd?: string;
  /// The account's Cloud environments; read from the app (`cloud.environment.list`) when absent.
  environments?: readonly CloudEnvironment[];
  /// The host call, for tests; the app's by default.
  post?: Post;
  /// Omit the redundant section heading when rendered inside the Environment variables submenu.
  bare?: boolean;
  /// Called before opening the Cloud Environment editor sheet (e.g. to close the parent menu).
  onOpenEditor?: () => void;
};

type FolderState =
  | { cwd: string; state: "loading" }
  | { cwd: string; state: "ready"; answer: FolderEnvAnswer }
  | { cwd: string; state: "failed" };

/// The Cloud options' environment section: which Cloud environment the chat starts from (Auto, or one
/// of the account's, cmux#51731 took the composer chip for it away), the folder's `.env` names to carry,
/// and other repositories' environments whose plain variables the chat also gets.
export function EnvVarsSection({
  value,
  onChange,
  disabled,
  cwd,
  environments,
  post = postNative,
  bare = false,
  onOpenEditor,
}: EnvVarsSectionProps) {
  const t = useT();
  const id = useId();
  const [listed, setListed] = useState<readonly CloudEnvironment[] | undefined>(undefined);
  const [folder, setFolder] = useState<FolderState | undefined>();
  const [folderRequestKey, setFolderRequestKey] = useState<{ cwd: string | undefined; post: Post }>(() => ({
    cwd,
    post,
  }));
  if (folderRequestKey.cwd !== cwd || folderRequestKey.post !== post) {
    setFolderRequestKey({ cwd, post });
    if (folder !== undefined) setFolder(undefined);
  }

  useEffect(() => {
    if (environments) return;
    let live = true;
    post("cloud.environment.list", {})
      .then((list) => live && setListed(Array.isArray(list) ? (list as CloudEnvironment[]) : []))
      .catch(() => live && setListed([]));
    return () => {
      live = false;
    };
  }, [environments, post]);

  useEffect(() => {
    if (!cwd) return;
    let live = true;
    readFolderEnv(post, cwd)
      .then((answer) => live && setFolder({ cwd, state: "ready", answer }))
      .catch(() => live && setFolder({ cwd, state: "failed" }));
    return () => {
      live = false;
    };
  }, [cwd, post]);

  const activeListed = environments ?? listed;
  const activeFolder: FolderState | undefined = !cwd
    ? undefined
    : folder && folder.cwd === cwd
      ? folder
      : { cwd, state: "loading" };
  const environment = value.environment ?? AUTO_ENVIRONMENT;
  const own = environment === AUTO_ENVIRONMENT ? undefined : environment;
  const dependencies = dependencyEnvironments(activeListed ?? [], own);
  const variables = activeFolder?.state === "ready" ? activeFolder.answer.variables : [];
  const sendable = variables.filter(folderSendable);
  const allFolder = sendable.length > 0 && sendable.every((v) => folderPicked(value.envVars, v.name));
  const openEditor = (section: "variables" | "secrets") => {
    onOpenEditor?.();
    const target = own ?? autoEditEnvironment(activeListed ?? []);
    openCloudEnvironment(target ? { environmentId: target, section } : { section });
  };

  return (
    <section
      className="acpmux-cloud-env"
      aria-labelledby={bare ? undefined : `${id}-title`}
      aria-label={bare ? t("cloudOptions.env.title") : undefined}
    >
      {!bare && (
        <h3 id={`${id}-title`} className="acpmux-cloud-env-title">
          {t("cloudOptions.env.title")}
        </h3>
      )}

      <div className="acpmux-cloud-env-row">
        <label htmlFor={`${id}-environment`}>{t("composer.environment")}</label>
        <select
          id={`${id}-environment`}
          value={environment}
          disabled={disabled}
          onChange={(event) => onChange({ environment: event.target.value })}
        >
          <option value={AUTO_ENVIRONMENT}>{t("composer.auto")}</option>
          {(activeListed ?? []).map((item) => (
            <option key={item.id} value={item.id}>
              {item.name}
            </option>
          ))}
        </select>
        <Button variant="ghost" size="sm" disabled={disabled} onClick={() => openEditor("variables")}>
          {t("environment.edit")}
        </Button>
      </div>

      {cwd && (
        <fieldset className="acpmux-cloud-env-group" aria-labelledby={`${id}-folder`}>
          <div className="acpmux-cloud-env-group-head">
            <span id={`${id}-folder`}>{t("cloudOptions.env.folder")}</span>
            {sendable.length > 1 && (
              <label className="acpmux-cloud-env-all">
                <Switch
                  size="sm"
                  checked={allFolder}
                  disabled={disabled}
                  onCheckedChange={(on) => onChange({ envVars: withAllFolder(value.envVars, sendable, on) })}
                />
                {t("cloudOptions.env.includeAll")}
              </label>
            )}
          </div>
          {activeFolder?.state === "failed" && (
            <p className="acpmux-cloud-env-note">{t("cloudOptions.env.folderUnreadable")}</p>
          )}
          {activeFolder?.state === "ready" && variables.length === 0 && (
            <p className="acpmux-cloud-env-note">{t("cloudOptions.env.folderNone")}</p>
          )}
          {variables.length > 0 && (
            <>
              <ul className="acpmux-cloud-env-list">
                {variables.map((variable) =>
                  !folderSendable(variable) ? (
                    <li key={variable.name} className="acpmux-cloud-env-secret-row" data-folder-secret={variable.name}>
                      <span className="acpmux-cloud-env-secret-lock" aria-hidden="true">
                        <LockIcon />
                      </span>
                      <code>{variable.name}</code>
                      <span className="acpmux-cloud-env-meta">
                        {variable.file} · {t("cloudOptions.env.secret")}
                      </span>
                      <Button variant="ghost" size="sm" disabled={disabled} onClick={() => openEditor("secrets")}>
                        {t("environment.edit")}
                      </Button>
                    </li>
                  ) : (
                    <li key={variable.name} data-folder-routed={isFolderSecret(variable) ? variable.name : undefined}>
                      <label>
                        <Switch
                          size="sm"
                          checked={folderPicked(value.envVars, variable.name)}
                          disabled={disabled}
                          onCheckedChange={(on) => onChange({ envVars: withFolder(value.envVars, variable, on) })}
                        />
                        <code>{variable.name}</code>
                        <span className="acpmux-cloud-env-meta">
                          {variable.file}
                          {isFolderSecret(variable) &&
                            ` · ${t("cloudOptions.env.secretRouted", { host: variable.hosts?.[0] ?? "" })}`}
                        </span>
                      </label>
                    </li>
                  ),
                )}
              </ul>
              <p className="acpmux-cloud-env-note">{t("cloudOptions.env.folderHintVault")}</p>
            </>
          )}
        </fieldset>
      )}

      <fieldset className="acpmux-cloud-env-group" aria-labelledby={`${id}-deps`}>
        <div className="acpmux-cloud-env-group-head">
          <span id={`${id}-deps`}>{t("cloudOptions.env.dependencies")}</span>
        </div>
        {activeListed && dependencies.length === 0 && (
          <p className="acpmux-cloud-env-note">{t("cloudOptions.env.dependencyNone")}</p>
        )}
        {dependencies.length > 0 && (
          <>
            <ul className="acpmux-cloud-env-list">
              {dependencies.map((dependency) => (
                <li key={dependency.id}>
                  <label>
                    <Switch
                      size="sm"
                      checked={dependencyPicked(value.envVars, dependency.id)}
                      disabled={disabled}
                      onCheckedChange={(on) => onChange({ envVars: withDependency(value.envVars, dependency, on) })}
                    />
                    <span>{dependency.name}</span>
                    <span className="acpmux-cloud-env-meta">{dependency.env_vars.map((v) => v.name).join(", ")}</span>
                  </label>
                </li>
              ))}
            </ul>
            <p className="acpmux-cloud-env-note">{t("cloudOptions.env.dependencyHint")}</p>
          </>
        )}
      </fieldset>
    </section>
  );
}
