// l10n-allow-file: interactive gallery fixtures for the Apps tier.
import { useState } from "react";
import { experimentArm } from "../../experiments/experiment";
import { componentEntry } from "../../gallery/format";
import { Button } from "../../ui/Button";
import { Popover } from "../../ui/Popover";
import { appsTier } from "./appsTier.experiment";
import "./AppsPublish.gallery.css";

type Props = { state: "preview" | "ready" | "failed" | "live" };

function AppsPublishGallery({ state }: Props) {
  const enabled = experimentArm(appsTier) === "on";
  const [trigger, setTrigger] = useState<HTMLButtonElement | null>(null);
  const [open, setOpen] = useState(state === "ready" || state === "failed");
  const [name, setName] = useState("Invoice triage");
  const [audience, setAudience] = useState("private");
  const [published, setPublished] = useState(state === "live" || state === "failed" ? "Invoice triage" : "");
  const [version, setVersion] = useState(published ? 1 : 0);
  const [failed, setFailed] = useState(state === "failed");
  return (
    <div className="apps-publish-gallery">
      <aside>
        {enabled && (
          <section aria-label="Apps">
            <h3>Apps</h3>
            {published && (
              <div>
                {published} <small>v{version}</small>
              </div>
            )}
          </section>
        )}
        <h3>Chats</h3>
        <div>Invoice triage tool</div>
      </aside>
      <main>
        <header>
          <span>Preview · port 5173</span>
          {enabled && (
            <Button ref={setTrigger} onClick={() => setOpen(true)}>
              Publish
            </Button>
          )}
        </header>
        <h3>Invoices</h3>
        <p>November invoices</p>
      </main>
      {enabled && (
        <Popover anchor={trigger} open={open} onOpenChange={setOpen} label="Publish as an app" align="end">
          <form
            className="apps-publish-form"
            onSubmit={(event) => {
              event.preventDefault();
              setPublished(name.trim());
              setVersion(version + 1);
              setFailed(false);
              setOpen(false);
            }}
          >
            <strong>Publish as an app</strong>
            <label>
              Name
              <input required value={name} onChange={(event) => setName(event.target.value)} />
            </label>
            <label>
              Runs<code>npm run start · ~/work/triage @ 3f9c2e1</code>
            </label>
            <label>
              Who can open it
              <select value={audience} onChange={(event) => setAudience(event.target.value)}>
                <option value="private">Only me</option>
                <option value="team">Team</option>
              </select>
            </label>
            {failed && <output>v2 failed its health check. v1 is still live.</output>}
            <footer>
              <Button onClick={() => setOpen(false)}>Cancel</Button>
              <Button type="submit" variant="solid" disabled={!name.trim()}>
                Publish v{version + 1}
              </Button>
            </footer>
          </form>
        </Popover>
      )}
    </div>
  );
}

export default componentEntry<Props>({
  id: "apps.publish",
  title: "Publish a Cloud preview",
  area: "Cloud",
  height: 360,
  covers: ["pages/cloud/AppsPublish.gallery.tsx#AppsPublishGallery"],
  load: async () => AppsPublishGallery,
  variants: {
    preview: { note: "A Cloud preview before publication.", props: { state: "preview" } },
    ready: { note: "Review the name, source command and audience.", props: { state: "ready" } },
    live: { note: "The published app in the sidebar.", props: { state: "live" } },
    failed: { note: "A failed update keeps the previous live version.", props: { state: "failed" } },
  },
  experiment: { definition: appsTier, script: [] },
});
