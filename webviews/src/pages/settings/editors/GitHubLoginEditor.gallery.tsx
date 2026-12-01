// l10n-allow-file: gallery fixtures, not shipped UI.
// Settings > Cloud > Use My GitHub Login with RFD 0241's flag on: the switch and the state line
// `cmux carrier github-login-status` answers (cmux#69162). One variant per state a person meets.
import { useState } from "react";
import { componentEntry } from "../../../gallery/format";
import { SettingsContext, type SettingsContextValue } from "../context";
import table from "../generated/strings.json";
import type { GitHubLoginStatus } from "../ops";
import type { SchemaRow } from "../schema";
import { installCatalog, setLocale } from "../strings";
import { GitHubLoginEditor, GITHUB_LOGIN_KEY } from "./GitHubLoginEditor";

type Props = { value: boolean; status: GitHubLoginStatus | null };

const row = {
  key: GITHUB_LOGIN_KEY,
  path: ["cloud", "useMyGitHubLogin"],
  section: "machines",
  group: { text: "Cloud", key: null },
  title: { text: "Use My GitHub Login", key: null },
  help: null,
  summary: null,
  kind: "toggle",
  default: true,
  default_label: null,
  keywords: [],
  agent_settable: false,
  kept_on_reset_all: false,
  consumers: ["cmux-next"],
  page_hidden: false,
  validation: "portable",
  accepts: [],
  refuses: [],
} as unknown as SchemaRow;

function GitHubLoginGallery({ value: initial, status }: Props) {
  const [value, setValue] = useState(initial);
  // The editor reads its state and writes the switch through the store; this row stands in for both.
  const [context] = useState(
    () =>
      ({
        store: {
          set: async (_key: string, next: unknown) => setValue(next === true),
          gitHubLoginStatus: async () => status,
        },
        router: null,
      }) as unknown as SettingsContextValue,
  );
  return (
    <SettingsContext.Provider value={context}>
      <div className="row" style={{ padding: 16, display: "flex", justifyContent: "space-between", gap: 16 }}>
        <span id="github-login-label" className="row-title">
          Use My GitHub Login
        </span>
        <GitHubLoginEditor row={row} value={value} disabled={false} labelId="github-login-label" />
      </div>
    </SettingsContext.Provider>
  );
}

const login = "octocat";

export default componentEntry<Props>({
  id: "pages.settings.github-login-state",
  title: "Use My GitHub Login state",
  area: "Settings",
  covers: ["pages/settings/editors/GitHubLoginEditor.tsx#GitHubLoginEditor"],
  load: async () => {
    installCatalog(table);
    setLocale(navigator.language);
    return GitHubLoginGallery;
  },
  styles: async () => {
    await import("../../shared/pageBase.css");
    await import("../page.css");
  },
  height: 120,
  variants: {
    "flag-off": { note: "RFD 0241's flag unset: the switch alone, as today.", props: { value: true, status: null } },
    carried: {
      note: "On, and every machine holds this Mac's current login.",
      props: { value: true, status: { ok: true, state: "carried", machines: 2, login } },
    },
    syncing: {
      note: "On, and gh's token or account changed: the next Cloud start carries the new one.",
      props: { value: true, status: { ok: true, state: "syncing", machines: 2, login } },
    },
    rejected: {
      note: "GitHub rejects the token here or on a machine: the step to fix it on this Mac.",
      props: {
        value: true,
        status: {
          ok: true,
          state: "rejected",
          machines: 1,
          login,
          next_step: "Run gh auth refresh on this Mac; the GitHub App serves until then",
        },
      },
    },
    sso: {
      note: "A machine's check says the org needs SSO for the token.",
      props: {
        value: true,
        status: {
          ok: true,
          state: "sso",
          machines: 1,
          login,
          next_step: "Authorize your token for the org's SSO on github.com",
        },
      },
    },
    "signed-out": {
      note: "No gh login on this Mac (or the pinned account left).",
      props: {
        value: true,
        status: {
          ok: true,
          state: "signed_out",
          machines: 1,
          login,
          next_step: "Run gh auth login on this Mac to sync it again",
        },
      },
    },
    forgetting: {
      note: "Turned off while a machine still holds it: removed when it next starts.",
      props: { value: false, status: { ok: true, state: "forgetting", machines: 1, login } },
    },
    forgotten: {
      note: "Off, and every login this Mac carried has been removed.",
      props: { value: false, status: { ok: true, state: "forgotten", machines: 0 } },
    },
    off: {
      note: "Off, nothing ever carried.",
      props: { value: false, status: { ok: true, state: "off", machines: 0 } },
    },
  },
});
