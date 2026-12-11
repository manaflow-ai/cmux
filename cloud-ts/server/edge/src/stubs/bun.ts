// Stand-in for `bun` and `bun:sqlite` in the edge bundle (see "alias" in wrangler.jsonc).
// Shared files may import them for the Bun runtime's half (sql.ts has BunSql next to the
// SqlDb type); on the edge those classes are never built.

function unavailable(what: string): never {
  throw new Error(`${what} is not available on the edge runtime`);
}

export class Database {
  constructor() {
    unavailable("bun:sqlite");
  }
}

export const spawn = () => unavailable("Bun.spawn");
export const serve = () => unavailable("Bun.serve");
export default { spawn, serve };
