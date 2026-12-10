"use client";

import { BrowserPane } from "../live-demo/browser-pane";
import { ChatPane } from "../live-demo/chat-pane";
import { MODEL_CATALOG, type ChatMessage } from "../live-demo/interactive-data";
import { AgentDrivingBadge } from "./cmux-site-pages";
import { Macro3DStage, useScenePlayer, type MacroCamera, type SceneSpec } from "./scene-player";

/**
 * Real Chrome in cmux, in the live window's own chat and browser panes: the
 * browser split carries your Chrome extensions, and when @Browser Use hits a
 * sign-in it asks for your passkey, then carries on in the signed-in tab.
 */

type ChromeFrame = {
  shot: MacroCamera;
  step: "extensions" | "passkey" | "signed-in";
  sec: number;
};

const FLAT: MacroCamera = { scale: 1 };

export const CHROME_SCENE_SPEC: SceneSpec<ChromeFrame> = {
  id: "chrome",
  title: "Chrome extensions and passkeys",
  width: 820,
  height: 640,
  staticStepIndex: 1,
  steps: [
    { id: "extensions", durationMs: 2800, state: { shot: FLAT, step: "extensions", sec: 3 } },
    { id: "passkey", durationMs: 3000, state: { shot: FLAT, step: "passkey", sec: 7 } },
    { id: "signed-in", durationMs: 3400, state: { shot: FLAT, step: "signed-in", sec: 11 } },
  ],
};

const OPUS_MODEL = MODEL_CATALOG[0];
const noop = () => {};

const USER_MSG: ChatMessage = {
  id: "ch-u1",
  role: "user",
  mention: { kind: "browser-use" },
  text: "open PR #418 on GitHub and check the review",
};

// Initials on colored tiles, not the extensions' own logos.
const EXTENSIONS = [
  { name: "1Password", color: "#1a6dff", letter: "1" },
  { name: "uBlock Origin", color: "#800000", letter: "u" },
  { name: "React Developer Tools", color: "#20232a", letter: "R", ink: "#61dafb" },
  { name: "Dark Reader", color: "#2b2d30", letter: "D", ink: "#e8e6e3" },
];

function ExtensionsMenu() {
  return (
    <div className="mc-chr-menu">
      <div className="mc-chr-menu-head">Extensions</div>
      {EXTENSIONS.map((ext) => (
        <div key={ext.name} className="mc-chr-menu-row">
          <span className="mc-chr-ext" style={{ background: ext.color, color: ext.ink ?? "#fff" }}>
            {ext.letter}
          </span>
          <span className="mc-chr-menu-name">{ext.name}</span>
        </div>
      ))}
      <div className="mc-chr-menu-foot">Manage extensions</div>
    </div>
  );
}

function SignInPage() {
  return (
    <div className="mc-chr-signin">
      <div className="mc-chr-signin-title">Sign in to GitHub</div>
      <div className="mc-chr-signin-field" />
      <div className="mc-chr-signin-field" />
      <div className="mc-chr-signin-btn">Sign in with a passkey</div>
    </div>
  );
}

function PasskeySheet() {
  return (
    <div className="mc-chr-sheet">
      <div className="mc-chr-sheet-title">Sign in to github.com?</div>
      <div className="mc-chr-sheet-body">Use your passkey for dev@cmux.dev</div>
      <svg className="mc-chr-touchid" width="44" height="44" viewBox="0 0 24 24" fill="none" aria-hidden="true">
        <path
          d="M12 3a8 8 0 0 0-8 8v1M20 12v-1a8 8 0 0 0-3-6.24M8 20.5A11 11 0 0 1 7 16v-5a5 5 0 0 1 10 0v2M12 11v5a7 7 0 0 0 2 5M17 16.5a14 14 0 0 1-.5 3.5M9.5 11a2.5 2.5 0 0 1 5 0"
          stroke="currentColor"
          strokeWidth="1.4"
          strokeLinecap="round"
        />
      </svg>
      <div className="mc-chr-sheet-hint">Touch ID</div>
    </div>
  );
}

export function ChromeScene({ label }: { label: string }) {
  const player = useScenePlayer(CHROME_SCENE_SPEC);
  const frame = player.step.state;
  const done = frame.step === "signed-in";
  const messages: ChatMessage[] = [
    USER_MSG,
    done
      ? {
          id: "ch-a1",
          role: "assistant",
          workedLabel: `Worked for ${frame.sec}s`,
          text: "Signed in with your passkey and opened PR #418. One approval, no changes requested.",
        }
      : {
          id: "ch-w",
          role: "assistant",
          text: "",
          workingLabel: `Working for ${frame.sec}s`,
          workingActivity:
            frame.step === "passkey" ? "Waiting for your passkey" : "Open github.com in cmux browser",
        },
  ];

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={CHROME_SCENE_SPEC.width}
      height={CHROME_SCENE_SPEC.height}
      label={label}
      tone="dark"
      camera={frame.shot}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="cmux-demo mc-real-host mc-chr-host" data-ready="1" inert>
        <div className="cm-window mc-real-win mc-chr-win">
          <div className="mc-real-chat-col mc-chr-chat">
            <ChatPane
              tabTitle="PR #418 review"
              messages={messages}
              selectedModel={OPUS_MODEL}
              reasoning="Low"
              fastMode={false}
              permissionMode="bypass"
              modelPickerOpen={false}
              showRightSplit
              onToggleModelPicker={noop}
              onCloseModelPicker={noop}
              onSelectModel={noop}
              onSelectReasoning={noop}
              onToggleFast={noop}
              onSelectPermission={noop}
              onSendMessage={noop}
              onResolvePermission={noop}
              onOpenNewTab={noop}
            />
          </div>
          <div className="cm-vdivider" />
          <div className="mc-real-browser-col mc-chr-browser">
            {done ? (
              <BrowserPane activeTab="github-pr" onSelectTab={noop} onOpenNewTab={noop} />
            ) : (
              <BrowserPane
                activeTab="localhost"
                onSelectTab={noop}
                onOpenNewTab={noop}
                page={{
                  title: "Sign in to GitHub",
                  url: "github.com/login",
                  content: (
                    <div className="mc-site-wrap">
                      <SignInPage />
                      <AgentDrivingBadge>Browser Use is driving</AgentDrivingBadge>
                    </div>
                  ),
                }}
              />
            )}
            {frame.step === "extensions" && <ExtensionsMenu />}
            {frame.step === "passkey" && <PasskeySheet />}
          </div>
        </div>
      </div>
    </Macro3DStage>
  );
}
