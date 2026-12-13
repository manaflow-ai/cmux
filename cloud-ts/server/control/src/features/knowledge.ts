import type { Principal } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type { Feature, FeatureCtx } from "./types.ts";

// A per-team store of documents (what every agent should know) and skills (how to do a kind
// of task). Enabled items reach every new thread two ways: as files in the machine's home
// (knowledge/<slug>.md, and skills where harnesses look for them), and as a short preamble in
// front of the first prompt, so a warm harness that started before the files existed still
// learns about them.

export type KnowledgeKind = "doc" | "skill";
export type KnowledgeItem = {
  id: string;
  kind: KnowledgeKind;
  name: string;
  slug: string;
  description: string;
  body: string;
  enabled: boolean;
  createdAt: number;
  updatedAt: number;
  updatedBy: string | null;
};

type Row = {
  id: string;
  team_id: string;
  kind: KnowledgeKind;
  name: string;
  slug: string;
  description: string;
  body: string;
  enabled: number;
  created_at: number;
  updated_at: number;
  updated_by: string | null;
};

/** Documents up to this many characters in total ride in the preamble; the rest are listed by path. */
export const INLINE_BUDGET = 12_000;

const json = (v: unknown, status = 200) => Response.json(v, { status });
const teamOf = (p: Principal | null) => p?.teamId ?? "local";
const toItem = (r: Row): KnowledgeItem => ({
  id: r.id,
  kind: r.kind,
  name: r.name,
  slug: r.slug,
  description: r.description,
  body: r.body,
  enabled: !!r.enabled,
  createdAt: r.created_at,
  updatedAt: r.updated_at,
  updatedBy: r.updated_by,
});

export function slugify(name: string): string {
  return (
    name
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, "-")
      .replace(/^-+|-+$/g, "")
      .slice(0, 60) || "untitled"
  );
}

type Injectable = Pick<KnowledgeItem, "kind" | "name" | "slug" | "description" | "body">;

/** The files an item becomes on a machine, relative to its home. */
export function filesFor(items: Injectable[]): { path: string; text: string }[] {
  const out: { path: string; text: string }[] = [];
  for (const i of items) {
    if (i.kind === "doc") out.push({ path: `knowledge/${i.slug}.md`, text: `# ${i.name}\n\n${i.body}\n` });
    else {
      const text = `---\nname: ${i.slug}\ndescription: ${i.description.replace(/\s+/g, " ").trim()}\n---\n\n${i.body}\n`;
      out.push({ path: `knowledge/skills/${i.slug}/SKILL.md`, text }, { path: `.claude/skills/${i.slug}/SKILL.md`, text });
    }
  }
  return out;
}

/** The preamble for a new thread's first prompt; "" when the team has nothing enabled. */
export function contextFor(items: Injectable[]): string {
  const docs = items.filter((i) => i.kind === "doc");
  const skills = items.filter((i) => i.kind === "skill");
  if (!docs.length && !skills.length) return "";
  const lines: string[] = ["<team-knowledge>"];
  let budget = INLINE_BUDGET;
  for (const d of docs) {
    if (d.body.length <= budget) {
      budget -= d.body.length;
      lines.push(`## ${d.name} (~/knowledge/${d.slug}.md)`, d.body.trim(), "");
    } else lines.push(`## ${d.name}`, `${d.description || "Team document"}. Read ~/knowledge/${d.slug}.md when it is relevant.`, "");
  }
  if (skills.length) {
    lines.push("## Skills", "Read a skill's file before doing the kind of task it covers.");
    for (const s of skills) lines.push(`- ${s.slug}: ${s.description || s.name} (~/knowledge/skills/${s.slug}/SKILL.md)`);
  }
  lines.push("</team-knowledge>");
  return lines.join("\n");
}

function enabledItems(ctx: FeatureCtx, teamId: string): KnowledgeItem[] {
  return ctx.sql.all<Row>("SELECT * FROM knowledge_items WHERE team_id = ? AND enabled = 1 ORDER BY kind, name", teamId).map(toItem);
}

// Paths are relative, so they land in the machine's home (exec's default folder).
const WRITE = 'mkdir -p "$(dirname "$1")" && printf %s "$2" | base64 -d > "$1"';

export const knowledge: Feature = {
  name: "knowledge",
  init(ctx) {
    ctx.sql.exec(`
      CREATE TABLE IF NOT EXISTS knowledge_items (id TEXT PRIMARY KEY, team_id TEXT NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL,
        slug TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', body TEXT NOT NULL DEFAULT '', enabled INTEGER NOT NULL DEFAULT 1,
        created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, updated_by TEXT);
      CREATE INDEX IF NOT EXISTS knowledge_items_team ON knowledge_items (team_id, kind);
    `);
  },
  async beforeSessionStart({ thread, machine }, ctx) {
    const items = enabledItems(ctx, thread.teamId ?? "local");
    if (!items.length) return;
    // Files are a convenience; a slow or failed write never holds the start back.
    const writes = Promise.all(
      filesFor(items).map((f) => ctx.control.exec(machine.id, ["/bin/sh", "-c", WRITE, "sh", f.path, Buffer.from(f.text).toString("base64")])),
    ).catch(() => undefined);
    await Promise.race([writes, new Promise((r) => setTimeout(r, 3000))]);
    return { context: contextFor(items) };
  },
  routes(ctx) {
    const mine = (id: string, p: Principal | null) => ctx.sql.get<Row>("SELECT * FROM knowledge_items WHERE id = ? AND team_id = ?", id, teamOf(p));
    const uniqueSlug = (teamId: string, kind: KnowledgeKind, name: string, exceptId = "") => {
      const base = slugify(name);
      for (let n = 1; ; n++) {
        const slug = n === 1 ? base : `${base}-${n}`;
        if (!ctx.sql.get("SELECT id FROM knowledge_items WHERE team_id = ? AND kind = ? AND slug = ? AND id != ?", teamId, kind, slug, exceptId)) return slug;
      }
    };
    return {
      "GET /v1/knowledge": (_req, rc) => {
        const kind = rc.url.searchParams.get("kind");
        const rows = ctx.sql.all<Row>("SELECT * FROM knowledge_items WHERE team_id = ? ORDER BY name COLLATE NOCASE", teamOf(rc.principal));
        return json({ items: rows.filter((r) => !kind || r.kind === kind).map(toItem) });
      },
      "GET /v1/knowledge/preview": (_req, rc) => {
        const items = enabledItems(ctx, teamOf(rc.principal));
        return json({ context: contextFor(items), files: filesFor(items).map((f) => f.path) });
      },
      "POST /v1/knowledge": async (req, rc) => {
        const b = (await req.json().catch(() => ({}))) as Partial<KnowledgeItem>;
        const name = b.name?.trim();
        if (!name) return json({ error: "name is required" }, 400);
        const kind: KnowledgeKind = b.kind === "skill" ? "skill" : "doc";
        const now = Date.now();
        const teamId = teamOf(rc.principal);
        const row: Row = {
          id: newId("kn"),
          team_id: teamId,
          kind,
          name,
          slug: uniqueSlug(teamId, kind, name),
          description: b.description ?? "",
          body: b.body ?? "",
          enabled: b.enabled === false ? 0 : 1,
          created_at: now,
          updated_at: now,
          updated_by: rc.principal?.userId ?? null,
        };
        ctx.sql.run(
          "INSERT INTO knowledge_items (id, team_id, kind, name, slug, description, body, enabled, created_at, updated_at, updated_by) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
          row.id,
          row.team_id,
          row.kind,
          row.name,
          row.slug,
          row.description,
          row.body,
          row.enabled,
          row.created_at,
          row.updated_at,
          row.updated_by,
        );
        return json({ item: toItem(row) });
      },
      "PUT /v1/knowledge/:id": async (req, rc) => {
        const row = mine(req.params.id!, rc.principal);
        if (!row) return json({ error: "not found" }, 404);
        const b = (await req.json().catch(() => ({}))) as Partial<KnowledgeItem>;
        const name = b.name?.trim() || row.name;
        const next: Row = {
          ...row,
          name,
          slug: name === row.name ? row.slug : uniqueSlug(row.team_id, row.kind, name, row.id),
          description: b.description ?? row.description,
          body: b.body ?? row.body,
          enabled: b.enabled === undefined ? row.enabled : b.enabled ? 1 : 0,
          updated_at: Date.now(),
          updated_by: rc.principal?.userId ?? null,
        };
        ctx.sql.run(
          "UPDATE knowledge_items SET name = ?, slug = ?, description = ?, body = ?, enabled = ?, updated_at = ?, updated_by = ? WHERE id = ?",
          next.name,
          next.slug,
          next.description,
          next.body,
          next.enabled,
          next.updated_at,
          next.updated_by,
          next.id,
        );
        return json({ item: toItem(next) });
      },
      "DELETE /v1/knowledge/:id": (req, rc) => {
        const row = mine(req.params.id!, rc.principal);
        if (!row) return json({ error: "not found" }, 404);
        ctx.sql.run("DELETE FROM knowledge_items WHERE id = ?", row.id);
        return json({ ok: true });
      },
    };
  },
};
