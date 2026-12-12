import { useEffect, useMemo, useState } from "react";
import type { AgentKind, Effort, MachineSize, PermissionMode } from "@cloud-ts/protocol";
import * as accounts from "../api/accounts.ts";
import { invalidate, setToken, token, useResource } from "../api/http.ts";
import * as environments from "../api/environments.ts";
import * as harnesses from "../api/harnesses.ts";
import { type Defaults, effortChoices, FACTORY_DEFAULTS, harnessChoices, loadDefaults, modeChoices, modelChoices, saveDefaults, SIZE_CHOICES } from "../catalog.ts";
import { navigate } from "../router.tsx";
import { forgetSavedThreads, stopSaving } from "../store.ts";

/** Before leaving the page for another account or team: drop this browser's copies and write no new ones. */
function forgetSaved() {
  stopSaving();
  forgetSavedThreads(localStorage, sessionStorage);
}
import { dateTime, Empty, ErrorNote, Field, Loaded, Page, Section, Tabs, Unavailable, useAction } from "../ui.tsx";

type Tab = "profile" | "team" | "tokens" | "defaults";
const TABS: { id: Tab; label: string }[] = [
  { id: "profile", label: "Profile" },
  { id: "team", label: "Team" },
  { id: "tokens", label: "API tokens" },
  { id: "defaults", label: "Defaults" },
];

export default function SettingsPage({ params }: { params: Record<string, string> }) {
  const tab = (TABS.some((t) => t.id === params.tab) ? params.tab : "profile") as Tab;
  const me = useResource("me", accounts.me, 30_000);
  return (
    <Page title="Settings">
      <Tabs tabs={TABS} value={tab} onChange={(t) => navigate(`/app/settings/${t}`)} />
      {tab === "profile" && <Profile me={me.data} />}
      {tab === "team" && <TeamTab me={me.data} />}
      {tab === "tokens" && <Tokens />}
      {tab === "defaults" && <DefaultsTab />}
    </Page>
  );
}

function Profile({ me }: { me: accounts.Me | undefined }) {
  const p = me?.principal;
  const [tok, setTok] = useState("");
  return (
    <>
      <Section title="You">
        {me ? (
          <>
            <dl className="props">
              {me.user?.email && (
                <>
                  <dt>Email</dt>
                  <dd>{me.user.email}</dd>
                </>
              )}
              <dt>User</dt>
              <dd>{me.user?.name ?? p?.userId ?? "Not signed in"}</dd>
              <dt>Team</dt>
              <dd>{me.team?.name ?? p?.teamId ?? ""}</dd>
              <dt>Role</dt>
              <dd>{me.team?.role ?? p?.role ?? ""}</dd>
            </dl>
            {/* No route changes a person's name: it comes from sign-up or the identity provider. */}
            {!me.user && <div className="muted small">This server runs without accounts: everyone with access acts as one local admin.</div>}
          </>
        ) : (
          <div className="skeleton" />
        )}
      </Section>
      <Section title="This browser" description="How this browser signs in to the server, and what it keeps for fast loading.">
        <form
          className="toolbar"
          onSubmit={(e) => {
            e.preventDefault();
            setToken(tok.trim() || null);
            location.reload();
          }}
        >
          <input className="input grow" type="password" autoComplete="off" placeholder={token() ? "An API token is saved. Paste another to replace it." : "API token"} value={tok} onChange={(e) => setTok(e.target.value)} aria-label="API token" />
          <button type="submit" className="btn" disabled={!tok.trim() && !token()}>
            {tok.trim() ? "Save token" : "Forget token"}
          </button>
          <button
            type="button"
            className="btn ghost"
            title="Removes the copies of thread lists and transcripts this browser keeps"
            onClick={() => {
              forgetSaved();
              location.reload();
            }}
          >
            Clear saved threads
          </button>
          {me?.user && (
            <button
              type="button"
              className="btn ghost"
              onClick={async () => {
                await accounts.logout();
                setToken(null);
                forgetSaved();
                location.assign("/app/sign-in");
              }}
            >
              Sign out
            </button>
          )}
        </form>
      </Section>
    </>
  );
}

function TeamTab({ me }: { me: accounts.Me | undefined }) {
  // Only a caller with an account has a team with members; a local server has one team and no list.
  const teamId = me?.team?.id ?? null;
  const selfId = me?.user?.id;
  const members = useResource(teamId ? `team.${teamId}` : null, () => accounts.members(teamId!), 10_000);
  const act = useAction();
  const [email, setEmail] = useState("");
  const [role, setRole] = useState<accounts.Role>("member");
  const [name, setName] = useState<string | null>(null);
  const [newTeam, setNewTeam] = useState("");
  const admin = me?.team?.role === "admin";
  if (!me) return <div className="skeleton" />;
  if (!teamId) {
    return (
      <Section title="Members" description="People who see this team's threads, machines and knowledge.">
        <Unavailable what="Team management">This server runs with one local team.</Unavailable>
      </Section>
    );
  }
  const refresh = () => invalidate(`team.${teamId}`);
  // Another team is another set of threads, machines and knowledge: reload into it.
  const enter = async (id: string) => {
    if (await act.run(() => accounts.switchTeam(id))) {
      forgetSaved();
      location.assign("/app/settings/team");
    }
  };
  return (
    <>
      <Section title="Your teams" description="Each team has its own threads, machines, knowledge and members.">
        <div className="table">
          {(me.teams ?? []).map((t) => (
            <div key={t.id} className="table-row static">
              <span className="grow ellipsis">{t.name}</span>
              <span className="tag">{t.role}</span>
              {t.id === teamId ? (
                <span className="muted small">current</span>
              ) : (
                <button type="button" className="btn sm" disabled={act.pending} onClick={() => void enter(t.id)}>
                  Switch
                </button>
              )}
            </div>
          ))}
        </div>
        <form
          className="toolbar"
          onSubmit={async (e) => {
            e.preventDefault();
            const r = await act.run(() => accounts.createTeam(newTeam.trim()));
            if (r) await enter(r.team.id);
          }}
        >
          <input className="input grow" required placeholder="New team name" value={newTeam} onChange={(e) => setNewTeam(e.target.value)} aria-label="New team name" />
          <button type="submit" className="btn" disabled={act.pending || !newTeam.trim()}>
            Create team
          </button>
        </form>
      </Section>
      {me?.team && (
        <Section title="Team name">
          <form
            className="toolbar"
            onSubmit={async (e) => {
              e.preventDefault();
              if (name?.trim() && (await act.run(() => accounts.renameTeam(teamId, name.trim())))) {
                setName(null);
                invalidate("me");
              }
            }}
          >
            <input className="input grow" aria-label="Team name" disabled={!admin} value={name ?? me.team.name} onChange={(e) => setName(e.target.value)} />
            <button type="submit" className="btn" disabled={!admin || act.pending || name === null}>
              Rename
            </button>
          </form>
        </Section>
      )}
      <Section title="Members" description="People who see this team's threads, machines and knowledge.">
        <Loaded r={members} what="Team management" unavailable="This server runs with one local team.">
          {(d) => (
            <>
              <div className="table">
                {d.members.map((m) => (
                  <div key={m.userId} className="table-row static">
                    <span className="grow ellipsis">
                      {m.name ?? m.email ?? m.userId}
                      {m.name && m.email && <span className="muted"> {m.email}</span>}
                    </span>
                    <select
                      className="input sm"
                      value={m.role}
                      disabled={!admin || act.pending || m.userId === selfId}
                      aria-label="Role"
                      onChange={async (e) => {
                        if (await act.run(() => accounts.setRole(teamId, m.userId, e.target.value as accounts.Role))) refresh();
                      }}
                    >
                      <option value="admin">Admin</option>
                      <option value="member">Member</option>
                    </select>
                    {admin && m.userId !== selfId && (
                      <button
                        type="button"
                        className="btn sm ghost"
                        disabled={act.pending}
                        onClick={async () => {
                          if (window.confirm(`Remove ${m.name ?? m.email ?? m.userId} from the team?`) && (await act.run(() => accounts.removeMember(teamId, m.userId)))) refresh();
                        }}
                      >
                        Remove
                      </button>
                    )}
                  </div>
                ))}
                {d.invites.map((i) => (
                  <div key={i.email} className="table-row static">
                    <span className="grow ellipsis">
                      {i.email} <span className="muted">invited {dateTime(i.createdAt)}</span>
                    </span>
                    <span className="tag">{i.role}</span>
                    {admin && (
                      <button
                        type="button"
                        className="btn sm ghost"
                        disabled={act.pending}
                        onClick={async () => {
                          if (await act.run(() => accounts.revokeInvite(teamId, i.email))) refresh();
                        }}
                      >
                        Revoke
                      </button>
                    )}
                  </div>
                ))}
              </div>
              {admin && (
                <form
                  className="toolbar"
                  onSubmit={async (e) => {
                    e.preventDefault();
                    if (await act.run(() => accounts.invite(teamId, email.trim(), role))) {
                      setEmail("");
                      refresh();
                    }
                  }}
                >
                  <input className="input grow" type="email" required placeholder="Email to invite" value={email} onChange={(e) => setEmail(e.target.value)} aria-label="Email to invite" />
                  <select className="input" value={role} onChange={(e) => setRole(e.target.value as accounts.Role)} aria-label="Role">
                    <option value="member">Member</option>
                    <option value="admin">Admin</option>
                  </select>
                  <button type="submit" className="btn primary" disabled={act.pending}>
                    Invite
                  </button>
                </form>
              )}
            </>
          )}
        </Loaded>
        <ErrorNote>{act.error}</ErrorNote>
      </Section>
    </>
  );
}

function Tokens() {
  const list = useResource("tokens", accounts.tokens, 10_000);
  const act = useAction();
  const [name, setName] = useState("");
  const [secret, setSecret] = useState<string | null>(null);
  return (
    <Section title="API tokens" description="For scripts, the command line and MCP clients. A token acts as you in this team.">
      <Loaded r={list} what="API tokens" unavailable="This server takes one token from its own configuration. Enter it under Profile, This browser.">
        {(d) => (
          <>
            {secret && (
              <div className="note">
                Copy this token now. It is not shown again.
                <pre className="pre-wrap">{secret}</pre>
                <button type="button" className="btn sm" onClick={() => void navigator.clipboard?.writeText(secret)}>
                  Copy
                </button>
              </div>
            )}
            {d.tokens.length ? (
              <div className="table">
                {d.tokens.map((t) => (
                  <div key={t.id} className="table-row static">
                    <span className="grow ellipsis">
                      {t.name}
                      <span className="muted"> {t.hint}</span>
                    </span>
                    <span className="muted small">
                      made {dateTime(t.createdAt)}
                      {t.lastUsedAt ? ` · used ${dateTime(t.lastUsedAt)}` : " · never used"}
                    </span>
                    <button
                      type="button"
                      className="btn sm ghost"
                      disabled={act.pending}
                      onClick={async () => {
                        if (window.confirm(`Revoke the token "${t.name}"? Anything using it stops working.`) && (await act.run(() => accounts.revokeToken(t.id)))) {
                          if (secret?.startsWith(t.hint.replace(/…$/, ""))) setSecret(null); // the shown secret was this token's
                          invalidate("tokens");
                        }
                      }}
                    >
                      Revoke
                    </button>
                  </div>
                ))}
              </div>
            ) : (
              <Empty title="No tokens yet" />
            )}
            <form
              className="toolbar"
              onSubmit={async (e) => {
                e.preventDefault();
                const r = await act.run(() => accounts.createToken(name.trim()));
                if (r) {
                  setSecret(r.token);
                  setName("");
                  invalidate("tokens");
                }
              }}
            >
              <input className="input grow" required placeholder="What is this token for?" value={name} onChange={(e) => setName(e.target.value)} aria-label="Token name" />
              <button type="submit" className="btn primary" disabled={act.pending || !name.trim()}>
                Create token
              </button>
            </form>
          </>
        )}
      </Loaded>
      <ErrorNote>{act.error}</ErrorNote>
    </Section>
  );
}

function DefaultsTab() {
  const [d, setD] = useState<Defaults>(loadDefaults);
  useEffect(() => saveDefaults(d), [d]);
  const set = <K extends keyof Defaults>(k: K, v: Defaults[K]) => setD((prev) => ({ ...prev, [k]: v }));
  // The same lists the new-thread page offers: what machines report, the built-in ones until then.
  const reported = useResource("harnesses:", () => harnesses.list(), 30_000);
  const envs = useResource("environments", environments.list, 30_000);
  const chosen = reported.data?.harnesses.find((h) => h.id === d.agent);
  const options = chosen?.options;
  const agents = useMemo(() => harnessChoices(reported.data?.harnesses, d.agent), [reported.data, d.agent]);
  const models = useMemo(() => modelChoices(d.agent, options), [d.agent, options]);
  const efforts = useMemo(() => effortChoices(options), [options]);
  const modes = useMemo(() => modeChoices(options), [options]);
  const keep = <T extends { value: string; label: string }>(list: T[], v: string): T[] => (list.some((c) => c.value === v) ? list : [...list, { value: v, label: v } as T]);

  // Start the chosen harness once when no machine has reported its lists yet.
  const needsProbe = !!chosen?.available && !chosen.options && !chosen.error;
  useEffect(() => {
    if (!needsProbe) return;
    const timers: ReturnType<typeof setTimeout>[] = [];
    void harnesses.probe(d.agent).then((r) => {
      if (r.ok) for (const ms of [400, 1200, 3000, 7000]) timers.push(setTimeout(() => invalidate("harnesses:"), ms));
    });
    return () => timers.forEach(clearTimeout);
  }, [needsProbe, d.agent]);

  return (
    <Section title="New thread defaults" description="What the new-thread page starts with. Saved in this browser.">
      <div className="form">
        <Field label="Agent" hint={chosen && !chosen.available ? "No machine has this agent installed right now." : undefined}>
          <select className="input" value={d.agent} onChange={(e) => setD({ ...d, agent: e.target.value as AgentKind, model: "", effort: "", mode: "default" })}>
            {agents.map((h) => (
              <option key={h.value} value={h.value}>
                {h.label}
              </option>
            ))}
          </select>
        </Field>
        <Field label="Model" hint={options ? undefined : "The agent's own list appears once a machine has started it. Any model id can be typed in on the new-thread page."}>
          <select className="input" value={d.model} onChange={(e) => set("model", e.target.value)}>
            {keep(models, d.model).map((m) => (
              <option key={m.value} value={m.value}>
                {m.label}
              </option>
            ))}
          </select>
        </Field>
        <Field label="Effort">
          <select className="input" value={d.effort} onChange={(e) => set("effort", e.target.value as Effort | "")}>
            {keep(efforts, d.effort).map((x) => (
              <option key={x.value} value={x.value}>
                {x.label}
              </option>
            ))}
          </select>
        </Field>
        <Field label="Mode" hint={modes.find((m) => m.value === d.mode)?.hint}>
          <select className="input" value={d.mode} onChange={(e) => set("mode", e.target.value as PermissionMode)}>
            {keep(modes, d.mode).map((x) => (
              <option key={x.value} value={x.value}>
                {x.label}
              </option>
            ))}
          </select>
        </Field>
        <Field label="Machine size">
          <select className="input" value={d.size} onChange={(e) => set("size", e.target.value as MachineSize)}>
            {SIZE_CHOICES.map((x) => (
              <option key={x.value} value={x.value}>
                {x.label} · {x.hint}
              </option>
            ))}
          </select>
        </Field>
        {!!envs.data?.environments.length && (
          <Field label="Environment">
            <select className="input" value={d.environmentId} onChange={(e) => set("environmentId", e.target.value)}>
              <option value="">None</option>
              {envs.data.environments.map((e) => (
                <option key={e.id} value={e.id}>
                  {e.name}
                </option>
              ))}
            </select>
          </Field>
        )}
        <div>
          <button type="button" className="btn ghost" onClick={() => setD(FACTORY_DEFAULTS)}>
            Reset to the original defaults
          </button>
        </div>
      </div>
    </Section>
  );
}
