import type { AgentKind, Effort, MachineSize, PermissionMode } from "@cloud-ts/protocol";
import { useState } from "react";
import { sizeChoices, sizeFor, useCapabilities } from "../api/capabilities.ts";
import { type Choice, type Defaults, effortChoices, FACTORY_DEFAULTS, harnessChoices, loadDefaults, modeChoices, modelChoices, saveDefaults, valid } from "../catalog.ts";
import { ErrorNote, Field, Page, Section } from "../ui.tsx";
import { useSession } from "./state.ts";

// The hosted app's settings: the account and team it acts as, what a new chat starts with, and
// what this browser keeps. Accounts, teams and their members are managed at cmux.com.

function Select<T extends string>(p: { value: T; choices: Choice<T>[]; onChange: (v: T) => void }) {
  return (
    <select className="input" value={p.value} onChange={(e) => p.onChange(e.target.value as T)}>
      {p.choices.map((c) => (
        <option key={c.value} value={c.value} disabled={c.off}>
          {c.label}
        </option>
      ))}
    </select>
  );
}

export default function SettingsPage() {
  const { account, team, switchTeam, signOut, clearSaved } = useSession();
  const caps = useCapabilities().data;
  const [d, setD] = useState<Defaults>(loadDefaults);
  const [failed, setFailed] = useState(false);
  const set = (patch: Partial<Defaults>) => {
    const next = { ...d, ...patch };
    setD(next);
    saveDefaults(next);
  };
  const options = caps?.harnesses.find((h) => h.id === d.agent)?.options;
  const models = modelChoices(d.agent, options);
  return (
    <Page title="Settings">
      <Section title="Account">
        <dl className="props">
          <dt>Name</dt>
          <dd>{account.user.name || "Not set"}</dd>
          <dt>Email</dt>
          <dd>{account.user.email}</dd>
        </dl>
        <button type="button" className="btn" onClick={() => void signOut().then((done) => setFailed(!done))}>
          Sign out
        </button>
        <ErrorNote>{failed && "The server did not answer. The saved chats are gone from this browser, but you may still be signed in. Try again."}</ErrorNote>
      </Section>
      <Section title="Team" description="Your chats and machines are separate in each team, and private to you unless you share a chat.">
        <Select value={team} choices={account.teams.map((t) => ({ value: t.id, label: t.personal ? `${t.name} (personal)` : t.name }))} onChange={switchTeam} />
      </Section>
      <Section title="New chats" description="What a new chat starts with. Saved in this browser.">
        <div className="form">
          <Field label="Agent">
            <Select<AgentKind> value={d.agent} choices={harnessChoices(caps?.harnesses, d.agent)} onChange={(agent) => set({ agent, model: "", effort: "", mode: "default" })} />
          </Field>
          <Field label="Model">
            <Select value={d.model} choices={models.some((m) => m.value === d.model) ? models : [...models, { value: d.model, label: d.model }]} onChange={(model) => set({ model })} />
          </Field>
          <Field label="Effort">
            <Select<Effort | ""> value={valid(effortChoices(options), d.effort)} choices={effortChoices(options)} onChange={(effort) => set({ effort })} />
          </Field>
          <Field label="Mode">
            <Select<PermissionMode> value={valid(modeChoices(options), d.mode)} choices={modeChoices(options)} onChange={(mode) => set({ mode })} />
          </Field>
          <Field label="Machine size">
            <Select<MachineSize> value={sizeFor(caps, d.size)} choices={sizeChoices(caps)} onChange={(size) => set({ size })} />
          </Field>
          <div>
            <button type="button" className="btn ghost" onClick={() => set(FACTORY_DEFAULTS)}>
              Reset
            </button>
          </div>
        </div>
      </Section>
      <Section title="This browser" description="Lists, recent chats and drafts are kept here so that the app opens at once. Signing out removes them.">
        <button type="button" className="btn" onClick={clearSaved}>
          Clear saved chats
        </button>
      </Section>
    </Page>
  );
}
