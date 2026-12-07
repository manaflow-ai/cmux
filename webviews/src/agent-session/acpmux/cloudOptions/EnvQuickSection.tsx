// Cloud options > Environment variables: the variables a new Cloud chat's machine gets, at a glance, and the quick
// way to add them (envQuick.ts). Values stay masked until the person shows one; a paste of `.env` text saves at
// once, as the person's own key press (AgentPaneModel's `cloud.environment` gesture gate). Open Projects & Setup
// opens Settings on the same environment for everything else (secrets, setup script, network).
import { useEffect, useId, useState } from "react";
import type { CloudEnvironment, EnvironmentPatch } from "../../../pages/cloud/environmentModel";
import { Button } from "../../../ui/Button";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { postNative } from "../native";
import {
  buildQuickPastePatch,
  MASKED_VALUE,
  matchingFolderEnvironment,
  quickEnvironment,
  readQuickPaste,
} from "./envQuick";
import { AUTO_ENVIRONMENT } from "../cloudEnvironmentChoice";
import type { CloudOptionsSectionProps } from "./types";
import "./envQuickSection.css";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// Keys the paste field passes on to its menu: Tab, Escape and the arrows out of the field.
const PASSES = new Set(["ArrowDown", "ArrowUp", "Tab", "Escape"]);

type Status =
  | { kind: "idle" }
  | { kind: "saving" }
  | { kind: "saved" }
  | { kind: "failed"; reason: "save" | "click" }
  | { kind: "typed" };

type Listing = { state: "loading" } | { state: "failed" } | { state: "ready"; environments: CloudEnvironment[] };

export type EnvQuickSectionProps = CloudOptionsSectionProps & {
  /// The selected local folder (used to target a matching Cloud environment on Auto).
  cwd?: string;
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

export function EnvQuickSection({
  value,
  onChange,
  disabled,
  cwd,
  call = postNative,
  onOpenSetup,
}: EnvQuickSectionProps) {
  const t = useT();
  const fieldId = useId();
  const [listing, setListing] = useState<Listing>({ state: "loading" });
  const [shown, setShown] = useState<ReadonlySet<string>>(() => new Set());
  const [typed, setTyped] = useState("");
  const [status, setStatus] = useState<Status>({ kind: "idle" });
  const [held, setHeld] = useState<{ secret: string[]; invalid: string[] }>({ secret: [], invalid: [] });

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
  const matchedFolder = matchingFolderEnvironment(environments, cwd);
  const environment = quickEnvironment(environments, value.environment, cwd);
  const saving = status.kind === "saving";
  const readOnly = disabled || !environment;

  const save = async (patch: EnvironmentPatch) => {
    if (!environment) return;
    setStatus({ kind: "saving" });
    try {
      const reply = (await call("cloud.environment.update", {
        id: environment.id,
        patch,
      })) as CloudEnvironment | undefined;
      const saved = reply && Array.isArray(reply.env_vars) ? reply : applyPatchFallback(environment, patch);
      setListing((now) =>
        now.state === "ready"
          ? { state: "ready", environments: now.environments.map((row) => (row.id === saved.id ? saved : row)) }
          : now,
      );
      if ((!value.environment || value.environment === AUTO_ENVIRONMENT) && matchedFolder?.id === environment.id) {
        onChange({ environment: environment.id });
      }
      setStatus({ kind: "saved" });
      return true;
    } catch (error) {
      const code = (error as { code?: string } | undefined)?.code;
      setStatus({ kind: "failed", reason: code === "transport.gesture_required" ? "click" : "save" });
      return false;
    }
  };

  /// Adds what `text` holds; true when it held a `KEY=` line (so the field is cleared).
  const add = (text: string): boolean => {
    const paste = readQuickPaste(text);
    if (!paste || !environment) return false;
    const { patch, heldSecrets } = buildQuickPastePatch(environment, paste);
    setHeld({ secret: heldSecrets, invalid: paste.invalid });
    if (Object.keys(patch).length > 0) void save(patch);
    else setStatus({ kind: "idle" });
    return true;
  };

  const remove = (name: string) => {
    if (!environment) return;
    void save({ env_vars: environment.env_vars.filter((variable) => variable.name !== name) });
  };

  const removeSecret = (name: string) => {
    if (!environment) return;
    void save({ remove_secrets: [name] });
  };

  const toggleShown = (name: string) =>
    setShown((now) => {
      const next = new Set(now);
      if (next.has(name)) next.delete(name);
      else next.add(name);
      return next;
    });

  return (
    <section
      className="cloud-options-envq"
      aria-label={t("cloudOptions.env.title")}
      data-cloud-options-section="envQuick"
      data-envq-environment={environment?.id}
    >
      <div className="cloud-options-envq-head">
        <span className="cloud-options-envq-name">{environment?.name ?? t("cloudOptions.env.title")}</span>
        <span className="cloud-options-envq-vault" data-envq-vault="">
          <Icon name="security.lock" size={12} />
          {t("cloudOptions.envQuick.vault")}
        </span>
      </div>
      <p className="cloud-options-envq-hint">{t("cloudOptions.envQuick.vaultHint")}</p>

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
        <ul className="cloud-options-envq-rows" aria-label={t("cloudOptions.env.title")}>
          {environment.env_vars.map((variable) => {
            const visible = shown.has(variable.name);
            return (
              <li className="cloud-options-envq-row" key={variable.name} data-envq-row={variable.name}>
                <span className="cloud-options-envq-key">{variable.name}</span>
                <span className="cloud-options-envq-value" data-envq-masked={visible ? undefined : ""}>
                  {visible ? variable.value : MASKED_VALUE}
                </span>
                <Button
                  variant="ghost"
                  size="sm"
                  icon
                  className="cloud-options-envq-action"
                  aria-label={t(visible ? "cloudOptions.envQuick.hide" : "cloudOptions.envQuick.reveal", {
                    name: variable.name,
                  })}
                  aria-pressed={visible}
                  data-envq-reveal={variable.name}
                  onClick={() => toggleShown(variable.name)}
                >
                  <Icon name={visible ? "action.hide" : "action.show"} size={14} />
                </Button>
                {!readOnly && (
                  <Button
                    variant="ghost"
                    size="sm"
                    icon
                    className="cloud-options-envq-action"
                    aria-label={t("cloudOptions.envQuick.remove", { name: variable.name })}
                    data-envq-remove={variable.name}
                    disabled={saving}
                    onClick={() => remove(variable.name)}
                  >
                    <Icon name="action.close" size={12} />
                  </Button>
                )}
              </li>
            );
          })}
          {environment.secrets.map((secret) => (
            <li className="cloud-options-envq-row" key={`secret:${secret.name}`} data-envq-secret={secret.name}>
              <span className="cloud-options-envq-key">{secret.name}</span>
              <span className="cloud-options-envq-tag">{t("cloudOptions.env.secret")}</span>
              {!readOnly && (
                <Button
                  variant="ghost"
                  size="sm"
                  icon
                  className="cloud-options-envq-action"
                  aria-label={t("cloudOptions.envQuick.remove", { name: secret.name })}
                  data-envq-remove-secret={secret.name}
                  disabled={saving}
                  onClick={() => removeSecret(secret.name)}
                >
                  <Icon name="action.close" size={12} />
                </Button>
              )}
            </li>
          ))}
          {environment.env_vars.length === 0 && environment.secrets.length === 0 && (
            <li className="cloud-options-envq-note" data-envq-empty="">
              {t("cloudOptions.envQuick.empty")}
            </li>
          )}
        </ul>
      )}

      {environment && !readOnly && (
        <div className="cloud-options-envq-add">
          <label className="cloud-options-envq-label" htmlFor={fieldId}>
            {t("cloudOptions.envQuick.addLabel")}
          </label>
          {/* A password field: what is typed or pasted is never drawn. A paste is read from the clipboard event
              (with its line breaks, which a one-line field would drop) and saved at once. */}
          <input
            id={fieldId}
            className="ui-field cloud-options-envq-field"
            type="password"
            autoComplete="off"
            spellCheck={false}
            placeholder={t("cloudOptions.envQuick.placeholder")}
            aria-label={t("cloudOptions.envQuick.addLabel")}
            value={typed}
            disabled={saving}
            data-envq-field=""
            onChange={(event) => {
              setTyped(event.target.value);
              if (status.kind === "typed") setStatus({ kind: "idle" });
            }}
            onPaste={(event) => {
              const text = event.clipboardData.getData("text/plain");
              if (!text.includes("=")) return;
              event.preventDefault();
              if (add(text)) setTyped("");
            }}
            onKeyDown={(event) => {
              if (!PASSES.has(event.key)) event.stopPropagation();
              if (event.key !== "Enter") return;
              event.preventDefault();
              if (add(typed)) setTyped("");
              else if (typed.trim()) setStatus({ kind: "typed" });
            }}
          />
        </div>
      )}

      <StatusLine status={status} held={held} />

      {onOpenSetup && (
        <Button
          variant="ghost"
          size="sm"
          className="cloud-options-envq-open"
          data-envq-open-setup=""
          onClick={() => onOpenSetup(environment?.id)}
        >
          {t("cloudOptions.envQuick.openSetup")}
        </Button>
      )}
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
  if (status.kind === "typed") lines.push({ key: "typed", text: t("cloudOptions.envQuick.typedHint"), tone: "error" });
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
