import { useEffect, useMemo, useState } from "react";
import type { AgentKind, CreateThreadRequest, Effort, MachineSize, PermissionMode, PromptPart } from "@cloud-ts/protocol";
import * as environments from "../api/environments.ts";
import { projects } from "../api/features.ts";
import * as github from "../api/github.ts";
import * as harnesses from "../api/harnesses.ts";
import { invalidate, useResource } from "../api/http.ts";
import { type Choice, effortChoices, harnessChoices, loadDefaults, modeChoices, modelChoices, parseRepo, SIZE_CHOICES, valid } from "../catalog.ts";
import { Composer } from "../composer.tsx";
import { navigate } from "../router.tsx";
import { type Lists, store, useLists } from "../store.ts";

// The landing page: one box and the choices for the run. Sending makes the thread locally and
// opens the chat view in the same frame; the server's answer and the machine catch up there.

function Pick<T extends string>(p: { label: string; value: T; choices: Choice<T>[]; onChange: (v: T) => void; disabled?: boolean; title?: string; missingLabel?: string }) {
  return (
    <label className="pick" title={p.title ?? p.choices.find((c) => c.value === p.value)?.hint}>
      <span>{p.label}</span>
      <select value={p.value} disabled={p.disabled} onChange={(e) => p.onChange(e.target.value as T)}>
        {p.missingLabel && <option value={p.value} disabled>{p.missingLabel}</option>}
        {p.choices.map((c) => (
          <option key={c.value} value={c.value}>
            {c.label}
          </option>
        ))}
      </select>
    </label>
  );
}

const CUSTOM = "__custom__";

export function NewThreadPage() {
  return <NewThreadForm lists={useLists()} search={location.search} />;
}

export function NewThreadForm({ lists, search }: { lists: Pick<Lists, "machines" | "loaded" | "initialLoadFailed">; search: string }) {
  const q = useMemo(() => new URLSearchParams(search), [search]);
  const d = useMemo(loadDefaults, []);
  const [agent, setAgent] = useState<AgentKind>(d.agent);
  const [model, setModel] = useState(d.model);
  const [customModel, setCustomModel] = useState(false);
  const [effort, setEffort] = useState<Effort | "">(d.effort);
  const [mode, setMode] = useState<PermissionMode>(d.mode);
  const [size, setSize] = useState<MachineSize>(d.size);
  const [repo, setRepo] = useState(q.get("repo") ?? "");
  const [environmentId, setEnvironmentId] = useState(q.get("environment") ?? d.environmentId);
  const [machineId, setMachineId] = useState(q.get("machine") ?? "");
  const [projectId, setProjectId] = useState(q.get("project") ?? "");

  useEffect(() => {
    document.title = "New thread · cmux cloud";
  }, []);

  // Optional data: each fills its picker when the server has the route, and is skipped otherwise.
  const envs = useResource("environments", environments.list, 30_000);
  const repos = useResource("github.repos", () => github.repos(), 60_000);
  const projectList = useResource("projects", projects.list);

  // What machines report (the chosen machine's view when one is chosen): which harnesses are
  // installed, and each one's models, efforts and modes once it has been started somewhere.
  // Until the route answers, or for a harness with no report yet, the built-in lists (catalog.ts).
  const reported = useResource(`harnesses:${machineId}`, () => harnesses.list(machineId || undefined), 30_000);
  const agents = useMemo(() => harnessChoices(reported.data?.harnesses, agent), [reported.data, agent]);
  const chosen = reported.data?.harnesses.find((h) => h.id === agent);
  const options = chosen?.options;

  const machines = Object.values(lists.machines).filter((m) => !m.pooled && m.state !== "deleted" && m.state !== "error");
  // The first render can contain only cached machines. Keep an explicit target until
  // the server confirms it or the user chooses a replacement, including New machine.
  const missing = !!machineId && !machines.some((m) => m.id === machineId);
  const unconfirmed = !!machineId && !lists.loaded;
  const blocked = unconfirmed || missing;
  const missingLabel = lists.initialLoadFailed ? "Unconfirmed machine" : unconfirmed ? "Checking machine…" : "Unavailable machine";

  // A harness reports its models, efforts and modes once a machine has started it. One that is
  // installed but was never started is started once now (a probe), and the lists fill in.
  const needsProbe = !blocked && !!chosen?.available && !chosen.options && !chosen.error;
  useEffect(() => {
    if (!needsProbe) return;
    let live = true;
    const timers: ReturnType<typeof setTimeout>[] = [];
    void harnesses.probe(agent, machineId || undefined).then((r) => {
      if (!r.ok || !live) return;
      for (const ms of [400, 1200, 3000, 7000, 15000]) timers.push(setTimeout(() => invalidate(`harnesses:${machineId}`), ms));
    });
    return () => {
      live = false;
      for (const t of timers) clearTimeout(t);
    };
  }, [needsProbe, agent, machineId]);
  const models: Choice[] = useMemo(() => {
    const base = modelChoices(agent, options);
    return [...base, ...(model && !base.some((c) => c.value === model) ? [{ value: model, label: model }] : []), { value: CUSTOM, label: "Other…" }];
  }, [agent, options, model]);
  const efforts = useMemo(() => effortChoices(options), [options]);
  const modes = useMemo(() => modeChoices(options), [options]);
  // A saved effort or mode this harness does not offer falls back to its default.
  const effortNow = valid(efforts, effort);
  const modeNow = valid(modes, mode);

  const parsedRepo = repo.trim() ? parseRepo(repo) : null;
  const repoBad = !!repo.trim() && !parsedRepo;

  function send(prompt: string, _how: "send" | "steer", content: PromptPart[]) {
    const req: CreateThreadRequest = { prompt, agent, mode: modeNow };
    if (content.length) req.content = content;
    if (model) req.model = model;
    if (effortNow) req.effort = effortNow;
    if (machineId) req.machineId = machineId;
    else req.size = size;
    if (parsedRepo) req.repo = parsedRepo;
    if (environmentId && !machineId) req.environmentId = environmentId;
    if (projectId) req.projectId = projectId;
    navigate(`/t/${store().createThread(req)}`);
  }

  return (
    <div className="page new-thread">
      <div className="new-thread-inner">
        <h1>What should the agent do?</h1>
        <Composer placeholder="Describe a task, paste an error, or ask a question" autoFocus draftKey="new" sendLabel="Start" disabled={repoBad || blocked} images={chosen?.caps?.images} onSend={send}>
          <Pick
            label="Agent"
            value={agent}
            choices={agents}
            onChange={(a) => {
              setAgent(a);
              setModel("");
              setCustomModel(false);
            }}
          />
          {customModel ? (
            <label className="pick">
              <span>Model</span>
              <input className="input sm" autoFocus value={model} placeholder="model id" onChange={(e) => setModel(e.target.value.trim())} onBlur={() => setCustomModel(false)} />
            </label>
          ) : (
            <Pick label="Model" value={model} choices={models} onChange={(v) => (v === CUSTOM ? (setModel(""), setCustomModel(true)) : setModel(v))} />
          )}
          <Pick label="Effort" value={effortNow} choices={efforts} onChange={setEffort} />
          <Pick label="Mode" value={modeNow} choices={modes} onChange={setMode} />
        </Composer>

        <div className="new-thread-where">
          <label className="pick">
            <span>Repository</span>
            <input
              className={`input sm${repoBad ? " bad" : ""}`}
              list="repo-list"
              value={repo}
              placeholder="owner/name (optional)"
              onChange={(e) => setRepo(e.target.value)}
              aria-invalid={repoBad}
            />
            <datalist id="repo-list">{repos.data?.repos.map((r) => <option key={`${r.owner}/${r.name}`} value={`${r.owner}/${r.name}`} />)}</datalist>
          </label>
          <Pick
            label="Machine"
            value={machineId}
            missingLabel={missing ? missingLabel : undefined}
            choices={[
              { value: "", label: "New machine" },
              ...machines.map((m) => ({ value: m.id, label: `${m.name} (${lists.loaded ? m.state : "unconfirmed"})` })),
            ]}
            onChange={setMachineId}
          />
          <Pick label="Size" value={size} choices={SIZE_CHOICES} onChange={setSize} disabled={!!machineId} title={machineId ? "The chosen machine keeps its size" : undefined} />
          {envs.data ? (
            <Pick
              label="Environment"
              value={environmentId}
              disabled={!!machineId}
              choices={[{ value: "", label: "None" }, ...envs.data.environments.map((e) => ({ value: e.id, label: e.status === "ready" ? e.name : `${e.name} (${e.status})` }))]}
              onChange={setEnvironmentId}
            />
          ) : (
            <label className="pick" title={envs.unavailable ? "Environments are not available on this server" : undefined}>
              <span>Environment</span>
              <select disabled value="">
                <option value="">{envs.unavailable ? "Not available" : "None"}</option>
              </select>
            </label>
          )}
          {!!projectList.data?.projects.length && (
            <Pick
              label="Project"
              value={projectId}
              choices={[{ value: "", label: parsedRepo ? "From repository" : "None" }, ...projectList.data.projects.map((p) => ({ value: p.id, label: p.name }))]}
              onChange={setProjectId}
            />
          )}
        </div>
        {repoBad && <p className="small bad-text">Write the repository as owner/name, or paste its GitHub URL.</p>}
        {lists.initialLoadFailed && (
          <p role="status" className="small bad-text">
            Could not load the machine list.{" "}
            <button type="button" className="btn sm" onClick={() => void store().refreshLists()}>Retry machine list</button>
          </p>
        )}
        {unconfirmed ? (
          !lists.initialLoadFailed && <p role="status" className="muted small">Checking machine…</p>
        ) : missing ? (
          <p role="status" className="small bad-text">This machine is unavailable. Choose another machine or select New machine.</p>
        ) : (
          <p className="muted small">
            {machineId ? "Starts on the chosen machine." : "Starts on a warm spare when one is ready, so the first answer does not wait for a machine to boot."} Enter sends, Shift+Enter makes a new
            line.
          </p>
        )}
      </div>
    </div>
  );
}
