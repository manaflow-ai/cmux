// The browser half of run.mjs: the wasm client (wasm-bindgen --target web, served at ./pkg/) over a
// real WebSocket to examples/ws_daemon.rs. window.remoteWebCheck(url) resolves with what the client saw.
import init, { RemoteWebClient } from "./pkg/cmux_remote_web.js";

const ready = init();

window.remoteWebCheck = async (url, request, controlLine) => {
  await ready;
  // The daemon's Noise public key; in the product the platform's signed-in answer names it.
  const daemonKey = Uint8Array.from(new URL(url).searchParams.get("key").match(/../g), (hex) => parseInt(hex, 16));
  const key = crypto.getRandomValues(new Uint8Array(32));
  const session = crypto.getRandomValues(new Uint8Array(16));
  const client = new RemoteWebClient(key, daemonKey, session, "playwright-tab", "a-signed-grant");
  const ws = new WebSocket(url);
  ws.binaryType = "arraybuffer";
  const flush = () => {
    for (let out = client.nextOutbound(); out; out = client.nextOutbound()) ws.send(out);
  };
  return await new Promise((resolve) => {
    const states = [];
    let opened = false;
    let event;
    let control;
    const finish = (result) => {
      ws.close();
      resolve({ states, ...result });
    };
    ws.onopen = () => {
      try {
        client.start();
        states.push(client.state());
        flush();
      } catch (error) {
        finish({ error: String(error) });
      }
    };
    ws.onmessage = (message) => {
      try {
        client.receive(new Uint8Array(message.data));
        const state = client.state();
        if (states.at(-1) !== state) states.push(state);
        if (state === "established" && !opened) {
          opened = true;
          client.openControl();
          client.sendControl(new TextEncoder().encode(controlLine));
          client.openAcpmux();
          client.sendAcpmux(new TextEncoder().encode(request));
        }
        flush();
        event ??= client.nextEvent();
        control ??= client.nextControl();
        if (event && control) {
          finish({ event: new TextDecoder().decode(event), control: new TextDecoder().decode(control) });
        }
      } catch (error) {
        finish({ error: String(error) });
      }
    };
    ws.onerror = () => finish({ error: "websocket error" });
    ws.onclose = (close) => finish({ error: `websocket closed (${close.code})` });
  });
};
