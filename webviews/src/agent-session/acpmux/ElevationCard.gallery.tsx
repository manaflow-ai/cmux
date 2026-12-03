// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import { ElevationCard } from "./ElevationCard";
import type { AcpmuxSecretAsk } from "./model";

type Props = { ask: AcpmuxSecretAsk; fails?: boolean };

const ask = (argv: string[], reason: string, timeoutSecs?: number): AcpmuxSecretAsk => ({
  secretId: "s1",
  name: "sudo",
  reason,
  elevation: { argv, host: "leos-mbp", ...(timeoutSecs ? { timeoutSecs } : {}) },
});

function GalleryElevationCard({ ask, fails }: Props) {
  return (
    // Where App.tsx draws it: the asks stack above the composer, as the permission card's gallery does.
    <div className="acpmux-shell" data-elevation-fixture style={{ paddingTop: 12 }}>
      <div className="acpmux-main">
        <div className="acpmux-permission acpmux-asks-stack">
          <ElevationCard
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
  await ctx.type("correct horse", { selector: ".acpmux-elevation-card-field" });
  await ctx.click({ role: "button", name: "Approve" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-elevation-card-field[aria-invalid=true]"));
};

export default componentEntry<Props>({
  id: "agent-pane.elevation-card",
  title: "Sudo card (request_elevation)",
  area: "Agent pane",
  height: 200,
  widths: { narrow: 360, normal: 520, wide: 720 },
  anchors: [{ selector: "[data-elevation-fixture]" }],
  covers: ["agent-session/acpmux/ElevationCard.tsx#ElevationCard"],
  styles: () =>
    Promise.all([
      import("../../ui/glass/glass.css"),
      import("../../ui/controls.css"),
      import("./styles.css"),
      import("./conversation/conversation.css"),
    ]),
  load: async () => GalleryElevationCard,
  variants: {
    "fs-usage": {
      note: "A read-only diagnostic with a time limit: the exact argv, the reason, an empty field.",
      props: {
        ask: ask(
          ["fs_usage", "-w", "-f", "filesys", "-t", "10"],
          "See which process keeps writing to disk while the build stalls.",
          20,
        ),
      },
    },
    "quoted-args": {
      note: "Arguments with spaces and quotes are drawn quoted, as sudo gets them (no shell).",
      props: {
        ask: ask(
          ["launchctl", "kickstart", "-k", "system/com.apple.mDNSResponder", "it's a test"],
          "Restart DNS, as you asked, after the resolver hung.",
        ),
      },
    },
    "long-command": {
      note: "A long argv wraps inside its block; Approve stays on the field's row.",
      props: {
        ask: ask(
          [
            "log",
            "show",
            "--predicate",
            'process == "kernel" AND eventMessage CONTAINS "sandbox"',
            "--last",
            "5m",
            "--style",
            "compact",
          ],
          "Read the kernel's sandbox denials from the last five minutes.",
          120,
        ),
      },
    },
    "shell-script": {
      note: "A long sh -c script with a ten-minute limit: lines break between arguments, never at a flag's dash; the limit reads 10 min.",
      props: {
        ask: ask(
          [
            "/bin/sh",
            "-c",
            "rm -rf /tmp/phonelog.logarchive; /usr/bin/log collect --device-udid 00008140-000515991453001C --last 2h --output /tmp/phonelog.logarchive && chmod -R a+rX /tmp/phonelog.logarchive",
          ],
          "Collect the last 2 hours of your iPhone's system log over USB, to see which check stops the app from opening terminals (read-only; the archive is made readable so I can filter it).",
          600,
        ),
      },
    },
    "typed-send-failed": {
      note: "A send that failed puts the password back and marks the field.",
      props: { ask: ask(["powermetrics", "-n", "1"], "One sample of CPU power to find the hot process."), fails: true },
      play: typed,
    },
  },
});
