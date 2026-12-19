// l10n-allow-file: gallery fixtures (sample replies, paths and images), not shipped UI.
// Screenshots in replies (inlineMedia.ts, chips/ReplyImage.tsx `thumb`): agents show UI with images
// instead of describing it. A before/after pair sits side by side, a labelled pair one per line
// does too, an image path in a sentence stays its chip with the thumbnail under the paragraph, a
// PR's media on raw.githubusercontent.com loads at once, and an image from any other site waits for Load image in
// the same frame.
import { agentPaneEntry, type ChipHostFixture } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { activity, assistant, chat, summary, tool, user } from "../../../gallery/fixtures/acpmux";
import { LOGIN_TESTS_MP4 } from "../../../gallery/fixtures/toolImages";
import { sampleChart, sampleDiagram, sampleGradient } from "../mockFixture";

const ROOT = "/Users/you/src/atlas-web";
const BEFORE = `${ROOT}/shots/tabs-before.png`;
const AFTER = `${ROOT}/shots/tabs-after.png`;
const SIDEBAR = `${ROOT}/shots/sidebar.png`;
const PR_MEDIA = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/23650/tabs-light.png";
const PR_BEFORE = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/24546/tray-before-dark.png";
const PR_AFTER = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/24546/tray-after-dark.png";
const WEB_IMAGE = "https://images.example.test/gallery/chart.png";
const VIDEO = `${ROOT}/out/login-tests.mp4`;
const VIDEO_BEFORE = `${ROOT}/out/palette-before.mp4`;
const VIDEO_AFTER = `${ROOT}/out/palette-after.mp4`;
const PALETTE = `${ROOT}/shots/palette-before-after-together.png`;
const CLIP = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/49596/tool-burst-clean-send-x1.mp4";
const AUDIO = `${ROOT}/out/notification.wav`;
const REEL = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/nightly-next/3969193/reel.mp4";
const ELSEWHERE_CLIP = "https://media.example.test/recordings/login-flow.mp4";
const MP4 = `data:video/mp4;base64,${LOGIN_TESTS_MP4}`;

const svg = (markup: string) => `data:image/svg+xml;base64,${btoa(markup)}`;

// One second of silent mono PCM, made locally for the gallery; no external media dependency.
function silentWav(): string {
  const samples = 8000;
  const bytes = new Uint8Array(44 + samples);
  const view = new DataView(bytes.buffer);
  const tag = (offset: number, text: string) => {
    for (let index = 0; index < text.length; index++) bytes[offset + index] = text.charCodeAt(index);
  };
  tag(0, "RIFF");
  view.setUint32(4, bytes.length - 8, true);
  tag(8, "WAVE");
  tag(12, "fmt ");
  view.setUint32(16, 16, true);
  view.setUint16(20, 1, true);
  view.setUint16(22, 1, true);
  view.setUint32(24, samples, true);
  view.setUint32(28, samples, true);
  view.setUint16(32, 1, true);
  view.setUint16(34, 8, true);
  tag(36, "data");
  view.setUint32(40, samples, true);
  bytes.fill(128, 44);
  return `data:audio/wav;base64,${btoa(String.fromCharCode(...bytes))}`;
}

const HOST: ChipHostFixture = {
  paths: {
    [BEFORE]: { place: "root", folder: false },
    [AFTER]: { place: "root", folder: false },
    [SIDEBAR]: { place: "root", folder: false },
    [VIDEO]: { place: "root", folder: false },
    [VIDEO_BEFORE]: { place: "root", folder: false },
    [VIDEO_AFTER]: { place: "root", folder: false },
    [PALETTE]: { place: "root", folder: false },
    [AUDIO]: { place: "root", folder: false },
  },
  images: {
    [BEFORE]: svg(sampleChart()),
    [AFTER]: svg(sampleGradient()),
    [SIDEBAR]: svg(sampleDiagram()),
    [PR_MEDIA]: svg(sampleGradient()),
    [PR_BEFORE]: svg(sampleChart()),
    [PR_AFTER]: svg(sampleGradient()),
    [WEB_IMAGE]: svg(sampleDiagram()),
    [PALETTE]: svg(sampleChart()),
  },
  media: { [VIDEO]: MP4, [VIDEO_BEFORE]: MP4, [VIDEO_AFTER]: MP4, [REEL]: MP4, [CLIP]: MP4, [AUDIO]: silentWav() },
  // As the host answers it: raw.githubusercontent.com loads without a click (AgentPaneSafeFetch.clickFreeImageHosts),
  // and so do a PR's clips and GitHub user attachments (AgentPaneSafeFetch.clickFreeMediaSources).
  policy: {
    outsideRoots: "confirm",
    remoteImages: "click",
    clickFreeImageHosts: ["raw.githubusercontent.com"],
    clickFreeMediaSources: ["https://raw.githubusercontent.com/", "https://github.com/user-attachments/assets/"],
  },
};

/// The pointer on the video's Open in tab and Expand (between them, on neither), once the video's
/// first frame is read, so the frame shows its poster. The matrix runner's trusted pointer shows
/// them (`.cv-media:hover`); the shell's DOM events do not.
const hoverActions: Play = async (ctx) => {
  await ctx.waitFor(
    () => (ctx.document.querySelector<HTMLVideoElement>(".cv-media.is-video video")?.readyState ?? 0) >= 2,
  );
  await ctx.hover({ selector: ".cv-media.is-video .cv-media__actions" });
};

/// A click on the poster plays it with the player's controls; it is held still at 1 s for the
/// capture, with the pointer on Open in tab and Expand.
const playThenHover: Play = async (ctx) => {
  await ctx.waitFor(
    () => (ctx.document.querySelector<HTMLVideoElement>(".cv-media.is-video video")?.readyState ?? 0) >= 2,
  );
  await ctx.click({ selector: ".cv-media.is-video button.cv-media__poster" });
  await ctx.waitFor(() => ctx.document.querySelector(".cv-media__frame.is-playing"));
  const video = ctx.document.querySelector<HTMLVideoElement>(".cv-media.is-video video")!;
  video.pause();
  video.currentTime = 1;
  await ctx.waitFor(() => !video.seeking && video.readyState >= 2);
  await hoverActions(ctx);
};

const reply = (prompt: string, text: string) =>
  chat([user(prompt, 3), assistant(text, 2.9), summary(2.9)], { title: prompt });
const recording = reply("Record the login tests", `The recording of the six login tests:\n\n![Login tests](${VIDEO})`);

export default agentPaneEntry({
  id: "agent-pane.inline-media",
  title: "Screenshots in replies",
  area: "Agent pane",
  height: 560,
  covers: [
    "agent-session/acpmux/conversation/Markdown.tsx",
    "agent-session/acpmux/chips/ReplyImage.tsx#OpenableImage",
    "agent-session/acpmux/chips/ReplyMedia.tsx#VideoThumbnail",
    "agent-session/acpmux/toolImages.ts",
    "agent-session/acpmux/conversation/icons.tsx#OpenTab",
    "agent-session/acpmux/chips/VideoPlayback.tsx",
  ],
  variants: {
    "tool-audio": {
      note: "A completed tool prints an audio path: the file plays inline through the host, with controls and no autoplay.",
      chipHost: HOST,
      snapshot: chat([
        user("Generate a notification sound", 4),
        activity(
          [
            tool("render-audio", "execute", "completed", {
              command: "render-audio",
              output: `Saved ${AUDIO}\n`,
              exitCode: 0,
            }),
          ],
          3.8,
        ),
        assistant("The sound is ready to preview.", 3.6),
        summary(3.6, { status: "completed", toolCount: 1 }),
      ]),
      play: async (ctx) => {
        await ctx.click({ selector: ".cv-worked.is-toggle" });
        await ctx.waitFor(() => ctx.document.querySelector(".cv-tool"));
      },
    },
    "before-after": {
      note: "Two Markdown images on one line: side by side, captioned by their alt text; each opens the viewer.",
      chipHost: HOST,
      snapshot: reply(
        "Make the tab group line thinner",
        `The group line is thinner now, with a small gap under the header.\n\n![Before](${BEFORE}) ![After](${AFTER})`,
      ),
    },
    "labelled-lines": {
      note: "Bare paths with Before:/After: labels on their own lines: the same side-by-side pair.",
      chipHost: HOST,
      snapshot: reply("Show me the change", `Here it is:\n\n**Before:** ${BEFORE}\n**After:** ${AFTER}`),
    },
    "path-in-sentence": {
      note: "An image path in a sentence stays a chip; its thumbnail draws under the paragraph.",
      chipHost: HOST,
      snapshot: reply(
        "Screenshot the sidebar",
        `Saved the sidebar screenshot to ${SIDEBAR}; the hover row now uses the theme accent.`,
      ),
    },
    "pr-media": {
      note: "A PR's media address on raw.githubusercontent.com loads at once under images.remote = click (the click-free site).",
      chipHost: HOST,
      snapshot: reply("Where are the PR screenshots?", `Light mode:\n\n![Tabs, light](${PR_MEDIA})`),
    },
    "pr-media-pair": {
      note: "A before/after pair from a PR's media on raw.githubusercontent.com: both draw inline side by side, no Load image.",
      chipHost: HOST,
      snapshot: reply(
        "Is the tray glass now?",
        `A Codex reviewer approved it and the compile passed.\n\n![](${PR_BEFORE}) ![](${PR_AFTER})\n\nAbove is before and after in dark.`,
      ),
    },
    "web-image": {
      note: "An image from any other site still waits for Load image in the glass frame (images.remote = click).",
      chipHost: HOST,
      snapshot: reply("Show the chart", `The chart:\n\n![Chart](${WEB_IMAGE})`),
    },
    "video-thumbnail": {
      note: "Before hover intent: a video in a reply shows its poster frame, a glass play button and its length.",
      chipHost: HOST,
      snapshot: recording,
    },
    "video-hovered": {
      note: "The pointer on a video before it plays: Open in tab and Expand in its top corner, over the poster.",
      chipHost: HOST,
      snapshot: recording,
      play: hoverActions,
    },
    "video-playing": {
      note: "A playing video (held at 1 s) with the pointer on it: the player's controls with Open in tab and Expand.",
      chipHost: HOST,
      snapshot: recording,
      play: playThenHover,
    },
    "video-short-playing": {
      note: "A 100 px player keeps Open in tab and Expand above the video, clear of both native control bars.",
      chipHost: HOST,
      snapshot: recording,
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelector(".cv-media.is-video video"));
        const video = ctx.document.querySelector<HTMLVideoElement>(".cv-media.is-video video")!;
        video.style.height = "100px";
        video.style.width = "360px";
        video.style.objectFit = "contain";
        await ctx.waitFor(() => ctx.document.querySelector(".cv-media.has-short-video"));
        // Paint the fixture resize before measuring the separate playback click.
        const view = ctx.document.defaultView!;
        await new Promise<void>((resolve) =>
          view.requestAnimationFrame(() => view.requestAnimationFrame(() => resolve())),
        );
        await playThenHover(ctx);
      },
    },
    "video-hover-intent": {
      note: "After hover intent: the muted preview starts after a deliberate 250 ms rest and the poster eases back; motion-off users stay on the poster.",
      chipHost: HOST,
      snapshot: reply("Record the login tests", `The recording of the six login tests:\n\n![Login tests](${VIDEO})`),
      play: async (ctx) => {
        await ctx.hover({ selector: ".cv-media__poster" });
        await ctx.waitFor(() => ctx.document.querySelector('.cv-media__frame[data-previewing="true"]'));
      },
    },
    // Leo, 2026-11-22: "is there a way we can just watch the .mp4s in the app? i want that. in-app video
    // player." and "shouldn't these, like the in-app videos, and probably gifs, be rendered in the app?"
    "video-in-sentence": {
      note: "A PR clip's address and a local recording in a sentence stay links there; both play under the paragraph, each its poster frame at its own shape, with no click (a PR clip is a click-free source).",
      chipHost: HOST,
      snapshot: reply(
        "Did the burst send get smoother?",
        `Yes: ${CLIP} is the clean send at 1x, and the local run is \`${VIDEO}\`.`,
      ),
    },
    // Lawrence, 2026-12-04, of a PR clip that drew as an empty card with only its site, the link and
    // Load video: "can we handle videos better".
    "video-link-in-sentence": {
      note: "A subagent report's [clip](PR clip) inside a sentence: the sentence stays whole with its link, and the clip plays under it at once, its first frame as the poster.",
      chipHost: HOST,
      snapshot: reply(
        "Did the column fix land?",
        `**Shots and clip:** the PR body has a before/after table and a [clip](${CLIP}), captured on the build host. Host names are blacked out.`,
      ),
    },
    "video-elsewhere": {
      note: "A clip on any other site keeps the click (it would tell that site the chat was read): one line with its name, its site and Load video, never an empty card.",
      chipHost: { ...HOST, media: { ...HOST.media, [ELSEWHERE_CLIP]: MP4 } },
      snapshot: reply("Where is the recording?", `The [login flow recording](${ELSEWHERE_CLIP}) shows the fix.`),
    },
    "video-elsewhere-unavailable": {
      note: "Load on a clip the host could not fetch (gone, unreachable): the same line says Unavailable, keeps the link, and Load tries again.",
      chipHost: HOST,
      snapshot: reply("Where is the recording?", `The [login flow recording](${ELSEWHERE_CLIP}) shows the fix.`),
      play: async (ctx) => {
        await ctx.click({ selector: ".cv-media.is-remote .cv-image-placeholder__load" });
        await ctx.waitFor(() => ctx.document.querySelector(".cv-media.is-remote[data-failed]"));
      },
    },
    "video-pair": {
      note: "A before/after pair of clips on their own lines: side by side, captioned, with Compare under them.",
      chipHost: HOST,
      snapshot: reply("Record the palette before and after", `**Before:** ${VIDEO_BEFORE}\n**After:** ${VIDEO_AFTER}`),
    },
    "video-compare": {
      note: "Compare open: both clips over the pane on one clock, with play, scrub, the clock, 0.5x/1x/2x, frame step and loop.",
      chipHost: HOST,
      snapshot: reply("Record the palette before and after", `**Before:** ${VIDEO_BEFORE}\n**After:** ${VIDEO_AFTER}`),
      play: async (ctx) => {
        await ctx.click({ selector: ".cv-thumbs__compare" });
        await ctx.waitFor(
          () =>
            (ctx.document.querySelector<HTMLVideoElement>(".cv-compare__clip:last-child video")?.readyState ?? 0) >= 2,
        );
      },
    },
    "video-compare-stacked": {
      note: "Compare with Stacked: one clip above the other, for wide recordings.",
      chipHost: HOST,
      snapshot: reply("Record the palette before and after", `**Before:** ${VIDEO_BEFORE}\n**After:** ${VIDEO_AFTER}`),
      play: async (ctx) => {
        await ctx.click({ selector: ".cv-thumbs__compare" });
        await ctx.waitFor(() => ctx.document.querySelector(".cv-compare__stage"));
        const stacked = [
          ...ctx.document.querySelectorAll<HTMLButtonElement>(
            ".cv-compare .acpmux-image-viewer-bar .cv-playback__button",
          ),
        ].at(-1)!;
        stacked.click();
        await ctx.waitFor(() => ctx.document.querySelector(".cv-compare__stage.is-stack"));
      },
    },
    "video-viewer-controls": {
      note: "Expand: the large player with its row under the video: play, a scrub bar with the clock, mute, 0.5x/1x/2x, frame step and loop.",
      chipHost: HOST,
      snapshot: recording,
      play: async (ctx) => {
        await ctx.waitFor(
          () => (ctx.document.querySelector<HTMLVideoElement>(".cv-media.is-video video")?.readyState ?? 0) >= 2,
        );
        await ctx.click({ selector: ".cv-media.is-video .cv-media__expand" });
        await ctx.waitFor(() => ctx.document.querySelector(".cv-media-viewer__controls .cv-playback"));
        await ctx.click({ selector: ".cv-media-viewer__controls .cv-playback__rate:nth-child(3)" });
        await ctx.click({ selector: ".cv-media-viewer__controls .cv-playback__loop" });
      },
    },
    "video-link-click": {
      note: "A click on a PR clip's link chip plays it in the large player instead of a browser tab that would download it.",
      chipHost: HOST,
      snapshot: reply("Where is the clip?", `Here: [the clean send](${CLIP}).`),
      play: async (ctx) => {
        await ctx.click({ selector: `a.cv-link.is-web[href="${CLIP}"]` });
        await ctx.waitFor(() => ctx.document.querySelector(".cv-media-viewer__controls .cv-playback"));
      },
    },
    "image-in-code": {
      note: "A screenshot path written as code (as agents often do) keeps its chip and draws its thumbnail under the paragraph.",
      chipHost: HOST,
      snapshot: reply("Show the palette", `Saved \`${PALETTE}\`; the hover row now uses the accent.`),
    },
    "web-video-thumbnail": {
      note: "A nightly reel link alone on its line with images.remote = always: the host's checked copy draws as the same thumbnail.",
      chipHost: { ...HOST, policy: { outsideRoots: "confirm", remoteImages: "always" } },
      snapshot: reply("What changed in the last nightly?", `The nightly reel:\n\n${REEL}`),
    },
  },
});
