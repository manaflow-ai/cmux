import { useEffect, useState } from "react";
import type { AgentKind, Effort, MachineSize, PermissionMode } from "@cloud-ts/protocol";
import * as accounts from "../api/accounts.ts";
import { invalidate, setToken, token, useResource } from "../api/http.ts";
import { type Defaults, EFFORTS, FACTORY_DEFAULTS, HARNESSES, loadDefaults, modelsOf, MODES, saveDefaults, SIZE_CHOICES } from "../catalog.ts";
import { navigate } from "../router.tsx";
import { dateTime, Empty, ErrorNote, Field, Loaded, Page, Section, Tabs, useAction } from "../ui.tsx";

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
  const [name, setName] = useState<string | null>(null);
  const save = useAction();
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
              <dd>{p?.role ?? ""}</dd>
            </dl>
            {me.user ? (
              <form
                className="toolbar"
                onSubmit={async (e) => {
                  e.preventDefault();
                  if (name?.trim() && (await save.run(() => accounts.updateMe({ name: name.trim() })))) {
                    setName(null);
                    invalidate("me");
                  }
                }}
              >
                <input className="input grow" aria-label="Display name" value={name ?? me.user.name ?? ""} onChange={(e) => setName(e.target.value)} />
                <button type="submit" className="btn" disabled={save.pending || name === null}>
                  Save name
                </button>
              </form>
            ) : (
              <div className="muted small">This server runs without accounts: everyone with access acts as one local admin.</div>
            )}
            <ErrorNote>{save.error}</ErrorNote>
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
              for (const k of Object.keys(localStorage)) if (k.startsWith("cloud-ts.t.") || k === "cloud-ts.lists") localStorage.removeItem(k);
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
  const teamId = me?.team?.id ?? me?.principal?.teamId ?? null;
  const members = useResource(teamId ? `team.${teamId}` : null, () => accounts.members(teamId!), 10_000);
  const act = useAction();
  const [email, setEmail] = useState("");
  const [role, setRole] = useState<accounts.Member["role"]>("member");
  const [name, setName] = useState<string | null>(null);
  const admin = me?.principal?.role === "admin";
  if (!teamId) return <div className="skeleton" />;
  const refresh = () => invalidate(`team.${teamId}`);
  return (
    <>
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
                      disabled={!admin || act.pending || m.userId === me?.principal?.userId}
                      aria-label="Role"
                      onChange={async (e) => {
                        if (await act.run(() => accounts.setRole(teamId, m.userId, e.target.value as accounts.Member["role"]))) refresh();
                      }}
                    >
                      <option value="admin">Admin</option>
                      <option value="member">Member</option>
                    </select>
                    {admin && m.userId !== me?.principal?.userId && (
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
                {d.invites?.map((i) => (
                  <div key={i.id} className="table-row static">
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
                          if (await act.run(() => accounts.revokeInvite(teamId, i.id))) refresh();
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
                  <select className="input" value={role} onChange={(e) => setRole(e.target.value as accounts.Member["role"])} aria-label="Role">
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
                      {t.prefix && <span className="muted"> {t.prefix}…</span>}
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
                        if (window.confirm(`Revoke the token "${t.name}"? Anything using it stops working.`) && (await act.run(() => accounts.revokeToken(t.id)))) invalidate("tokens");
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
                  setSecret(r.secret);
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
  return (
    <Section title="New thread defaults" description="What the new-thread page starts with. Saved in this browser.">
      <div className="form">
        <Field label="Agent">
          <select className="input" value={d.agent} onChange={(e) => setD({ ...d, agent: e.target.value as AgentKind, model: "" })}>
            {HARNESSES.map((h) => (
              <option key={h.value} value={h.value}>
                {h.label}
              </option>
            ))}
          </select>
        </Field>
        <Field label="Model" hint="Leave empty for the agent's own default.">
          <input className="input" list="default-models" value={d.model} placeholder="Default" onChange={(e) => set("model", e.target.value.trim())} />
          <datalist id="default-models">{modelsOf(d.agent).filter((m) => m.value).map((m) => <option key={m.value} value={m.value} />)}</datalist>
        </Field>
        <Field label="Effort">
          <select className="input" value={d.effort} onChange={(e) => set("effort", e.target.value as Effort | "")}>
            {EFFORTS.map((x) => (
              <option key={x.value} value={x.value}>
                {x.label}
              </option>
            ))}
          </select>
        </Field>
        <Field label="Mode" hint={MODES.find((m) => m.value === d.mode)?.hint}>
          <select className="input" value={d.mode} onChange={(e) => set("mode", e.target.value as PermissionMode)}>
            {MODES.map((x) => (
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
        <div>
          <button type="button" className="btn ghost" onClick={() => setD(FACTORY_DEFAULTS)}>
            Reset to the original defaults
          </button>
        </div>
      </div>
    </Section>
  );
}
