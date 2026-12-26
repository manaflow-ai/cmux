import { useEffect, useState } from "react";
import { Link } from "../../router.tsx";
import { ago, Dot, Empty, ErrorNote, Page, Section, useAction } from "../../ui.tsx";
import { useSession } from "../state.ts";
import { View } from "../terminal-view.tsx";
import { Chat, Chats } from "./chat.tsx";
import { base64, type DeviceKey } from "./key.ts";
import { type MacState, type MacWorkspace, useMac } from "./mac.ts";
import { addBrowser, type Browser, forgetBrowser, type OwnMachine, ownOn, removeBrowser, removedHere, resumeAfterSignIn, takeResume, useBrowsers, useDevice, useOwnMachines } from "./machines.ts";

// The person's own Macs: adding this browser, the list, and one Mac's workspaces, terminals and chats.

/** Printable ASCII, because it is shown on every machine of the person. */
const browserName = () => `Browser on ${navigator.platform || "a computer"}`.replace(/[^ -~]/g, "").slice(0, 64);

export function SetUp({ user, removed }: { user: string; removed?: boolean }) {
  const { signInAgain } = useSession();
  const [error, setError] = useState<string | null>(null);
  const [pending, setPending] = useState(false);
  const add = async (back: boolean) => {
    setPending(true);
    setError(null);
    const r = await addBrowser(user, browserName());
    if (r.k === "sign-in" && !back) {
      resumeAfterSignIn(user);
      if (await signInAgain()) return; // the page goes to the sign-in
      setError("You could not be signed out for a new sign-in. Try again.");
    } else if (r.k === "sign-in") setError("The sign-in did not ask who you are. Try again, and sign in when it asks.");
    else if (r.k === "no") setError(r.error);
    setPending(false);
  };
  useEffect(() => {
    if (takeResume(user)) void add(true);
  }, [user]);
  return (
    <Section title="Add this browser" description="A browser that you add can open the terminals and chats of your Macs.">
      {removed && <p>This browser was removed, or it was added more than 30 days ago.</p>}
      <p>Add it only on a computer that is yours. If your last sign-in is older than ten minutes, you sign in again first.</p>
      <p>Each Mac also needs signed-in browsers turned on in cmux on that Mac.</p>
      <button type="button" className="btn primary" disabled={pending} onClick={() => void add(false)}>
        {pending ? "Adding…" : "Add this browser"}
      </button>
      <ErrorNote>{error}</ErrorNote>
    </Section>
  );
}

/** What the page says while a Mac is not open. */
export function macWords(state: MacState): { title: string; text: string } | null {
  switch (state.k) {
    case "open":
      return null;
    case "connecting":
      return { title: "Connecting to your Mac", text: "" };
    case "waiting":
      return { title: "Waiting for your Mac", text: "You just added this browser. Your Mac accepts it within a minute, and this page opens by itself." };
    case "no-key":
      return { title: "This browser is not added", text: "" };
    case "lost":
      return { title: "Your Mac does not answer", text: "Check that it is on and that cmux is open. This page tries again by itself." };
    case "refused":
      return {
        title: state.text,
        text:
          state.code === "consent_required"
            ? "Turn them on in cmux on that Mac. This page opens by itself."
            : state.code === "unknown_browser"
              ? "Remove this browser from the Own Macs page and add it again."
              : "This page tries again by itself.",
      };
  }
}

function Terminals({ machine, workspace }: { machine: OwnMachine; workspace: MacWorkspace }) {
  const link = useMac(machine);
  const [picked, setPicked] = useState<number | null>(null);
  const terminals = workspace.terminals;
  const shown = terminals.find((t) => t.surface === picked) ?? terminals[0];
  return (
    <div className="io-terms own-terms">
      <div className="io-tabs">
        <Link to={`/app/own/${machine.machine}`} className="btn ghost sm" title="All workspaces">
          {workspace.name}
        </Link>
        {terminals.map((t) => (
          <button key={t.surface} type="button" className={`io-tab ${t === shown ? "sel" : ""}`} aria-pressed={t === shown} onClick={() => setPicked(t.surface)}>
            {t.title}
          </button>
        ))}
      </div>
      {shown ? (
        <View key={shown.surface} machineId={machine.machine} termId={String(shown.surface)} open={(size, h) => link.view(shown.surface, size, h)} />
      ) : (
        <div className="io-note">This workspace has no terminal.</div>
      )}
    </div>
  );
}

function Mac({ machine, workspace, chat }: { machine: OwnMachine; workspace?: string; chat?: string }) {
  const link = useMac(machine);
  const here = workspace === undefined ? undefined : link.workspaces?.find((w) => String(w.id) === workspace);
  // A terminal that was open stays on the screen while the connection comes back.
  if (here) return <Terminals machine={machine} workspace={here} />;
  const said = macWords(link.state);
  // A chat that was open stays too. Only a browser that is not added has nothing to wait for.
  if (chat !== undefined && link.state.k !== "no-key") return <Chat machine={machine} link={link} id={chat} lost={said && `${said.title}. ${said.text}`.trim()} />;
  return (
    <Page title={machine.name || machine.host || "Mac"} description="Your own Mac. What you type here runs on it.">
      {said ? (
        <Empty title={said.title}>{link.state.k === "no-key" ? <Link to="/app/own">Add this browser</Link> : said.text}</Empty>
      ) : link.workspaces?.length ? (
        <Section title="Workspaces">
          <div className="table">
            {link.workspaces.map((w) => (
              <Link key={w.id} to={`/app/own/${machine.machine}/${w.id}`} className="table-row">
                <span className="grow ellipsis">{w.name}</span>
                <span className="muted small">
                  {w.terminals.length} terminal{w.terminals.length === 1 ? "" : "s"}
                </span>
              </Link>
            ))}
          </div>
        </Section>
      ) : (
        <Empty title="No workspaces are open on this Mac" />
      )}
      {!said && <Chats machine={machine} link={link} />}
    </Page>
  );
}

export function Browsers({ browsers, mine, user }: { browsers: Browser[]; mine: string; user: string }) {
  const remove = useAction();
  return (
    <Section title="Your browsers" description="Each can open the terminals and chats of your Macs. Signing out removes the browser that you sign out of.">
      <div className="table">
        {browsers.map((b) => (
          <div key={b.public_key} className="table-row">
            <span className="grow ellipsis">
              {b.name}
              {b.public_key === mine && " (this browser)"}
            </span>
            <span className="muted small">{b.last_used_at === null ? `added ${ago(b.added_at)}` : `last used ${ago(b.last_used_at)}`}</span>
            <button
              type="button"
              className="btn sm"
              disabled={remove.pending}
              aria-label={`Remove ${b.name}`}
              onClick={() => void (b.public_key === mine ? forgetBrowser(user) : remove.run(() => removeBrowser(b.public_key)))}
            >
              Remove
            </button>
          </div>
        ))}
      </div>
      <ErrorNote>{remove.error}</ErrorNote>
    </Section>
  );
}

function Macs({ machines, browsers, mine, user }: { machines: OwnMachine[]; browsers: Browser[] | undefined; mine: DeviceKey; user: string }) {
  return (
    <Page title="Own Macs" description="The Macs that you signed in to cmux. The connection is encrypted between this browser and the Mac.">
      {machines.length ? (
        <div className="table">
          {machines.map((m) => (
            <Link key={m.machine} to={`/app/own/${m.machine}`} className="table-row">
              <Dot status="ready" />
              <span className="grow ellipsis">{m.name || m.host || "Mac"}</span>
            </Link>
          ))}
        </div>
      ) : (
        <Empty title="No Mac can be reached">A Mac is listed while it is on and cmux is open on it.</Empty>
      )}
      {browsers && <Browsers browsers={browsers} mine={base64(mine.publicKey)} user={user} />}
    </Page>
  );
}

export default function OwnPage({ params }: { params: Record<string, string> }) {
  const { account } = useSession();
  const listed = useOwnMachines();
  const browsers = useBrowsers().data?.browsers;
  const key = useDevice(account.user.id);
  if (!listed.data || key === undefined)
    return (
      <Page title="Own Macs">
        {listed.loading || (listed.data && key === undefined) ? <div aria-busy="true" /> : <Empty title={ownOn(listed) ? "Your Macs could not be read" : "Own Macs are not available here"}>{ownOn(listed) && listed.error}</Empty>}
      </Page>
    );
  const removed = key !== null && removedHere(browsers, key);
  if (key === null || removed)
    return (
      <Page title="Own Macs">
        <SetUp user={account.user.id} removed={removed} />
      </Page>
    );
  const machine = params.id && listed.data.machines.find((m) => m.machine === params.id);
  if (machine) return <Mac key={machine.machine} machine={machine} workspace={params.workspace} chat={params.chat} />;
  return <Macs machines={listed.data.machines} browsers={browsers} mine={key} user={account.user.id} />;
}
