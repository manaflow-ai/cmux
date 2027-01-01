// The Chief editor's Backend (ChiefPage.tsx): the acpmux harness the Chief thinks with, its model
import { getMediaQuery } from "../../ui/mediaQuery";
import { observeRootAttributes } from "../../ui/rootAttributeObserver";
// and effort ("Default (Chief's usual)": the owner's default), or one the person brings: an ACP
// agent command, or an Anthropic- or OpenAI-compatible endpoint with its key. The key goes to the
// host in the one add call (the Keychain from there) and leaves the page's state as the form is
// sent. The host then runs a real hello turn (doctor, prompt) and the page shows Checking…, then
// that it answered, or the step that failed and its fix; the editor saves a new harness only
// after its check passed.
import { useEffect, useId, useState, type InputHTMLAttributes } from "react";
import { isDefaultChoice } from "../../agent-session/acpmux/defaultChoice";
import { AgentMark } from "../../agent-session/shared/AgentMark";
import { Button } from "../../ui/Button";
import { Input } from "../../ui/Input";
import { Select, type SelectOption } from "../../ui/Select";
import type { Strings } from "../shared/i18n";
import { EndpointFields } from "../shared/EndpointFields";
import {
  bringEndpoint,
  checkEndpoint,
  declaredModelId,
  endpointBackend,
  endpointBusy,
  modelList,
  patchDraft,
  addedTarget,
  type AddTarget,
  type EndpointDraft,
  type EndpointKind,
  type EndpointStatus,
} from "../shared/byoEndpoint";
import { useNextTarget, useOwnedEndpoint } from "../shared/useOwnedEndpoint";
import type { ChiefEditorService } from "./chiefEditing";
import { chiefBackendDisplayName, chiefEffortName, chiefModelName } from "./chiefNames";
import { HomeIcon } from "./icons";
import {
  chiefBackend,
  DEFAULT_CHIEF_BACKEND,
  type HomeChiefBackend,
  type HomeChiefByoBackend,
  type HomeChiefDoctor,
  type HomeChiefEngine,
} from "./types";

/** The check of the harness the person picked. */
export type BackendCheck =
  | { state: "idle" }
  | { state: "checking"; harness: string }
  | { state: "passed"; harness: string }
  | { state: "failed"; harness: string; step?: HomeChiefDoctor["steps"][number] };

// Not a harness id (those are lowercase words and dashes).
const BYO = "__bring-your-own__";
const CONNECT_MODELS = "__connect-models__";

export function ChiefBackendPicker({
  service,
  strings,
  engine,
  disabled,
  check,
  onConnectModels,
  onChange,
  onRecheck,
  onBrought,
}: {
  service: ChiefEditorService;
  strings: Strings;
  engine: HomeChiefEngine;
  disabled: boolean;
  check: BackendCheck;
  /** When provided (Settings > Chief), the trailing option opens Settings > Models to connect more. */
  onConnectModels?: () => void;
  onChange(engine: HomeChiefEngine, commit?: boolean): void;
  onRecheck(): void;
  /** A brought backend passed its check: the editor picks it. */
  onBrought(harness: string, model: string): void;
}) {
  const { t, format } = strings;
  const [backends, setBackends] = useState<HomeChiefBackend[] | undefined>();
  const [failed, setFailed] = useState(false);
  const [bringing, setBringing] = useState(false);
  const [stamp, setStamp] = useState(0);
  const [trackedSource, setTrackedSource] = useState(() => ({ service, stamp }));
  if (trackedSource.service !== service || trackedSource.stamp !== stamp) {
    setTrackedSource({ service, stamp });
    if (backends !== undefined) setBackends(undefined);
    if (failed) setFailed(false);
  }
  useEffect(() => {
    let live = true;
    service.backends().then(
      (list) => {
        if (!live) return;
        setBackends(list);
        setFailed(false);
      },
      () => {
        if (!live) return;
        setBackends([]);
        setFailed(true);
      },
    );
    return () => {
      live = false;
    };
  }, [service, stamp]);
  const list = backends ?? [];
  const activeId = engine.harness && engine.harness !== "default" ? engine.harness : "";
  const availableList = list.filter((backend) => !backend.unavailable || backend.id === activeId);
  // Every harness acpmux lists that the model picker would offer (`parseBackends`), as the model
  // picker shows it: no filter by Settings > Models connections, which hid the person's own
  // harnesses (claude-sr2, Muse, UniiChat; #79893).
  const baseList = availableList.length > 0 ? availableList : list;
  const matchedActive = activeId ? baseList.find((backend) => backend.id === activeId) : undefined;
  // The record's harness stays a choice even if acpmux does not currently list it.
  const options: HomeChiefBackend[] =
    activeId && !matchedActive
      ? [...baseList, { id: activeId, name: chiefBackendDisplayName(activeId), models: [] }]
      : baseList;
  const effectiveHarness =
    activeId ||
    options.find((backend) => backend.id === DEFAULT_CHIEF_BACKEND)?.id ||
    options[0]?.id ||
    DEFAULT_CHIEF_BACKEND;
  const current = options.find((backend) => backend.id === effectiveHarness);
  const models = (current?.models ?? []).filter((entry) => !isDefaultChoice(entry));
  const effectiveModel =
    (engine.model && !isDefaultChoice({ id: engine.model }) ? engine.model : "") ||
    (current?.defaultModel && !isDefaultChoice({ id: current.defaultModel }) ? current.defaultModel : "") ||
    models[0]?.id ||
    "";
  const model = models.find((entry) => entry.id === effectiveModel);
  // Effort options come strictly from the picked model's declared efforts (never mismatched across models).
  const efforts = model ? model.efforts : [];
  const effectiveEffort =
    engine.effort && (efforts.length === 0 || efforts.includes(engine.effort))
      ? engine.effort
      : model?.defaultEffort && efforts.includes(model.defaultEffort)
        ? model.defaultEffort
        : (efforts[0] ?? "");
  const ids = { backend: useId(), model: useId(), effort: useId() };
  const onDark = useIsDarkSurface();
  const backendChoices: ChiefSelectOption[] = options.map((backend) => {
    const labelText = backend.unavailable ? format("chief.backend.unavailable", backend.name) : backend.name;
    return {
      value: backend.id,
      text: labelText,
      label: (
        <span className="ce-backend-option">
          <span className="ce-backend-icon" aria-hidden="true">
            <AgentMark agent={backend.id} size={13} onDark={onDark} />
          </span>
          <span className="ce-backend-name">{labelText}</span>
        </span>
      ),
    };
  });
  if (backendChoices.length === 0) {
    const fallbackName = chiefBackendDisplayName(effectiveHarness);
    backendChoices.push({
      value: effectiveHarness,
      text: fallbackName,
      label: (
        <span className="ce-backend-option">
          <span className="ce-backend-icon" aria-hidden="true">
            <AgentMark agent={effectiveHarness} size={13} onDark={onDark} />
          </span>
          <span className="ce-backend-name">{fallbackName}</span>
        </span>
      ),
    });
  }
  const trailingText = onConnectModels ? "Connect other models…" : t("chief.backend.byo");
  const trailingValue = onConnectModels ? CONNECT_MODELS : BYO;
  backendChoices.push({
    value: trailingValue,
    text: trailingText,
    label: (
      <span className="ce-backend-option ce-backend-connect">
        <span className="ce-backend-icon" aria-hidden="true">
          <HomeIcon name="plus" size={13} />
        </span>
        <span className="ce-backend-name">{trailingText}</span>
      </span>
    ),
  });
  const modelChoices: ChiefSelectOption[] = [
    ...models.map((entry) => ({ value: entry.id, text: entry.name, label: entry.name })),
    ...(effectiveModel && !model
      ? [
          {
            value: effectiveModel,
            text: chiefModelName(effectiveModel, models, strings),
            label: chiefModelName(effectiveModel, models, strings),
          },
        ]
      : []),
  ];
  const effortChoices: ChiefSelectOption[] = [
    ...efforts.map((effort) => ({
      value: effort,
      text: chiefEffortName(effort, strings),
      label: chiefEffortName(effort, strings),
    })),
    ...(engine.effort && !efforts.includes(engine.effort)
      ? [
          {
            value: engine.effort,
            text: chiefEffortName(engine.effort, strings),
            label: chiefEffortName(engine.effort, strings),
          },
        ]
      : []),
  ];
  const backendNote =
    backends === undefined ? t("chief.backend.loading") : failed ? t("chief.backend.none") : t("chief.backend.note");
  const customModelInput = models.length === 0;
  const showEffortRow = effortChoices.length > 0;
  const showUniiNote = chiefBackend(effectiveHarness) === "unii";
  return (
    <div className="ce-backend" data-chief-backend="">
      <ChiefSelectRow
        id={ids.backend}
        label={t("chief.backend.title")}
        help={backendNote}
        value={effectiveHarness}
        disabled={disabled}
        options={backendChoices}
        onChange={(next) => {
          if (next === CONNECT_MODELS) {
            onConnectModels?.();
            return;
          }
          if (next === BYO) return setBringing(true);
          const picked = options.find((backend) => backend.id === next);
          const nextModel = picked?.defaultModel ?? picked?.models[0]?.id ?? "";
          const nextModelEntry = picked?.models.find((entry) => entry.id === nextModel);
          const nextEffort =
            nextModelEntry?.defaultEffort && nextModelEntry.efforts.includes(nextModelEntry.defaultEffort)
              ? nextModelEntry.defaultEffort
              : (nextModelEntry?.efforts[0] ?? "");
          onChange({ harness: next, model: nextModel, effort: nextEffort }, true);
        }}
      />
      {customModelInput ? (
        <div className="ce-setting-row">
          <div className="ce-setting-label">
            <label className="ce-setting-title" htmlFor={ids.model}>
              {t("chief.backend.model")}
            </label>
            <span className="ce-note">The model this backend uses for Chief replies.</span>
          </div>
          <div className="ce-setting-control">
            <Input
              id={ids.model}
              variant="filled"
              className="field ce-input ce-setting-input"
              aria-label={t("chief.backend.model")}
              disabled={disabled}
              value={engine.model}
              placeholder={t("chief.backend.usual")}
              maxLength={128}
              onChange={(event) =>
                onChange({ ...engine, harness: effectiveHarness, model: event.target.value.trim() }, false)
              }
              onKeyDown={(event) => {
                if (
                  event.key !== "Enter" ||
                  event.defaultPrevented ||
                  event.nativeEvent.isComposing ||
                  event.keyCode === 229
                ) {
                  return;
                }
                event.preventDefault();
                if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
                onChange({ ...engine, harness: effectiveHarness, model: event.currentTarget.value.trim() }, true);
              }}
            />
          </div>
        </div>
      ) : (
        <ChiefSelectRow
          id={ids.model}
          label={t("chief.backend.model")}
          help="The model this backend uses for Chief replies."
          value={effectiveModel}
          disabled={disabled}
          options={modelChoices}
          onChange={(next) => {
            const nextModelEntry = models.find((entry) => entry.id === next);
            const nextEfforts = nextModelEntry?.efforts ?? [];
            const nextEffort =
              engine.effort && nextEfforts.includes(engine.effort)
                ? engine.effort
                : nextModelEntry?.defaultEffort && nextEfforts.includes(nextModelEntry.defaultEffort)
                  ? nextModelEntry.defaultEffort
                  : (nextEfforts[0] ?? "");
            onChange({ harness: effectiveHarness, model: next, effort: nextEffort }, true);
          }}
        />
      )}
      {showEffortRow && (
        <ChiefSelectRow
          id={ids.effort}
          label={t("chief.backend.effort")}
          help="How deeply the Chief reasons before answering."
          value={effectiveEffort}
          disabled={disabled}
          options={effortChoices}
          onChange={(next) => onChange({ harness: effectiveHarness, model: effectiveModel, effort: next }, true)}
        />
      )}
      {(showUniiNote || check.state !== "idle" || bringing) && (
        <div className="ce-card-row ce-backend-extras">
          {showUniiNote && (
            <span className="ce-note">
              {/* The command stays as typed in every language: the catalog holds its place, %@. */}
              {t("chief.backend.uniiNote")
                .split("%@")
                .flatMap((part, index) =>
                  index === 0 ? [part] : [<code key={index}>cmux harness login unii</code>, part],
                )}
            </span>
          )}
          <CheckLine strings={strings} check={check} onRecheck={onRecheck} />
          {bringing && (
            <BringYourOwn
              service={service}
              strings={strings}
              onCancel={() => setBringing(false)}
              onPassed={(harness, model) => {
                setBringing(false);
                setStamp((n) => n + 1);
                onBrought(harness, model);
              }}
            />
          )}
        </div>
      )}
    </div>
  );
}

function CheckLine({ strings, check, onRecheck }: { strings: Strings; check: BackendCheck; onRecheck(): void }) {
  const { t } = strings;
  if (check.state === "idle") return null;
  if (check.state === "checking")
    return (
      <output className="ce-check checking" aria-live="polite">
        {t("chief.backend.checking")}
      </output>
    );
  if (check.state === "passed")
    return (
      <output className="ce-check passed" aria-live="polite">
        {t("chief.backend.passed")}
      </output>
    );
  // retry-prompt-ok: Check Again runs a real hello turn (a paid model request) after the person's fix.
  return <Failure strings={strings} step={check.step} onRetry={onRecheck} />;
}

function Failure({
  strings,
  step,
  onRetry,
}: {
  strings: Strings;
  step?: HomeChiefDoctor["steps"][number];
  onRetry?(): void;
}) {
  const { t, format } = strings;
  return (
    <output className="ce-check failed selectable" role="alert">
      <span>{format("chief.backend.failed", step?.name || "doctor")}</span>
      {step?.detail && <span className="ce-check-detail">{step.detail}</span>}
      {step?.fix && <span className="ce-check-fix">{format("chief.backend.fix", step.fix)}</span>}
      {/* retry-prompt-ok: a check runs a real hello turn on the backend (a paid model request), usually
          after the person did the step's fix */}
      {onRetry && (
        <Button variant="subtle" size="sm" onClick={onRetry}>
          {t("chief.backend.recheck")}
        </Button>
      )}
    </output>
  );
}

type ChiefSelectOption = SelectOption & { text: string };

/** Settings-style row with a macOS menu Select on the right and a hidden native mirror for tests. */
function ChiefSelectRow({
  id,
  label,
  help,
  value,
  disabled,
  inactive = false,
  options,
  onChange,
}: {
  id: string;
  label: string;
  help?: string;
  value: string;
  disabled: boolean;
  inactive?: boolean;
  options: readonly ChiefSelectOption[];
  onChange(value: string): void;
}) {
  const labelId = `${id}-label`;
  return (
    <div className="ce-setting-row" data-inactive={inactive ? "" : undefined}>
      <div className="ce-setting-label">
        <span id={labelId} className="ce-setting-title">
          {label}
        </span>
        {help && <span className="ce-note">{help}</span>}
      </div>
      <div className="ce-setting-control">
        <span className="select ce-select-wrap">
          <select
            id={id}
            className="field ui-select-native"
            aria-label={label}
            aria-hidden="true"
            // ui-allow: an automation mirror, not a control: it is not a Tab stop (the menu button beside it is).
            tabIndex={-1}
            disabled={disabled}
            value={value}
            onChange={(event) => onChange(event.currentTarget.value)}
          >
            {options.map((option) => (
              <option key={option.value} value={option.value} disabled={option.disabled}>
                {option.text}
              </option>
            ))}
          </select>
          <Select
            value={value}
            options={options}
            disabled={disabled}
            label=""
            labelledBy={labelId}
            onChange={onChange}
            closeOnPick
            itemAligned
            align="end"
            className="ui-select-shared ce-select-control"
            buttonClassName="ui-btn field ce-select-button"
          />
        </span>
      </div>
    </div>
  );
}

type Kind = HomeChiefByoBackend["kind"];

/** The inline Bring your own form: three kinds, then add (the host) and check (a hello turn). The
 * endpoint fields and the add-then-check sequence are the ones Settings > Agents > Add > Endpoint
 * uses (shared/byoEndpoint.ts). */
function BringYourOwn({
  service,
  strings,
  onCancel,
  onPassed,
}: {
  service: ChiefEditorService;
  strings: Strings;
  onCancel(): void;
  onPassed(harness: string, model: string): void;
}) {
  const { t } = strings;
  const [kind, setKind] = useState<Kind>("anthropic-endpoint");
  const [name, setName] = useState("");
  const [command, setCommand] = useState("");
  const [args, setArgs] = useState("");
  // The key lives in the draft only while the person types it; sending the form clears it.
  const [draft, setDraft] = useState<Omit<EndpointDraft, "kind" | "name">>({ baseUrl: "", models: "", apiKey: "" });
  const [status, setStatus] = useState<EndpointStatus>({ state: "editing" });
  // The model a passed check picks: the first of the endpoint's.
  const [picked, setPicked] = useState("");
  // The endpoint harness this form added: an Add after a failed check writes it again (`target`).
  // Closed without a passing check, it is removed (`owned`, the Settings Endpoint form's rule); a
  // change of kind or URL starts over.
  const [target, setTarget] = useState<AddTarget | null>(null);
  const owned = useOwnedEndpoint((id) => service.removeBackend?.(id));
  const endpoint = kind !== "command";
  // The next add's id, known before the click (no read between the click and the add); until the
  // ids are read, an endpoint's Add waits (never a guessed id).
  const next = useNextTarget(service, name, kind, target);
  const startOver = () => {
    owned.discard();
    setTarget(null);
    next.refresh();
    setStatus({ state: "editing" });
  };
  const busy = endpointBusy(status);
  const complete =
    name.trim() !== "" &&
    (!endpoint || next.target !== null) &&
    (endpoint
      ? draft.baseUrl.trim() !== "" &&
        modelList(draft.models).length > 0 &&
        (draft.apiKey !== "" || !!(target?.own && target.typedKey))
      : command.trim() !== "");
  const recheck = async (harness: string) => {
    setStatus({ state: "checking", harness });
    const checked = await checkEndpoint(service, harness);
    if (checked.state === "passed") {
      owned.keep();
      return onPassed(harness, picked);
    }
    setStatus(checked);
  };
  const submit = async () => {
    if (!complete || busy) return;
    // The id the harness declares (`byo/<model>` for an OpenAI-compatible endpoint), not the typed one.
    const model = endpoint ? declaredModelId(kind as EndpointKind, modelList(draft.models)[0] ?? "") : "";
    const full = { ...draft, kind: kind as EndpointKind, name };
    const at = endpoint ? (next.target ?? undefined) : undefined;
    if (endpoint && !at) return;
    const backend: HomeChiefByoBackend = endpoint
      ? endpointBackend(full, at)
      : { kind: "command", name: name.trim(), command: command.trim(), args: words(args) };
    // The form owns an add once it answers, never one that failed (it may have hit an id it never got;
    // the ids are read again after a failure, so a timed-out add that wrote is never taken over).
    const added =
      at && backend.kind !== "command"
        ? (harness: string) => {
            owned.claim(harness);
            setTarget(addedTarget({ ...at, id: harness }, backend));
          }
        : undefined;
    // The key leaves the page's state now: only the host's add call carries it.
    setDraft((before) => ({ ...before, apiKey: "" }));
    setPicked(model);
    const done = await bringEndpoint(service, backend, setStatus, added);
    // A refused add (another harness took the id meanwhile): the next one reads the ids again.
    if (done.state === "failed" && endpoint) next.refresh();
    if (done.state === "passed" && !owned.closed) {
      owned.keep();
      onPassed(done.harness, model);
    }
  };
  const kinds: [Kind, string][] = [
    ["command", t("chief.byo.kind.command")],
    ["anthropic-endpoint", t("chief.byo.kind.anthropic")],
    ["openai-endpoint", t("chief.byo.kind.openai")],
  ];
  const text = (
    label: string,
    value: string,
    set: (value: string) => void,
    // Input sizes itself on the control scale; an HTML `size` (a character count) is not one of its props.
    extra: Omit<InputHTMLAttributes<HTMLInputElement>, "size"> = {},
  ) => (
    <label className="ce-field">
      <span className="ce-label">{label}</span>
      <Input
        variant="filled"
        className="field ce-input"
        aria-label={label}
        value={value}
        disabled={busy}
        onChange={(event) => set(event.target.value)}
        {...extra}
      />
    </label>
  );
  // A nested form is not valid HTML: the group is a fieldset whose button submits it by hand.
  return (
    <fieldset
      className="ce-byo"
      data-chief-byo=""
      aria-busy={busy || undefined}
      // Return in a field adds this backend (ChiefPage's submit clicks the Add button).
    >
      <legend className="ce-label">{t("chief.byo.title")}</legend>
      <fieldset className="ce-byo-kinds" aria-label={t("chief.byo.kind")}>
        {kinds.map(([value, label]) => (
          <label key={value} className="ce-segment" data-checked={kind === value ? "" : undefined}>
            <input
              type="radio"
              className="ce-segment-input"
              name="chief-byo-kind"
              value={value}
              aria-label={label}
              checked={kind === value}
              disabled={busy}
              onChange={() => {
                if (value !== kind) {
                  startOver();
                  // A key typed for one protocol never goes to another.
                  setDraft((before) => ({ ...before, apiKey: "" }));
                }
                setKind(value);
              }}
            />
            <span>{label}</span>
          </label>
        ))}
      </fieldset>
      {text(t("chief.byo.name"), name, setName, { placeholder: t("chief.byo.namePlaceholder"), maxLength: 64 })}
      {endpoint ? (
        <>
          <EndpointFields
            draft={{ ...draft, kind: kind as EndpointKind, name }}
            change={(patch) => {
              if (patch.baseUrl !== undefined && patch.baseUrl !== draft.baseUrl) startOver();
              // Another URL also drops the typed key (`patchDraft`).
              setDraft((before) => patchDraft(before, patch));
            }}
            labels={{ baseUrl: t("chief.byo.baseUrl"), models: t("chief.byo.model"), apiKey: t("chief.byo.apiKey") }}
            placeholders={{
              baseUrl: kind === "anthropic-endpoint" ? "https://api.anthropic.com" : "https://api.openai.com/v1",
            }}
            field={(spec) => text(spec.label, spec.value, spec.set, spec.attrs)}
          />
          <span className="ce-note">{t("chief.byo.keyNote")}</span>
        </>
      ) : (
        <>
          {text(t("chief.byo.command"), command, setCommand, { spellCheck: false, placeholder: "my-agent" })}
          {text(t("chief.byo.args"), args, setArgs, { spellCheck: false, placeholder: "--acp" })}
        </>
      )}
      {status.state === "adding" && <output className="ce-check checking">{t("chief.byo.adding")}</output>}
      {status.state === "checking" && (
        <output className="ce-check checking" aria-live="polite">
          {t("chief.backend.checking")}
        </output>
      )}
      {status.state === "failed" && (
        <Failure
          strings={strings}
          step={status.step}
          // retry-prompt-ok: Check Again runs a real hello turn (a paid model request).
          onRetry={status.harness ? () => void recheck(status.harness!) : undefined}
        />
      )}
      {endpoint && next.failed && (
        <output className="ce-check failed" role="alert" data-chief-byo-ids-failed="">
          {next.failed}
        </output>
      )}
      <span className="ce-row ce-byo-actions">
        <Button variant="subtle" size="sm" disabled={busy} onClick={onCancel}>
          {t("edit.cancel")}
        </Button>
        <Button
          variant="solid"
          size="sm"
          className="primary"
          data-chief-byo-add=""
          disabled={!complete || busy}
          onClick={() => void submit()}
        >
          {t("chief.byo.add")}
        </Button>
      </span>
    </fieldset>
  );
}

/** Splits an argument line into words: plain words and quoted strings. */
export function words(line: string): string[] {
  const out: string[] = [];
  const pattern = /"([^"]*)"|'([^']*)'|(\S+)/g;
  for (let match = pattern.exec(line); match; match = pattern.exec(line)) out.push(match[1] ?? match[2] ?? match[3]!);
  return out;
}

/** Tracks light vs dark surface so monochrome brand marks (OpenAI/Codex) pick the contrasting ink. */
function useIsDarkSurface(): boolean {
  const read = () => {
    if (typeof document !== "undefined") {
      const root = document.documentElement;
      const explicit = root.dataset.theme ?? root.style.colorScheme;
      if (explicit === "light") return false;
      if (explicit === "dark") return true;
    }
    return getMediaQuery("(prefers-color-scheme: dark)")?.matches ?? true;
  };
  const [dark, setDark] = useState(read);
  useEffect(() => {
    const update = () => setDark(read());
    const media = getMediaQuery("(prefers-color-scheme: dark)");
    media?.addEventListener?.("change", update);
    const stopRoot =
      typeof document !== "undefined" ? observeRootAttributes(document, ["data-theme", "style"], update) : undefined;
    return () => {
      media?.removeEventListener?.("change", update);
      stopRoot?.();
    };
  }, []);
  return dark;
}
