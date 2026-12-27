import { useEffect, useEffectEvent, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import type { ModelsState } from "../ops";
import { t } from "../strings";
import { ConnectionError, ConnectionFooter, SecretField, SignInWaiting } from "./ModelConnectionFields";
import type { Run } from "./modelConnections";

function loginMessage(error: string) {
  switch (error) {
    case "machine_start_failed":
      return t("settingsWindow.models.claude.machineStartFailed");
    case "shared_machine":
      return t("settingsWindow.models.claude.shared");
    case "owner_unknown":
      return t("settingsWindow.models.claude.ownerUnknown");
    case "unsupported":
      return t("settingsWindow.models.claude.updateMachine");
    case "expired":
      return t("settingsWindow.models.claude.expired");
    case "bad_code":
      return t("settingsWindow.models.cloud.codeInvalid");
    case "busy":
      return t("settingsWindow.models.claude.busy");
    default:
      return t("settingsWindow.models.claude.failed");
  }
}

export function GoogleLoginForm({
  agent,
  models,
  busy,
  run,
  onClose,
  onCancel,
  onUseApiKey,
  error,
}: {
  agent: "antigravity" | "gemini";
  models: ModelsState;
  busy: boolean;
  run: Run;
  onClose(): void;
  onCancel(): void;
  onUseApiKey?: () => void;
  error: string | null;
}) {
  const login = agent === "antigravity" ? models.cloudAntigravityLogin : models.cloudGeminiLogin;
  const phase = login?.phase ?? "idle";
  const [code, setCode] = useState("");
  const active = phase === "preparing" || phase === "approving" || phase === "code";
  const attempt = useRef({ requested: active, sawActive: active, previous: login?.completion });
  const completion = login?.completion;
  const close = useEffectEvent(onClose);
  useEffect(() => {
    if (active) {
      attempt.current.sawActive = true;
    } else if (
      phase === "connected" &&
      attempt.current.requested &&
      (completion ? completion !== attempt.current.previous : attempt.current.sawActive)
    ) {
      attempt.current.requested = false;
      close();
    }
  }, [active, completion, phase]);

  const fallback = phase === "code";
  const disabled = phase === "disabled" || phase === "connected";
  const preparing = phase === "preparing";
  const waiting = preparing || phase === "approving" || phase === "cancelling";
  const valid = /^[!-~]{1,4096}$/.test(code.trim());
  const failure = error ?? (login?.error ? loginMessage(login.error) : undefined);

  return (
    <form
      className="models-form"
      data-models-google-form={agent}
      data-login={phase}
      onSubmit={(event) => {
        event.preventDefault();
        if (disabled || waiting || busy) return;
        if (fallback) {
          if (!valid) return;
          const value = code.trim();
          setCode("");
          void run({ action: "finishGoogleLogin", agent, code: value });
        } else {
          attempt.current = { requested: true, sawActive: false, previous: completion };
          void run({ action: "connectGoogleLogin", agent });
        }
      }}
    >
      {login?.machineName && <p className="row-help">{login.machineName}</p>}
      {phase === "connected" && <output className="row-help">{t("settingsWindow.models.claude.connected")}</output>}
      {preparing ? (
        <SignInWaiting title={t("settingsWindow.models.claude.preparing")} />
      ) : waiting ? (
        <SignInWaiting>
          {t(
            phase === "cancelling" ? "settingsWindow.models.cloud.cancelling" : "settingsWindow.models.waiting.browser",
          )}
        </SignInWaiting>
      ) : null}
      {fallback && (
        <SecretField
          label={t("settingsWindow.models.cloud.code")}
          value={code}
          onChange={setCode}
          disabled={busy}
          maxLength={4096}
        />
      )}
      {failure && <ConnectionError>{failure}</ConnectionError>}
      {onUseApiKey && !waiting && !fallback && (
        <div className="models-alternative">
          <Button variant="ghost" size="sm" type="button" onClick={onUseApiKey}>
            {t("settingsWindow.models.catalog.apiKeys")}
          </Button>
        </div>
      )}
      <ConnectionFooter
        onClose={onCancel}
        busy={busy}
        disabled={disabled || (fallback && !valid)}
        failed={!disabled && !!failure}
        connectAction={fallback ? "finishGoogleLogin" : "connectGoogleLogin"}
        loading={waiting || busy}
      />
    </form>
  );
}
