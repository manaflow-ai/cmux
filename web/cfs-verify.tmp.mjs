import { loadTargetEnv, parseWebDirAndTarget } from "./scripts/cloud-vm/projects.mjs";
import { createPlanetScaleOperatorPool } from "./scripts/cloud-vm/planetscale-operator.mjs";
const { webDir, project } = parseWebDirAndTarget(process.argv.slice(2), "verify <target>");
const pool = createPlanetScaleOperatorPool(webDir, loadTargetEnv(project), project.projectName);
try {
  await pool.query("begin read only");
  const cols = await pool.query("select column_name, data_type, is_nullable, column_default from information_schema.columns where table_name = 'cli_feedback_reports' order by ordinal_position");
  const idx = await pool.query("select indexname from pg_indexes where tablename = 'cli_feedback_reports' order by indexname");
  const ledger = await pool.query("select name from drizzle.__drizzle_migrations where name = '20261204120000_cli_feedback_reports'");
  const rows = await pool.query("select count(*)::int as n from cli_feedback_reports");
  await pool.query("rollback");
  console.log(JSON.stringify({ target: project.label, columns: cols.rows.map((r) => `${r.column_name}:${r.data_type}:${r.is_nullable}${r.column_default ? ":default" : ""}`), indexes: idx.rows.map((r) => r.indexname), ledger: ledger.rows.length, rows: rows.rows[0].n }));
} finally { await pool.end(); }
