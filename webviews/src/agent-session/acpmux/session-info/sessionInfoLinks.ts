// How a Session Info link opens (a Sources or Changes row, a server's address, the App-drawn panel's
// rows): the way the same link clicked in the chat opens. A local page (localhost, 127.0.0.1) opens
// beside the chat as the header's Preview does; any other web page through the chip host's
// `browser.openIn` with browserId `cmux`, a cmux browser tab in this workspace (or the App's GitHub
// page for a pull request), as a reply's link does (chips/LinkHoverCard.tsx). A cmux app link is
// left to its anchor, which the App opens in the app (`link.open`, AgentPaneNavigation).
//
// cmux#66270: the panel sent every link to the header's Preview (`pane.action preview`), which the
// App takes only for a local page (`URL.isAgentPanePreview`), and the refusal was dropped, so a
// GitHub pull request, an issue or any web page in Sources or Changes did nothing on click.
import { callChipHost } from "../chips/host";
import { cmuxLinkTarget } from "../conversation/cmuxLinks";

const FAST_PUBLIC_HTTP_RE =
  /^https?:\/\/((?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?:[/?#][A-Za-z0-9\-._~!$&'()*+,;=:@/?#%]*)?$/i;

function webHost(text: string | undefined): string | undefined {
  if (!text) return undefined;
  const fast = FAST_PUBLIC_HTTP_RE.exec(text);
  if (fast) return fast[1]!.toLowerCase();
  try {
    const url = new URL(text);
    return (url.protocol === "http:" || url.protocol === "https:") && url.hostname && !url.username && !url.password
      ? url.hostname
      : undefined;
  } catch {
    return undefined;
  }
}

/// Whether a row's click opens `url` through the page (`openSessionInfoUrl`): a web page. A cmux app
/// link (`cmux://…`, a cmux.com agent link) keeps its anchor's own click, which the App opens.
export function pageOpensLink(url: string | undefined): url is string {
  return webHost(url) !== undefined && cmuxLinkTarget(url!) === undefined;
}

/// Opens `url` as a link in the chat opens (above): `openPreview` (the header's Preview beside the
/// chat) for a local page, falling back to a cmux tab when the App refuses it; a cmux tab for any
/// other web page. Nothing for anything else.
export function openSessionInfoUrl(url: string, openPreview: (url: string) => Promise<unknown>): Promise<unknown> {
  const host = webHost(url);
  if (!host) return Promise.resolve(undefined);
  const inCmux = () => callChipHost("browser.openIn", { url, browserId: "cmux" });
  if (host === "localhost" || host === "127.0.0.1") return openPreview(url).catch(inCmux);
  return inCmux();
}
