// Lazy-loaded device sign-in card and GitHub-on-machine action, isolating DeviceSignInCard and the
// 88.6 kB multi-locale signIn/generated/strings.json table from pane.js's initial boot bundle.
import { useEffect, useMemo, useState } from "react";
import { DeviceSignInCard } from "../../../pages/shared/signIn/DeviceSignInCard";
import { useSignInStrings } from "../../../pages/shared/signIn/strings";
import { useAccountSignIn, type AccountSignInTransport } from "../../../pages/shared/signIn/useAccountSignIn";

export { DeviceSignInCard };

export function GitHubOnMachineBody({ transport }: { transport: AccountSignInTransport }) {
  const strings = useSignInStrings();
  // A machine (or host) without the sign-in answers with none: the link goes, the rest stays.
  const [gone, setGone] = useState(false);
  const via = useMemo<AccountSignInTransport>(() => ({ ...transport, fallback: () => setGone(true) }), [transport]);
  const github = useAccountSignIn(via);
  const { cancel } = github;
  useEffect(() => cancel, [cancel]);
  if (gone) return null;
  if (!github.running)
    return (
      <button type="button" className="cv-turn-error__offer-link" onClick={() => github.start("github", null)}>
        {strings.t("signIn.title.github")}
      </button>
    );
  // On its own line in the notice's actions, as the agent's own card is: never between two buttons.
  return (
    <div className="cv-turn-signin" data-testid="cloud-github-signin-card">
      <DeviceSignInCard family="github" view={github.running.view} look="inline" {...github.card} />
    </div>
  );
}
