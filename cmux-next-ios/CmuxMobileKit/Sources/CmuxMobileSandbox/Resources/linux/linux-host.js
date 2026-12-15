// On-device Linux host: boots a v86 guest and speaks a small protocol to its embedder.
//
// The embedder (the iPhone app's WKWebView bridge, or a Node test) gets events through `sink(event)`:
//   {type: "phase", phase: "loading" | "booting" | "ready" | "error", detail}
//   {type: "tty", data}                     bytes from the user's terminal (ttyS0), a binary string
//   {type: "exec", id, output, status, timedOut, ms}   one agent command's result (ttyS1)
//   {type: "metrics", bootMs}
// and drives it with host.sendTTY(binaryString), host.exec(id, command, timeoutMs), host.interruptAgent().
//
// Two serial ports: ttyS0 is the person's shell, shown in the terminal tab; ttyS1 is a hidden shell the agent
// runs commands in, so its tool calls never type into the person's terminal. Both share the guest's filesystem.
(function (root) {
  "use strict";

  const PROMPT_SUFFIX = "% ";
  const DONE = "\u001eCMUXDONE:";
  const START = "\u001eCMUXSTART:";

  function b64(s) {
    if (typeof btoa === "function") {
      return btoa(unescape(encodeURIComponent(s)));
    }
    return Buffer.from(s, "utf8").toString("base64");
  }

  function createLinuxHost(V86, options, sink) {
    const t0 = Date.now();
    let phase = "loading";
    let emulator = null;
    let ttyBuffer = "";
    let ready = false;
    let agentOut = "";
    let agentShellUp = false;
    const queue = [];
    let current = null;
    let resizes = 0;

    function setPhase(next, detail) {
      phase = next;
      sink({ type: "phase", phase: next, detail: detail || null });
    }

    function fail(code, message) {
      setPhase("error", { code, message: String(message || code) });
    }

    if (typeof WebAssembly !== "object" || typeof WebAssembly.instantiate !== "function") {
      fail("webassembly_unavailable", "WebAssembly is turned off on this device (Lockdown Mode turns it off).");
      return { sendTTY() {}, exec() {}, interruptAgent() {}, destroy() {}, get phase() { return phase; } };
    }

    const enc = typeof TextEncoder === "function" ? new TextEncoder() : null;
    function bytes(s) {
      const out = new Uint8Array(s.length);
      for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i) & 0xff;
      return out;
    }

    try {
      emulator = new V86({
        wasm_path: options.base + "v86.wasm",
        bios: { url: options.base + "seabios.bin" },
        vga_bios: { url: options.base + "vgabios.bin" },
        bzimage: { url: options.base + "linux.bin" },
        filesystem: {},
        uart1: true,
        cmdline: "tsc=reliable mitigations=off random.trust_cpu=on console=ttyS0",
        memory_size: (options.memoryMB || 128) * 1024 * 1024,
        vga_memory_size: 2 * 1024 * 1024,
        autostart: true,
        disable_keyboard: true,
        disable_mouse: true,
        disable_speaker: true,
      });
    } catch (error) {
      fail("emulator_start_failed", error && error.message);
      return { sendTTY() {}, exec() {}, interruptAgent() {}, destroy() {}, get phase() { return phase; } };
    }

    emulator.add_listener("download-error", (e) => fail("asset_missing", "Could not load " + (e && e.file_name)));
    emulator.add_listener("emulator-loaded", () => setPhase("booting"));

    const bootTimer = setTimeout(() => {
      if (!ready) fail("boot_timeout", "Linux did not reach a shell in " + Math.round((options.bootTimeoutMs || 90000) / 1000) + " s.");
    }, options.bootTimeoutMs || 90000);

    function bootstrap() {
      // A hidden shell on ttyS1 for the agent, then a clean screen for the person.
      // The agent's shell runs under a supervisor that traps INT for itself only (a handler, not an
      // ignore, so the shell and its commands still die on ^C) and starts a new shell in the agent's
      // last folder: a Stop or a timeout costs the running command, never the agent's terminal.
      const agentd = [
        "trap : INT",
        "while :; do",
        "  cd \"$(cat /tmp/.cmux-agent-cwd 2>/dev/null || echo /root)\" 2>/dev/null || cd /root",
        "  sh </dev/ttyS1 >/dev/ttyS1 2>&1",
        "done",
      ].join("\n") + "\n";
      const setup = [
        "export HOME=/root; cd /root",
        "stty -F /dev/ttyS1 -echo -onlcr",
        "echo " + b64(agentd) + " | base64 -d > /tmp/.cmux-agentd",
        // Not `( … &)`: a background command of a non-interactive shell ignores SIGINT, and the
        // ignore is inherited, so ^C would never stop an agent's command. busybox setsid forks by
        // itself when it leads a process group, so the prompt returns at once.
        "setsid -c sh /tmp/.cmux-agentd </dev/ttyS1 >/dev/ttyS1 2>&1",
        "printf '" + b64(options.motd || "") + "' | base64 -d > /etc/motd",
        // Screen and scrollback: the boot log and this line go, the terminal starts at the welcome.
        "printf '\\033[H\\033[2J\\033[3J'; cat /etc/motd",
      ].join("; ");
      emulator.serial0_send(setup + "\n");
    }

    // Every byte of the person's console goes to the terminal from the first one: the kernel's
    // boot log is the "booting" state. The shell's first prompt starts the bootstrap, whose own
    // `clear` hands over a clean screen.
    let tail = "";
    let bootstrapped = false;
    emulator.add_listener("serial0-output-byte", (byte) => {
      const c = String.fromCharCode(byte);
      ttyBuffer += c;
      if (ready) return;
      if (phase === "loading") setPhase("booting");
      tail = (tail + c).slice(-16);
      if (!bootstrapped && tail.endsWith(PROMPT_SUFFIX)) {
        bootstrapped = true;
        bootstrap();
      } else if (bootstrapped && tail.indexOf("\u001b[3J") >= 0) {
        ready = true;
        clearTimeout(bootTimer);
        sink({ type: "metrics", bootMs: Date.now() - t0 });
        setPhase("ready");
        pump();
      }
    });

    emulator.add_listener("serial1-output-byte", (byte) => {
      agentShellUp = true;
      agentOut += String.fromCharCode(byte);
      if (!current) return;
      const doneAt = agentOut.indexOf(DONE + current.id + ":");
      if (doneAt < 0) return;
      const end = agentOut.indexOf("\n", doneAt);
      if (end < 0) return;
      const status = parseInt(agentOut.slice(doneAt + DONE.length + current.id.length + 1, end), 10);
      const startTag = START + current.id + "\n";
      const startAt = agentOut.indexOf(startTag);
      const body = agentOut.slice(startAt >= 0 ? startAt + startTag.length : 0, doneAt);
      finish(current, decode(body), isNaN(status) ? -1 : status, false);
      agentOut = agentOut.slice(end + 1);
    });

    function decode(binary) {
      try {
        return decodeURIComponent(escape(binary));
      } catch (_) {
        return binary;
      }
    }

    function finish(job, output, status, timedOut) {
      clearTimeout(job.timer);
      current = null;
      sink({ type: "exec", id: job.id, output, status, timedOut, ms: Date.now() - job.started });
      pump();
    }

    function pump() {
      if (current || !queue.length || !ready) return;
      current = queue.shift();
      current.started = Date.now();
      agentOut = "";
      // A tty line holds at most 4096 bytes (N_TTY's buffer): the command goes over in lines of 1 KB of
      // base64, appended to a file, then runs from it. The shell's prompts between them come before START.
      const encoded = b64(current.command);
      const lines = [": > /tmp/.cmux-agent-cmd.b64"];
      for (let i = 0; i < encoded.length; i += 1024) {
        lines.push("echo " + encoded.slice(i, i + 1024) + " >> /tmp/.cmux-agent-cmd.b64");
      }
      lines.push("echo '" + START + current.id + "'; base64 -d /tmp/.cmux-agent-cmd.b64 > /tmp/.cmux-agent-cmd; " +
        ". /tmp/.cmux-agent-cmd </dev/null 2>&1; s=$?; pwd > /tmp/.cmux-agent-cwd; echo \"" + DONE + current.id + ":$s\"");
      emulator.serial_send_bytes(1, bytes(lines.join("\n") + "\n"));
      const job = current;
      job.timer = setTimeout(() => {
        if (current !== job) return;
        emulator.serial_send_bytes(1, bytes("\u0003"));
        const partial = agentOut;
        agentOut = "";
        finish(job, decode(partial.replace(START + job.id + "\n", "")), 124, true);
      }, job.timeoutMs);
    }

    // Batch terminal bytes into one message a frame: one postMessage a byte would swamp the bridge.
    const flush = setInterval(() => {
      if (ttyBuffer) {
        const data = ttyBuffer;
        ttyBuffer = "";
        sink({ type: "tty", data });
      }
    }, 16);

    setPhase("loading");

    return {
      get phase() { return phase; },
      get agentShellUp() { return agentShellUp; },
      sendTTY(binary) {
        if (emulator && ready) emulator.serial_send_bytes(0, bytes(binary));
      },
      exec(id, command, timeoutMs) {
        queue.push({ id: String(id), command: String(command), timeoutMs: timeoutMs || 30000 });
        pump();
      },
      resize(columns, rows) {
        // The console is a serial line: no window size reaches the guest by itself. Set it from the
        // hidden shell, so nothing is typed into the person's terminal (stty signals SIGWINCH).
        const c = Math.max(20, columns | 0), r = Math.max(5, rows | 0);
        queue.push({ id: "_resize-" + (++resizes), command: "stty -F /dev/ttyS0 rows " + r + " cols " + c, timeoutMs: 5000 });
        pump();
      },
      interruptAgent() {
        // Stop: the running command's time is up now (its output so far comes back, status 130).
        if (current) {
          const job = current;
          clearTimeout(job.timer);
          emulator.serial_send_bytes(1, bytes("\u0003"));
          const partial = agentOut;
          agentOut = "";
          finish(job, decode(partial.replace(START + job.id + "\n", "")), 130, true);
          }
      },
      destroy() {
        clearInterval(flush);
        clearTimeout(bootTimer);
        if (emulator) emulator.destroy();
        emulator = null;
      },
    };
  }

  root.createLinuxHost = createLinuxHost;
  if (typeof module === "object" && module.exports) module.exports = { createLinuxHost };
})(typeof window !== "undefined" ? window : globalThis);
