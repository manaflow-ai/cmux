import type { Principal, RepoRef, ThreadInfo } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import { visibleTo } from "../control.ts";
import type { Feature, FeatureCtx } from "./types.ts";

// Projects group threads, usually by repository. A thread started in a repo joins that repo's
// project (made on first use); a thread can also be moved by hand.

export type Project = { id: string; name: string; repo: RepoRef | null; createdAt: number };
export type ProjectSummary = Project & { threadCount: number; workingCount: number; lastActiveAt: number };

type Row = { id: string; team_id: string; name: string; repo: string | null; created_at: number };

const json = (v: unknown, status = 200) => Response.json(v, { status });
const teamOf = (p: Principal | null) => p?.teamId ?? "local";
const repoKey = (r: RepoRef) => `${r.owner}/${r.name}`.toLowerCase();

function toProject(r: Row): Project {
  const [owner, name] = (r.repo ?? "").split("/");
  return { id: r.id, name: r.name, repo: owner && name ? { owner, name } : null, createdAt: r.created_at };
}

export function ensureRepoProject(ctx: FeatureCtx, teamId: string, repo: RepoRef): Project {
  const key = repoKey(repo);
  const have = ctx.sql.get<Row>("SELECT * FROM projects_projects WHERE team_id = ? AND repo = ?", teamId, key);
  if (have) return toProject(have);
  const row: Row = { id: newId("pr"), team_id: teamId, name: repo.name, repo: key, created_at: Date.now() };
  ctx.sql.run("INSERT INTO projects_projects (id, team_id, name, repo, created_at) VALUES (?, ?, ?, ?, ?)", row.id, row.team_id, row.name, row.repo, row.created_at);
  return toProject(row);
}

export function summarize(projects: Project[], threads: ThreadInfo[]): ProjectSummary[] {
  const by = new Map<string, ProjectSummary>(projects.map((p) => [p.id, { ...p, threadCount: 0, workingCount: 0, lastActiveAt: p.createdAt }]));
  for (const t of threads) {
    const s = t.projectId ? by.get(t.projectId) : undefined;
    if (!s) continue;
    s.threadCount++;
    if (t.status === "working" || t.status === "starting") s.workingCount++;
    if (t.createdAt > s.lastActiveAt) s.lastActiveAt = t.createdAt;
  }
  return [...by.values()].sort((a, b) => b.lastActiveAt - a.lastActiveAt);
}

export const projects: Feature = {
  name: "projects",
  init(ctx) {
    ctx.sql.exec(`
      CREATE TABLE IF NOT EXISTS projects_projects (id TEXT PRIMARY KEY, team_id TEXT NOT NULL, name TEXT NOT NULL, repo TEXT,
        created_at INTEGER NOT NULL);
      CREATE UNIQUE INDEX IF NOT EXISTS projects_projects_repo ON projects_projects (team_id, repo) WHERE repo IS NOT NULL;
    `);
  },
  onThreadCreated(thread, principal, ctx) {
    // A repo named only by its clone URL has no owner/name to file the thread under.
    if (thread.projectId || !thread.repo?.owner || !thread.repo.name) return;
    const p = ensureRepoProject(ctx, thread.teamId ?? teamOf(principal), thread.repo);
    ctx.control.updateThread(thread.id, { projectId: p.id });
  },
  routes(ctx) {
    const mine = (id: string, p: Principal | null) => ctx.sql.get<Row>("SELECT * FROM projects_projects WHERE id = ? AND team_id = ?", id, teamOf(p));
    return {
      "GET /v1/projects": (_r, rc) => {
        const rows = ctx.sql.all<Row>("SELECT * FROM projects_projects WHERE team_id = ?", teamOf(rc.principal));
        return json({ projects: summarize(rows.map(toProject), ctx.control.listThreads(rc.principal)) });
      },
      "POST /v1/projects": async (req, rc) => {
        const b = (await req.json().catch(() => ({}))) as { name?: string; repo?: RepoRef };
        if (b.repo?.owner && b.repo.name) return json({ project: ensureRepoProject(ctx, teamOf(rc.principal), b.repo) });
        const name = b.name?.trim();
        if (!name) return json({ error: "name is required" }, 400);
        const row: Row = { id: newId("pr"), team_id: teamOf(rc.principal), name, repo: null, created_at: Date.now() };
        ctx.sql.run("INSERT INTO projects_projects (id, team_id, name, repo, created_at) VALUES (?, ?, ?, NULL, ?)", row.id, row.team_id, row.name, row.created_at);
        return json({ project: toProject(row) });
      },
      "PATCH /v1/projects/:id": async (req, rc) => {
        const row = mine(req.params.id!, rc.principal);
        if (!row) return json({ error: "not found" }, 404);
        const name = ((await req.json().catch(() => ({}))) as { name?: string }).name?.trim();
        if (!name) return json({ error: "name is required" }, 400);
        ctx.sql.run("UPDATE projects_projects SET name = ? WHERE id = ?", name, row.id);
        return json({ project: toProject({ ...row, name }) });
      },
      "DELETE /v1/projects/:id": (req, rc) => {
        const row = mine(req.params.id!, rc.principal);
        if (!row) return json({ error: "not found" }, 404);
        // Threads stay; they only leave the project.
        for (const t of ctx.control.listThreads(rc.principal)) if (t.projectId === row.id) ctx.control.updateThread(t.id, { projectId: null });
        ctx.sql.run("DELETE FROM projects_projects WHERE id = ?", row.id);
        return json({ ok: true });
      },
      "POST /v1/threads/:id/project": async (req, rc) => {
        const t = ctx.control.getThread(req.params.id!);
        if (!t || !visibleTo(rc.principal, t.teamId)) return json({ error: "not found" }, 404);
        const { projectId } = (await req.json().catch(() => ({}))) as { projectId?: string | null };
        if (projectId && !mine(projectId, rc.principal)) return json({ error: "no such project" }, 404);
        return json({ thread: ctx.control.updateThread(t.id, { projectId: projectId ?? null }) });
      },
    };
  },
};
