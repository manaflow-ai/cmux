// l10n-allow-file: DEV-build-only panel; the knobs' titles, help and presets come in English from the Rust catalog (cmux-config dev_knobs.rs), and its few words of chrome match them.
// Dev knobs (DEV builds only): the debug switches for running cmux NEXT under duress (Leo,
// 2026-12-10: "i want to also have it be really easy to run through some debug/dev build specific
// settings that would be useful, e.g. at high load or whatever as options"). Rust owns the catalog,
// the presets, validation and the file; the Swift provider runs the plan and passes both through as
// `state.devKnobs`. This file draws them and sends intents: a knob's value, a preset, a profile
// relaunch, the HUD. It keeps no copy of a value.
import { useState, type KeyboardEvent } from "react";
import { Select } from "../../ui/Select";
import type { Strings } from "../shared/i18n";
import type { DebugSettingsStore } from "./store";
import { NumberField } from "./TunableControl";
import type { DevKnob, DevKnobProcess, DevKnobProblem, DevKnobsState, DevKnobValue } from "./types";

export const DEV_KNOBS_TITLE = "Dev Knobs";

/** The knobs the HUD shows as switches. */
export const HUD_TOGGLES = ["render.fpsOverlay", "net.offline", "daemon.stall"] as const;

const PROCESS_TITLE: Record<string, string> = { load: "CPU and Memory Load", agents: "Fake Agents and Terminals" };

const WIRED_TEXT = {
  live: "live",
  partial: "partial",
  stub: "stub",
} as const;

const WIRED_HELP = {
  live: "Its consumer applies it end to end.",
  partial: "Its consumer applies part of it.",
  stub: "Saved only: nothing applies it yet.",
} as const;

export function knobCount(devKnobs: DevKnobsState): number {
  return devKnobs.catalog.sections.reduce((sum, section) => sum + section.knobs.length, 0);
}

export function changedKnobCount(devKnobs: DevKnobsState): number {
  return Object.keys(devKnobs.read.changed).length;
}

function findKnob(devKnobs: DevKnobsState, key: string): DevKnob | undefined {
  for (const section of devKnobs.catalog.sections) {
    const knob = section.knobs.find((entry) => entry.key === key);
    if (knob) return knob;
  }
  return undefined;
}

function valueOf(devKnobs: DevKnobsState, knob: DevKnob): DevKnobValue {
  return devKnobs.read.values[knob.key] ?? knob.default;
}

function isChanged(devKnobs: DevKnobsState, key: string): boolean {
  return Object.prototype.hasOwnProperty.call(devKnobs.read.changed, key);
}

/** The preset bar's "Custom": values that match no preset. */
export function isCustom(devKnobs: DevKnobsState): boolean {
  return devKnobs.read.active && devKnobs.read.preset === null;
}

/** One click to each catalog preset, from any selection; the one the values match is current. */
export function PresetBar({
  devKnobs,
  store,
  vertical = false,
}: {
  devKnobs: DevKnobsState;
  store: DebugSettingsStore;
  vertical?: boolean;
}) {
  const custom = isCustom(devKnobs);
  return (
    <fieldset
      className="ds-presets"
      aria-label={`${DEV_KNOBS_TITLE} presets`}
      data-vertical={vertical ? "true" : undefined}
      data-testid="ds.knobs.presets"
    >
      {vertical ? null : <span className="ds-presets-label">{DEV_KNOBS_TITLE}</span>}
      {devKnobs.catalog.presets.map((preset) => {
        const current = devKnobs.read.preset === preset.id;
        return (
          <button
            key={preset.id}
            type="button"
            className="ds-preset"
            aria-pressed={current}
            title={preset.summary}
            onClick={() => void store.applyPreset(preset.id)}
            data-testid={`ds.knobs.preset.${preset.id}`}
          >
            {preset.title}
          </button>
        );
      })}
      {custom ? (
        <span className="ds-preset ds-preset-custom" aria-current="true" data-testid="ds.knobs.preset.custom">
          Custom
        </span>
      ) : null}
    </fieldset>
  );
}

function WiredBadge({ knob }: { knob: DevKnob }) {
  return (
    <span
      className="ds-badge"
      data-wired={knob.wired}
      title={`${WIRED_HELP[knob.wired]} (${knob.consumer})`}
      data-testid={`ds.knob.wired.${knob.key}`}
    >
      {WIRED_TEXT[knob.wired]}
    </span>
  );
}

function Switch({
  label,
  on,
  onChange,
  testId,
}: {
  label: string;
  on: boolean;
  onChange(on: boolean): void;
  testId: string;
}) {
  return (
    <button
      type="button"
      role="switch"
      aria-checked={on}
      aria-label={label}
      className="ds-switch"
      onClick={() => onChange(!on)}
      data-testid={testId}
    >
      <span className="ds-switch-knob" />
    </button>
  );
}

/** A name typed until Enter or blur; Rust says whether it fits. */
function NameField({ knob, value, onChange }: { knob: DevKnob; value: string; onChange(value: string): void }) {
  const [draft, setDraft] = useState<string | null>(null);
  const commit = () => {
    if (draft !== null && draft.trim() !== "" && draft.trim() !== value) onChange(draft.trim());
    setDraft(null);
  };
  const keys = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Enter") commit();
    else if (event.key === "Escape") {
      setDraft(null);
      event.preventDefault();
      event.stopPropagation();
    }
  };
  return (
    <input
      type="text"
      className="ds-text-field"
      aria-label={knob.title}
      spellCheck={false}
      value={draft ?? value}
      onChange={(event) => setDraft(event.currentTarget.value)}
      onBlur={commit}
      onKeyDown={keys}
      data-testid={`ds.knob.control.${knob.key}`}
    />
  );
}

/** Flag names forced on or off: one switch per flag, a remove, and a field to add one. */
function FlagsEditor({
  knob,
  value,
  onChange,
}: {
  knob: DevKnob;
  value: Record<string, boolean>;
  onChange(value: Record<string, boolean>): void;
}) {
  const [name, setName] = useState("");
  const entries = Object.entries(value);
  const add = () => {
    const flag = name.trim();
    if (!flag) return;
    onChange({ ...value, [flag]: true });
    setName("");
  };
  return (
    <div className="ds-flags" data-testid={`ds.knob.control.${knob.key}`}>
      {entries.map(([flag, on]) => (
        <div key={flag} className="ds-flag">
          <span className="ds-flag-name">{flag}</span>
          <Switch
            label={flag}
            on={on}
            onChange={(next) => onChange({ ...value, [flag]: next })}
            testId={`ds.knob.flag.${flag}`}
          />
          <button
            type="button"
            className="ds-row-reset"
            aria-label={`Remove ${flag}`}
            title={`Remove ${flag}`}
            onClick={() => {
              const next = { ...value };
              delete next[flag];
              onChange(next);
            }}
          >
            ×
          </button>
        </div>
      ))}
      <div className="ds-flag">
        <input
          type="text"
          className="ds-text-field"
          placeholder="flag.name"
          aria-label={`${knob.title}: add a flag`}
          spellCheck={false}
          value={name}
          onChange={(event) => setName(event.currentTarget.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter") add();
          }}
          data-testid={`ds.knob.flag.new`}
        />
        <button type="button" className="ds-button" disabled={!name.trim()} onClick={add}>
          Add
        </button>
      </div>
    </div>
  );
}

function KnobControl({ knob, value, store }: { knob: DevKnob; value: DevKnobValue; store: DebugSettingsStore }) {
  const set = (next: DevKnobValue) => void store.setKnob(knob.key, next);
  const testId = `ds.knob.control.${knob.key}`;
  switch (knob.kind) {
    case "toggle":
      return <Switch label={knob.title} on={value === true} onChange={set} testId={testId} />;
    case "int": {
      const min = knob.min ?? 0;
      const max = knob.max ?? 100;
      const step = knob.step ?? 1;
      return (
        <NumberField
          label={knob.title}
          value={typeof value === "number" ? value : min}
          limits={{ min, max, step, unit: "count" }}
          suffix={knob.unit ?? ""}
          onChange={(next) => set(Math.min(Math.max(Math.round(next), min), max))}
          testId={testId}
        />
      );
    }
    case "choice":
      return (
        <Select
          label={knob.title}
          value={typeof value === "string" ? value : ""}
          className="ds-select"
          options={(knob.choices ?? []).map((choice) => ({ value: choice, label: choice }))}
          onChange={set}
        />
      );
    case "name":
      return <NameField knob={knob} value={typeof value === "string" ? value : ""} onChange={set} />;
    case "flags":
      return (
        <FlagsEditor knob={knob} value={typeof value === "object" && value !== null ? value : {}} onChange={set} />
      );
  }
}

function defaultText(knob: DevKnob): string {
  const value = knob.default;
  if (knob.kind === "toggle") return value === true ? "Default: on" : "Default: off";
  if (knob.kind === "flags") return "Default: none";
  if (knob.kind === "int") return `Default: ${String(value)}${knob.unit ? ` ${knob.unit}` : ""}`;
  return `Default: ${String(value)}`;
}

function KnobRow({
  knob,
  devKnobs,
  problems,
  store,
  strings,
}: {
  knob: DevKnob;
  devKnobs: DevKnobsState;
  problems: DevKnobProblem[];
  store: DebugSettingsStore;
  strings: Strings;
}) {
  const changed = isChanged(devKnobs, knob.key);
  const reset = strings.t("settingsWindow.reset");
  return (
    <div
      className="ds-row"
      data-testid={`ds.knob.${knob.key}`}
      data-changed={changed ? "true" : undefined}
      data-wired={knob.wired}
    >
      <div className="ds-row-text">
        <div className="ds-row-label">
          <span className="ds-dot" aria-hidden="true" data-visible={changed ? "true" : undefined} />
          {knob.title}
          <WiredBadge knob={knob} />
        </div>
        <div className="ds-row-key">{knob.key}</div>
        {knob.help ? <div className="ds-row-help">{knob.help}</div> : null}
        {problems.map((problem, index) => (
          <div key={index} className="ds-row-problem" role="alert" data-testid={`ds.knob.problem.${knob.key}`}>
            {problem.message}
          </div>
        ))}
      </div>
      <div className="ds-row-control">
        <KnobControl knob={knob} value={valueOf(devKnobs, knob)} store={store} />
        <div className="ds-row-default">{defaultText(knob)}</div>
      </div>
      <button
        type="button"
        className="ds-row-reset"
        title={reset}
        aria-label={`${reset} ${knob.title}`}
        disabled={!changed}
        onClick={() => void store.setKnob(knob.key, null)}
        data-testid={`ds.knob.reset.${knob.key}`}
      >
        ↺
      </button>
    </div>
  );
}

function processText(process: DevKnobProcess | undefined): string {
  if (!process) return "not running";
  if (process.error) return `failed: ${process.error}`;
  if (!process.running) return "not running";
  return process.pid === undefined ? "running" : `running, pid ${process.pid}`;
}

/** The helper processes the knobs ask for: running, its pid, or why it failed. */
export function ProcessStatus({ processes, compact = false }: { processes: DevKnobProcess[]; compact?: boolean }) {
  const ids = [
    "load",
    "agents",
    ...processes.map((entry) => entry.id).filter((id) => id !== "load" && id !== "agents"),
  ];
  return (
    <div className="ds-processes" data-compact={compact ? "true" : undefined} data-testid="ds.knobs.processes">
      {ids.map((id) => {
        const process = processes.find((entry) => entry.id === id);
        const status = process?.error ? "error" : process?.running ? "running" : "stopped";
        return (
          <div key={id} className="ds-process" data-status={status} data-testid={`ds.knobs.process.${id}`}>
            <span className="ds-process-dot" aria-hidden="true" />
            <span className="ds-process-title">{PROCESS_TITLE[id] ?? id}</span>
            <span className="ds-process-state">{processText(process)}</span>
          </div>
        );
      })}
    </div>
  );
}

/** Debug Settings > Dev Knobs: every knob by catalog section, with the helper processes and data profile. */
export function DevKnobsPanel({
  devKnobs,
  store,
  strings,
}: {
  devKnobs: DevKnobsState;
  store: DebugSettingsStore;
  strings: Strings;
}) {
  const { read } = devKnobs;
  const fileProblems = read.problems.filter((problem) => !problem.key || !findKnob(devKnobs, problem.key));
  return (
    <div className="ds-knobs" data-testid="ds.knobs">
      <div className="ds-knobs-summary">
        <span className="ds-row-key" data-testid="ds.knobs.file">
          {devKnobs.file ?? "dev-knobs.json: none yet (every knob at its default)"}
        </span>
        <button type="button" className="ds-button" onClick={() => void store.showHud(true)} data-testid="ds.knobs.hud">
          Show HUD
        </button>
      </div>
      {fileProblems.length > 0 || devKnobs.notes.length > 0 ? (
        <div className="ds-knobs-messages">
          {fileProblems.map((problem, index) => (
            <div key={`p${index}`} className="ds-row-problem" role="alert" data-testid="ds.knobs.problem">
              {problem.key ? `${problem.key}: ${problem.message}` : problem.message}
            </div>
          ))}
          {devKnobs.notes.map((note, index) => (
            <div key={`n${index}`} className="ds-knobs-note" data-testid="ds.knobs.note">
              {note}
            </div>
          ))}
        </div>
      ) : null}
      {devKnobs.catalog.sections.map((section) => (
        <section
          key={section.id}
          className="ds-card"
          aria-label={section.title}
          data-testid={`ds.knobs.section.${section.id}`}
        >
          <h2 className="ds-card-title">{section.title}</h2>
          <div className="ds-card-body">
            {section.knobs.map((knob) => (
              <KnobRow
                key={knob.key}
                knob={knob}
                devKnobs={devKnobs}
                problems={read.problems.filter((problem) => problem.key === knob.key)}
                store={store}
                strings={strings}
              />
            ))}
            {section.id === "load" ? (
              <div className="ds-row">
                <ProcessStatus processes={devKnobs.processes} />
              </div>
            ) : null}
            {section.id === "data" ? (
              <div className="ds-row ds-profile" data-testid="ds.knobs.profile">
                <div className="ds-row-text">
                  <div className="ds-row-label">Running on profile “{devKnobs.profile}”</div>
                  <div className="ds-row-help">
                    A fresh install is a new empty profile: nothing is deleted, and the default profile comes back as it
                    was.
                  </div>
                </div>
                <div className="ds-hang-actions">
                  <button
                    type="button"
                    className="ds-button ds-destructive"
                    onClick={() => void store.switchProfile("fresh")}
                    data-testid="ds.knobs.profile.fresh"
                  >
                    Reset to Fresh Install
                  </button>
                  {devKnobs.profile !== "default" ? (
                    <button
                      type="button"
                      className="ds-button"
                      onClick={() => void store.switchProfile("default")}
                      data-testid="ds.knobs.profile.default"
                    >
                      Back to Default Profile
                    </button>
                  ) : null}
                </div>
              </div>
            ) : null}
          </div>
        </section>
      ))}
    </div>
  );
}

/** The floating HUD (`view: "hud"`): presets in a column, a few live switches, the processes. */
export function DevKnobsHud({
  devKnobs,
  store,
  error,
  connection,
}: {
  devKnobs: DevKnobsState;
  store: DebugSettingsStore;
  error?: string;
  connection: string;
}) {
  const toggles = HUD_TOGGLES.map((key) => findKnob(devKnobs, key)).filter((knob): knob is DevKnob => !!knob);
  const problems = devKnobs.read.problems;
  return (
    <div className="ds-hud" data-connection={connection} data-testid="ds.hud">
      <header className="ds-hud-head" data-titlebar="">
        <span className="ds-hud-title">{DEV_KNOBS_TITLE}</span>
        <span className="ds-count" data-testid="ds.hud.changed">
          {changedKnobCount(devKnobs)} changed
        </span>
        <button
          type="button"
          className="ds-row-reset"
          aria-label="Close HUD"
          title="Close HUD"
          onClick={() => void store.showHud(false)}
          data-testid="ds.hud.close"
        >
          ×
        </button>
      </header>
      <PresetBar devKnobs={devKnobs} store={store} vertical />
      <div className="ds-hud-toggles">
        {toggles.map((knob) => (
          <div key={knob.key} className="ds-hud-toggle" data-testid={`ds.hud.toggle.${knob.key}`}>
            <span className="ds-hud-toggle-title">{knob.title}</span>
            <WiredBadge knob={knob} />
            <Switch
              label={knob.title}
              on={valueOf(devKnobs, knob) === true}
              onChange={(on) => void store.setKnob(knob.key, on)}
              testId={`ds.knob.control.${knob.key}`}
            />
          </div>
        ))}
      </div>
      <ProcessStatus processes={devKnobs.processes} compact />
      {error || problems.length > 0 || devKnobs.notes.length > 0 ? (
        <div className="ds-knobs-messages">
          {error ? <div className="ds-row-problem">{error}</div> : null}
          {problems.map((problem, index) => (
            <div key={`p${index}`} className="ds-row-problem" data-testid="ds.knobs.problem">
              {problem.key ? `${problem.key}: ${problem.message}` : problem.message}
            </div>
          ))}
          {devKnobs.notes.map((note, index) => (
            <div key={`n${index}`} className="ds-knobs-note">
              {note}
            </div>
          ))}
        </div>
      ) : null}
    </div>
  );
}
