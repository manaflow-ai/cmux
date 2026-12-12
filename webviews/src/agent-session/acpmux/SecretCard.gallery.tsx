// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import { SecretCard } from "./SecretCard";
import type { AcpmuxSecretAsk } from "./model";

type Props = { ask: AcpmuxSecretAsk; fails?: boolean };

const ask = (name: string, reason: string, more: Partial<AcpmuxSecretAsk> = {}): AcpmuxSecretAsk => ({
  secretId: "s1",
  name,
  reason,
  ...more,
});

function GallerySecretCard({ ask, fails }: Props) {
  return (
    // Where App.tsx draws it: the asks stack above the composer, as the sudo card's gallery does.
    <div className="acpmux-shell" data-secret-fixture style={{ paddingTop: 12 }}>
      <div className="acpmux-main">
        <div className="acpmux-permission acpmux-asks-stack">
          <SecretCard
            ask={ask}
            agent="Claude Code"
            onAnswer={(value) => (value && fails ? Promise.reject(new Error("offline")) : undefined)}
          />
        </div>
      </div>
    </div>
  );
}

const typed: Play = async (ctx) => {
  await ctx.type("xapp-1-FAKE-not-a-token", { selector: ".acpmux-secret-card-field" });
  await ctx.click({ role: "button", name: "Provide" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-secret-card-field[aria-invalid=true]"));
};

export default componentEntry<Props>({
  id: "agent-pane.secret-card",
  title: "Secret card (request_secret)",
  area: "Agent pane",
  height: 240,
  widths: { narrow: 360, normal: 520, wide: 720 },
  anchors: [{ selector: "[data-secret-fixture]" }],
  covers: ["agent-session/acpmux/SecretCard.tsx#SecretCard"],
  styles: () =>
    Promise.all([
      import("../../ui/glass/glass.css"),
      import("../../ui/controls.css"),
      import("./styles.css"),
      import("./conversation/conversation.css"),
    ]),
  load: async () => GallerySecretCard,
  variants: {
    "save-to-file": {
      note: "The Slack app token hand-off: where to find it, Open the page, the file on the agent's machine it is written to.",
      props: {
        ask: ask("SLACK_APP_TOKEN", "Connect the Slack bridge so replies reach this chat.", {
          hint: "Your Slack app > Basic Information > App-Level Tokens (xapp-…)",
          url: "https://api.slack.com/apps",
          saveTo: "/home/agent/.secrets/slack.env",
          host: "build-box",
        }),
      },
    },
    plain: {
      note: "No file, hint or page: the agent gets a one-use ref (the card as it was, now an ask Surface).",
      props: { ask: ask("STRIPE_API_KEY", "Create the test webhook.") },
    },
    "link-only": {
      note: "A page to get it from and no file: the note says the agent gets a one-use ref.",
      props: {
        ask: ask("OPENAI_API_KEY", "Run the eval against your account.", {
          url: "https://platform.openai.com/api-keys",
        }),
      },
    },
    "long-path": {
      note: "A long file path wraps inside its well; Provide stays on the field's row.",
      props: {
        ask: ask("GITHUB_APP_PRIVATE_KEY_PASSPHRASE", "Sign the release with the app key.", {
          hint: "1Password > Engineering > GitHub App",
          saveTo: "/Users/someone/Projects/very/deeply/nested/folder/with/a/long/name/.config/release-signing.env",
          host: "mac-mini-office-7",
        }),
      },
    },
    "send-failed": {
      note: "A send that failed: the value comes back into the field, marked.",
      props: { ask: ask("NPM_TOKEN", "Publish the package."), fails: true },
      play: typed,
    },
  },
});
