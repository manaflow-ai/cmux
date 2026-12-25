// Cloud GitHub setup helpers and editors:
// - `cloud.useMyGitHubLogin`: proxy this Mac's `gh` login while cmux is open; synced with
//   `cloud.githubAuthMode` behind the scenes and rendered inside Settings > Cloud's GitHub card.
// - `cloud.githubAuthMode`: editor stays wired in Editor.tsx for Settings search & deep links.
import { Button } from "../../../ui/Button";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { useRowState, useSettingsSelector, useStore } from "../context";
import { Select } from "../editors/Select";
import { Switch } from "../editors/ToggleEditor";
import type { EditorProps } from "../editors/types";
import { locale, text } from "../strings";
import { terminalSignIn, useSettingsSignIn } from "./useSettingsSignIn";
import {
  CLOUD_GITHUB_AUTH_MODE_KEY,
  CLOUD_USE_MY_GITHUB_LOGIN_KEY,
  syncCloudGitHubAuthMode,
  syncCloudUseMyGitHubLogin,
  useLocalGitHubAccountName,
} from "./cloudGitHubSync";

const ENGLISH_MODE_LABELS: Readonly<Record<string, string>> = {
  unset: "Not set",
  app: "GitHub App",
  local: "Proxy local GitHub login",
  none: "Off",
};

/** Synced choice editor for `cloud.githubAuthMode` (reachable via Settings search & deep links). */
export function CloudGitHubAuthModeEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const loginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);
  const localBlocked = loginState.managed !== null && loginState.value !== true;
  const loginWritable = loginState.connected && loginState.readable && loginState.managed === null;
  const isEnglish = locale() === "en";
  const selected = typeof value === "string" && value.length > 0 ? value : "unset";
  const choices = row.choices ?? [];

  return (
    <Select
      value={selected}
      disabled={disabled}
      labelId={labelId}
      onChange={(next) =>
        syncCloudGitHubAuthMode(store, next, {
          loginValue: loginState.value,
          loginWritable,
          localBlocked,
        })
      }
    >
      {choices.map((choice) => {
        const label = (isEnglish ? ENGLISH_MODE_LABELS[choice.value] : undefined) ?? text(choice.title);
        return (
          <option key={choice.value} value={choice.value} disabled={choice.value === "local" && localBlocked}>
            {label}
          </option>
        );
      })}
    </Select>
  );
}

/** Synced toggle editor for `cloud.useMyGitHubLogin`. */
export function CloudGitHubLoginEditor({ value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const modeState = useRowState(CLOUD_GITHUB_AUTH_MODE_KEY);
  const hasConnectedApp = useSettingsSelector((state) => (state.accounts?.github?.connections.length ?? 0) > 0);
  const modeWritable = modeState.connected && modeState.readable && modeState.managed === null;

  return (
    <Switch
      checked={value === true}
      disabled={disabled}
      labelId={labelId}
      onToggle={(next) =>
        syncCloudUseMyGitHubLogin(store, next, {
          modeValue: modeState.value,
          modeWritable,
          hasConnectedApp,
        })
      }
    />
  );
}

/**
 * Full-width inline `gh` sign-in action under `cloud.useMyGitHubLogin` only when no local `gh`
 * login is signed in yet.
 */
export function CloudGitHubLoginRowBody() {
  const store = useStore();
  const hasAccountsSource = useSettingsSelector((state) =>
    Boolean(state.accounts?.github || Array.isArray(state.accounts?.signInAccounts)),
  );
  const loginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);
  const signIn = useSettingsSignIn(() => void store.refreshAccounts());
  const localAccount = useLocalGitHubAccountName();
  const running = signIn.running?.family === "github" ? signIn.running : null;
  const managedOff = loginState.managed !== null && loginState.value !== true;
  const canOfferCliSignIn = !managedOff && hasAccountsSource && !localAccount;

  if (!canOfferCliSignIn && !running) return null;

  const startCliSignIn = () => {
    if (!signIn.inPlace) {
      void store.runHarnesses(terminalSignIn("github", null));
      return;
    }
    signIn.begin("github", null, () => void store.runHarnesses(terminalSignIn("github", null)));
  };

  return (
    <div className="accounts-body" data-cloud-github-cli-setup="">
      {canOfferCliSignIn && !running && (
        <div className="accounts-buttons">
          <Button
            type="button"
            variant="ghost"
            className="button accounts-connect-btn"
            data-cloud-github-action="cli-sign-in"
            onClick={startCliSignIn}
          >
            Sign in with GitHub CLI
          </Button>
        </div>
      )}
      {running && (
        <div data-cloud-github-cli-signin="">
          <DeviceSignInCard family="github" view={running.view} look="inline" {...signIn.card} />
        </div>
      )}
    </div>
  );
}
