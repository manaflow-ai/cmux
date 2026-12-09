// l10n-allow-file: gallery fixtures, not shipped UI.
import { settingsPageEntry } from "../../gallery/format";
import type { CloudEnvironment } from "../cloud/environmentModel";
import type { AccountsState } from "./ops";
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
  setup_script: null,
  env_vars: [{ name: "LOG_LEVEL", value: "info" }],
  secrets: [],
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
      section: "cloudEnvironments",
      environments: [sampleTeam, sampleDefault],
      note: "Cloud > Environments (Projects & Setup until the Settings audit), signed in: the Default first, named Personal with a Default tag, and open, with its setup script, variables, a network secret and network access; no Name row for a Default.",
    },
    "projects-setup-two-defaults": {
      section: "cloudEnvironments",
      activeTeam: "team-acme",
      environments: [sampleDefault, { ...sampleDefault, id: "env_gallery_team_default", scope: "team" }],
      note: 'Both Defaults, the personal one and the active team\'s: named Personal and Acme, each with a Default tag (they read "Default · Default" twice before the Settings audit).',
    },
    "projects-setup-limited": {
      section: "cloudEnvironments",
      environments: [
        { ...sampleDefault, network: { mode: "limited", package_managers: true, domains: ["api.github.com"] } },
      ],
      note: "Network access on Limited: the choice itself says it is not enforced yet, above the note and the allowed hosts.",
      play: async (ctx) => {
        ctx.find({ selector: '[data-project-setup-part="network"]' }).scrollIntoView({ block: "center" });
      },
    },
    "projects-setup-linked": {
      section: "cloudEnvironments",
      focus: "env_gallery_team",
      environments: [sampleTeam, sampleDefault],
      note: "Opened from the composer's Cloud options > Environment variables (`cloudEnvironments?focus=<environment id>`): Cloud scrolled to Environments, the chat's environment open, not the Default.",
    },
    "projects-setup-signed-out": {
      section: "cloudEnvironments",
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
