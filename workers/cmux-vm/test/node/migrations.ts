/**
 * Every migration in migrations/, in order, so a store test runs against the schema production has: a new migration
 * joins every PGlite test without editing each test's list (0020 broke three tests that listed 0001-0019 by hand).
 */
const files = import.meta.glob("../../migrations/*.sql", { query: "?raw", import: "default", eager: true });

const text = (file: string): string => {
  const sql = files[file];
  if (typeof sql !== "string") throw new Error(`${file} did not load as text`);
  return sql;
};
const numberOf = (file: string): string => file.slice(file.lastIndexOf("/") + 1).split("_")[0] ?? "";

export const MIGRATION_FILES: ReadonlyArray<string> = Object.keys(files).sort();
export const ALL_MIGRATIONS: ReadonlyArray<string> = MIGRATION_FILES.map(text);
/** Every migration except the ones numbered in `numbers` (e.g. "0009"). */
export const migrationsWithout = (...numbers: ReadonlyArray<string>): ReadonlyArray<string> =>
  MIGRATION_FILES.filter((file) => !numbers.includes(numberOf(file))).map(text);
