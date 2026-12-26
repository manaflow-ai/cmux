import type { AgentKind, CreateThreadRequest, Effort, MachineSize, PermissionMode, PromptPart } from "@cloud-ts/protocol";
import { useEffect, useMemo, useState } from "react";
import { type Capabilities, sizeChoices, sizeFor } from "../api/capabilities.ts";
import { projects } from "../api/features.ts";
import { useResource } from "../api/http.ts";
import { effortChoices, harnessChoices, loadDefaults, modeChoices, modelChoices, parseRepo, valid } from "../catalog.ts";
import { Composer } from "../composer.tsx";
import { machineWords } from "../refusal.ts";
import { navigate } from "../router.tsx";
import { store, useLists } from "../store.ts";
import { Pick, RefusalNote } from "../ui.tsx";

// A new chat: one box, and the choices for the run. The pickers come from the server's
// capabilities, so opening this page starts no machine; sending the first message does.

export function NewChatPage({ caps, blocked }: { caps: Capabilities | undefined; blocked?: string }) {
  const q = useMemo(() => new URLSearchParams(location.search), []);
  const d = useMemo(loadDefaults, []);
  const lists = useLists();
  const sharing = caps?.features.chatShares === true;
  const [agent, setAgent] = useState<AgentKind>(d.agent);
  const [model, setModel] = useState(d.model);
  const [effort, setEffort] = useState<Effort | "">(d.effort);
  const [mode, setMode] = useState<PermissionMode>(d.mode);
  const [picked, setSize] = useState<MachineSize>(d.size);
  const [repo, setRepo] = useState(q.get("repo") ?? "");
  const [machineId, setMachineId] = useState(q.get("machine") ?? "");
  const [projectId, setProjectId] = useState(q.get("project") ?? "");
  const projectList = useResource("projects", projects.list);

  useEffect(() => {
    document.title = "New chat · cmux";
  }, []);

  const chosen = caps?.harnesses.find((h) => h.id === agent);
  const options = chosen?.options;
  const agents = useMemo(() => harnessChoices(caps?.harnesses, agent), [caps, agent]);
  const models = useMemo(() => {
    const base = modelChoices(agent, options);
    return base.some((c) => c.value === model) ? base : [...base, { value: model, label: model }];
  }, [agent, options, model]);
  const efforts = useMemo(() => effortChoices(options), [options]);
  const modes = useMemo(() => modeChoices(options), [options]);
  const effortNow = valid(efforts, effort);
  const modeNow = valid(modes, mode);
  const size = sizeFor(caps, picked);

  const machines = Object.values(lists.machines).filter((m) => !m.pooled && m.state !== "deleted" && m.state !== "error");
  const machine = machines.some((m) => m.id === machineId) ? machineId : "";
  const parsedRepo = repo.trim() ? parseRepo(repo) : null;
  const repoBad = !!repo.trim() && !parsedRepo;
  // The plan's machine limit stops a new machine, not a chat on one there is.
  const refused = machine && blocked === "cloud_machine_limit" ? undefined : blocked;

  function send(prompt: string, _how: "send" | "steer", content: PromptPart[]) {
    const req: CreateThreadRequest = { prompt, agent, mode: modeNow };
    if (content.length) req.content = content;
    if (model) req.model = model;
    if (effortNow) req.effort = effortNow;
    if (machine) req.machineId = machine;
    else req.size = size;
    if (parsedRepo) req.repo = parsedRepo;
    if (projectId) req.projectId = projectId;
    navigate(`/t/${store().createThread(req)}`);
  }

  return (
    <div className="page new-thread">
      <div className="new-thread-inner">
        <h1>What should the agent do?</h1>
        {refused && <RefusalNote code={refused} message="" />}
        <Composer placeholder="Describe a task or ask a question" autoFocus={!matchMedia("(pointer: coarse)").matches} draftKey="new" sendLabel="Start" disabled={repoBad || !!refused} images={chosen?.caps?.images} onSend={send}>
          <Pick
            label="Agent"
            value={agent}
            choices={agents}
            onChange={(a) => {
              setAgent(a);
              setModel("");
            }}
          />
          <Pick label="Model" value={model} choices={models} onChange={setModel} />
          <Pick label="Effort" value={effortNow} choices={efforts} onChange={setEffort} />
          <Pick label="Mode" value={modeNow} choices={modes} onChange={setMode} />
        </Composer>
        <div className="new-thread-where">
          <label className="pick">
            <span>Repository</span>
            <input className={`input sm${repoBad ? " bad" : ""}`} value={repo} placeholder="owner/name (optional)" autoCapitalize="off" autoCorrect="off" spellCheck={false} onChange={(e) => setRepo(e.target.value)} aria-invalid={repoBad} />
          </label>
          <Pick
            label="Machine"
            value={machine}
            choices={[{ value: "", label: "New machine" }, ...machines.map((m) => ({ value: m.id, label: `${m.name} (${machineWords(m.state)})` }))]}
            onChange={setMachineId}
          />
          {!machine && <Pick label="Size" value={size} choices={sizeChoices(caps)} onChange={setSize} />}
          {!!projectList.data?.projects.length && (
            <Pick label="Project" value={projectId} choices={[{ value: "", label: parsedRepo ? "From repository" : "None" }, ...projectList.data.projects.map((p) => ({ value: p.id, label: p.name }))]} onChange={setProjectId} />
          )}
        </div>
        {repoBad && <p className="small bad-text">Write the repository as owner/name, or paste its GitHub URL.</p>}
        <p className="muted small">{sharing ? "Chats are private to you until you share one." : "Chats are private to you. Nobody else in the team can see them."}</p>
      </div>
    </div>
  );
}
