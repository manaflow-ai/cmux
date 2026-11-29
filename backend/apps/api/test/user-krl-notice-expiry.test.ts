import {
  idFactory,
  STATE_MAX_BYTES,
  utf8Length,
  type Principal,
} from "@cmux/ownership";
import { describe, expect, it } from "vitest";
import {
  dropStaleKrlNotices,
  KRL_NOTICE_TTL_MS,
  userDomain,
  type UserState,
} from "../src/domains/user.ts";
import { MAX_CERT_MS, KRL_GRACE_MS } from "../src/domains/team-ssh.ts";

/**
 * A KRL notice (ssh_revoke_pending) that no team confirmed used to stay in the user head for good. The
 * production probe account held 6305 of them (1.4 MB) and every install.register answered
 * owner.state_full (11-29, hq run 46256094510). A notice past KRL_NOTICE_TTL_MS now expires: every team
 * certificate is dead by then, so it would revoke nothing.
 */

const USER = "user_bbbbbbbbbbbbbbbbbbbb";
const TEAM = "team_bbbbbbbbbbbbbbbbbbbb";
const session: Principal = {
  identity: `session:${USER}`,
  kind: "session",
  user: USER,
};
const id = (prefix: string, k: number) =>
  `${prefix}_${String(k).padStart(20, "0")}`;
const NOW = 100 * KRL_NOTICE_TTL_MS;
const teams = Array.from({ length: 4 }, (_, k) => id("team", k));

const withPending = (n: number, at: (k: number) => number): UserState => {
  const ssh_revoke_pending: Record<string, unknown> = {};
  for (let k = 0; k < n; k++)
    ssh_revoke_pending[id("inst", k)] = { user: USER, teams, at: at(k) };
  return {
    user: {
      id: USER,
      stack_user_id: "s",
      email: "probe@example.com",
      email_verified: true,
      display_name: "probe",
      personal_team: TEAM,
    },
    installs: {},
    grants: {},
    ssh_revoke_pending,
  } as unknown as UserState;
};

describe("undelivered KRL notices expire", () => {
  it("outlives every certificate it could revoke", () => {
    expect(KRL_NOTICE_TTL_MS).toBeGreaterThan(MAX_CERT_MS + KRL_GRACE_MS);
  });

  it("drops only notices past the lifetime; nothing to drop keeps the same head", () => {
    const s = withPending(10, (k) =>
      k < 4 ? NOW - KRL_NOTICE_TTL_MS - 1 : NOW - KRL_NOTICE_TTL_MS + k,
    );
    const after = dropStaleKrlNotices(s, NOW);
    expect(Object.keys(after.ssh_revoke_pending ?? {}).sort()).toEqual(
      [4, 5, 6, 7, 8, 9].map((k) => id("inst", k)),
    );
    expect(dropStaleKrlNotices(after, NOW)).toBe(after);
  });

  it("a head past the size limit on stale notices heals on its next install.register", () => {
    const full = withPending(8_000, (k) => NOW - KRL_NOTICE_TTL_MS - 1 - k);
    expect(utf8Length(JSON.stringify(full))).toBeGreaterThan(STATE_MAX_BYTES);
    const r = userDomain.reduce(
      full,
      "install.register",
      {
        public_jwk: {
          kty: "EC",
          crv: "P-256",
          x: "n".repeat(43),
          y: "z".repeat(43),
        },
        kind: "cli",
        name: "cmux probe",
        device_name: "probe runner",
        platform: "linux",
      },
      { principal: session, now: NOW, tx: "tx1", newId: idFactory("tx1") },
    );
    expect(r.ok, JSON.stringify(r).slice(0, 300)).toBe(true);
    if (!r.ok) return;
    expect(Object.keys(r.state.ssh_revoke_pending ?? {})).toHaveLength(0);
    expect(utf8Length(JSON.stringify(r.state))).toBeLessThan(
      STATE_MAX_BYTES / 100,
    );
  });

  it("an install.revoke drops stale notices in the same commit and keeps its own", () => {
    const s = withPending(50, () => NOW - KRL_NOTICE_TTL_MS - 1);
    const reg = userDomain.reduce(
      s,
      "install.register",
      {
        public_jwk: {
          kty: "EC",
          crv: "P-256",
          x: "m".repeat(43),
          y: "z".repeat(43),
        },
        kind: "cli",
        name: "p",
        device_name: "p",
        platform: "linux",
      },
      { principal: session, now: 1, tx: "tx2", newId: idFactory("tx2") },
    );
    if (!reg.ok) throw new Error(reg.message);
    const install =
      (reg.value as { install: { id: string } }).install?.id ??
      Object.keys(reg.state.installs)[0]!;
    const r = userDomain.reduce(
      reg.state,
      "install.revoke",
      { install },
      { principal: session, now: NOW, tx: "tx3", newId: idFactory("tx3") },
    );
    if (!r.ok) throw new Error(r.message);
    expect(Object.keys(r.state.ssh_revoke_pending ?? {})).toEqual([install]);
  });
});
