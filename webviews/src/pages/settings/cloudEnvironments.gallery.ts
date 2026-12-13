// l10n-allow-file: gallery fixtures, not shipped UI.
import { settingsPageEntry } from "../../gallery/format";
import type { CloudEnvironment } from "../cloud/environmentModel";
import type { AccountsState } from "./ops";
import type { MockWorktreeProject } from "./mockProvider";
import { mockCmuxAccount } from "./mockProvider";

/** A signed-in account's Default, set up for a web app: a setup script, variables, a network secret. */
const sampleDefault: CloudEnvironment = {
  id: "env_gallery_default",
  scope: "personal",
  name: "Default",
  is_default: true,
  setup_script: "#!/bin/bash\nset -euo pipefail\nbun install\nbun run db:migrate\n",
  env_vars: [
    { name: "NODE_ENV", value: "development" },
    { name: "DATABASE_URL", value: "postgres://app:app@localhost:5432/app" },
    { name: "PORT", value: "3000" },
  ],
  secrets: [{ name: "OPENAI_API_KEY", updated_at: "2026-12-01T00:00:00Z", hosts: ["api.openai.com"] }],
  secret_routes: true,
  network: { mode: "full", package_managers: true, domains: [] },
  created_at: "2026-12-01T00:00:00Z",
  updated_at: "2026-12-01T00:00:00Z",
  updated_by: "user_example",
};
const sampleTeam: CloudEnvironment = {
  ...sampleDefault,
  id: "env_gallery_team",
  scope: "team",
  name: "api-service",
  is_default: false,
  repo: "manaflow-ai/api-service",
  setup_script: null,
  env_vars: [{ name: "LOG_LEVEL", value: "info" }],
  secrets: [],
};
const sampleLocalProject: MockWorktreeProject = {
  path: "/Users/example/src/api-service",
  name: "api-service",
  repository: { setup: "bun install", run: "bun run dev", include: [".env.local"] },
  saved: { setup: "bun install --frozen-lockfile", include: ["config/local.json"] },
  files: [".cmux/worktree.toml"],
  repo: {
    root: "/Users/example/src/api-service",
    top: "/Users/example/src/api-service",
    name: "api-service",
    github: "manaflow-ai/api-service",
  },
};
/** Signed out: no team, no other accounts; only cmux's own row offering Sign In. */
const signedOut: AccountsState = {
  teams: null,
  refresh: "Refresh",
  refreshing: false,
  cmux: mockCmuxAccount.signedOut,
  groups: [],
};

export default settingsPageEntry({
  id: "pages.settings-cloud",
  title: "Settings Cloud",
  area: "Settings",
  height: 820,
  widths: { narrow: 446 },
  covers: [
    "pages/settings/components/CloudEnvironmentsCard.tsx#CloudEnvironmentsCard",
    "pages/settings/components/EnvironmentsSetup.tsx#EnvironmentsSetup",
  ],
  variants: {
    "projects-setup": {
      section: "projects",
      environments: [sampleTeam, sampleDefault],
      worktreeProjects: [sampleLocalProject],
      note: "Projects & Setup, signed in: the Default first and open, with its setup script, variables, a network secret and network access on one page.",
    },
    "projects-setup-linked": {
      section: "projects",
      focus: "env_gallery_team",
      environments: [sampleTeam, sampleDefault],
      worktreeProjects: [sampleLocalProject],
      note: "Opened from the composer's Cloud options > Environment variables > Open Projects & Setup (`projects/<environment id>`): the chat's environment is the one open, not the Default.",
    },
    "projects-setup-signed-out": {
      section: "projects",
      accounts: signedOut,
      environments: [sampleTeam, sampleDefault],
      note: "Signed out: only the sign-in prompt; no environment is read.",
    },
    empty: { section: "cloud" },
    "environments-unsupported": {
      section: "cloud",
      legacyEnvironments: { available: false, unsupported: true, loading: false, environments: [], error: null },
    },
    "default-image-late-list": {
      section: "cloud",
      legacyEnvironments: { available: false, loading: true, environments: [], error: null },
      environmentsLate: {
        reads: 2,
        then: {
          available: true,
          loading: false,
          error: null,
          environments: [
            {
              id: "env_00000000000000000001",
              name: "start-matrix",
              repo: "manaflow-ai/cmux@feat-cmux-next",
              setup_script: "bun install",
              env: [],
              status: "ready",
              error: null,
              log_tail: null,
            },
          ],
        },
      },
      note: "Settings opened right after sign-in: the first environment reads find the list not read yet (hq probe run 46109146613); the Default Image menu reads again and lists the account's environment.",
    },
  },
});
