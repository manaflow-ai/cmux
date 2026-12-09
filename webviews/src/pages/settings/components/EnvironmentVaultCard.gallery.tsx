// l10n-allow-file: gallery fixtures (sample variable names, hosts and .env text), not shipped UI.
// Settings > Cloud > Environment (RFD 0222 (c)1, cmux#76199): the person's vault lists. Each state the person
// meets: nothing saved yet, a few variables and secrets, a key-shaped name refused as a variable with its
// one-click move to Secrets, and a pasted .env read into rows to check before Save.
import { componentEntry } from "../../../gallery/format";
import type { VaultEntry } from "../ops";

type Props = { entries?: VaultEntry[]; keyShaped?: string; dotenv?: string };

const day = 86_400_000;
const now = Date.UTC(2026, 10, 28, 16, 0);
const entries: VaultEntry[] = [
  { name: "NODE_ENV", revision: 2, updatedAt: now - 3 * day, delivery: "env", allowedHosts: [] },
  { name: "LOG_LEVEL", revision: 1, updatedAt: now - day, delivery: "env", allowedHosts: [] },
  {
    name: "GITHUB_TOKEN",
    revision: 4,
    updatedAt: now - 2 * day,
    delivery: "proxy",
    allowedHosts: ["api.github.com", "*.githubusercontent.com"],
  },
  { name: "STRIPE_SECRET_KEY", revision: 1, updatedAt: now - 600_000, delivery: "proxy", allowedHosts: [] },
];
const dotenv = [
  "# from web/.env.local",
  "NODE_ENV=production",
  "API_BASE_URL=https://api.example.com",
  "OPENAI_API_KEY=sk-example",
  "export SENTRY_DSN='https://key@o0.ingest.sentry.io/1'",
  "BAD-NAME=x",
].join("\n");

async function load() {
  const { installCatalog, t } = await import("../strings");
  installCatalog((await import("../generated/strings.json")).default);
  const { VaultLists, DotenvImport } = await import("./EnvironmentVaultCard");
  const { useEffect } = await import("react");
  return function EnvironmentVault({ entries = [], keyShaped, dotenv }: Props) {
    // The app mounts Settings in the refined look (mount.tsx); the gallery shows that, not the base sheet.
    useEffect(() => {
      const previous = document.documentElement.dataset.settingsLook;
      document.documentElement.dataset.settingsLook = "refined";
      return () => {
        if (previous === undefined) delete document.documentElement.dataset.settingsLook;
        else document.documentElement.dataset.settingsLook = previous;
      };
    }, []);
    return (
      <div className="settings" style={{ display: "block" }}>
        <section className="settings-page" style={{ padding: 16 }}>
          <section className="group" data-card="environmentVault">
            <div className="rows models-rows">
              {dotenv !== undefined ? (
                <DotenvImport
                  initialText={dotenv}
                  saved={new Map(entries.map((entry) => [entry.name, entry]))}
                  busy={false}
                  runMany={async () => []}
                  onDone={() => {}}
                />
              ) : (
                <VaultLists
                  entries={entries}
                  busy={false}
                  failure={keyShaped ? { message: t("settingsPage.vault.keyShaped", keyShaped), keyShaped } : null}
                  clearFailure={() => {}}
                  run={async () => true}
                  runMany={async () => []}
                  refuse={() => {}}
                />
              )}
            </div>
          </section>
        </section>
      </div>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.environment-vault",
  title: "Environment variables and secrets",
  area: "Settings",
  height: 720,
  widths: { narrow: 446, normal: 720 },
  covers: [
    "pages/settings/components/EnvironmentVaultCard.tsx#VaultLists",
    "pages/settings/components/EnvironmentVaultCard.tsx#DotenvImport",
    "pages/settings/environmentVault.css",
  ],
  load,
  styles: () => import("../page.css"),
  variants: {
    empty: {
      note: "Nothing saved yet: what each kind is for, and a blank row under each list to type or paste into.",
      props: {},
    },
    "a-few": {
      note: "Two variables, a secret with hosts and one with none yet.",
      props: { entries },
    },
    "key-shaped-refused": {
      note: "OPENAI_API_KEY refused as a variable before sending; Add as Secret keeps what was typed.",
      props: { entries, keyShaped: "OPENAI_API_KEY" },
    },
    "dotenv-import": {
      note: "A pasted .env read into rows: the key goes to Secrets with the hosts field, a bad name is skipped, NODE_ENV replaces.",
      props: { entries, dotenv },
    },
  },
});
