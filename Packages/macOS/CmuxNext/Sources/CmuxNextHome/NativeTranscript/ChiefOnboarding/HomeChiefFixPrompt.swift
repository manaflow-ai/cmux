import CmuxNextHomeModel
public import Foundation

/// The prompt a setup failure's "Copy Fix Prompt" button copies (``HomeChiefSetupFailure``): one self-contained
/// message the person pastes into the coding agent they already use on this Mac. It states the goal, the exact error
/// and the detected facts, the commands to check in order, the fix, what success looks like and how to verify it
/// (user 2026-12-08: "we need amazing error messages so user can just copy and paste a prompt into their local
/// claude code, if some connection cannot be made").
///
/// English in every language: it is read by a coding agent, and its commands and the daemon's words are English.
/// It holds no secret (the health rows carry none) and tells the agent to print none.
public enum HomeChiefFixPrompt {
    /// What the prompt knows of one agent's command line.
    struct Tool {
        var name: String
        var program: String
        var install: String
        var login: String
        var update: String
        /// A one-line turn that proves the agent answers, with the answer to expect; nil when the agent has none
        /// that is safe to run unattended.
        var smoke: (command: String, expect: String)?
    }

    static func tool(_ harness: String) -> Tool {
        switch harness {
        case ChiefBackend.codex.id:
            Tool(name: "Codex", program: "codex", install: "npm install -g @openai/codex", login: "codex login",
                 update: "npm install -g @openai/codex@latest", smoke: ("codex exec \"Reply with the single word OK\"", "OK"))
        case HomeChiefOnboardingEngine.antigravity:
            Tool(name: "Antigravity", program: "agy",
                 install: "install the Antigravity CLI (`agy`) with its official installer, then open a new shell",
                 login: "agy acp --login", update: "agy update", smoke: nil)
        default:
            Tool(name: "Claude Code", program: "claude", install: "npm install -g @anthropic-ai/claude-code", login: "claude auth login",
                 update: "claude update", smoke: ("claude -p \"Reply with the single word OK\"", "OK"))
        }
    }

    /// The agent's name in a prompt (English).
    public static func name(_ harness: String) -> String { tool(harness).name }
    /// The program the agent runs as.
    public static func program(_ harness: String) -> String { tool(harness).program }
    /// A failure class in a few words, for a line about another agent ("Codex: not installed").
    public static func state(_ kind: HomeChiefSetupFailure.Kind) -> String {
        switch kind {
        case .notFound: "not installed"
        case .signedOut: "installed, not signed in"
        case .expired: "sign-in expired"
        case .providerUnreachable: "could not reach its provider"
        case .versionCheckFailed: "version check failed"
        case .tooOld: "too old for cmux"
        case .modelsUnavailable: "returned no models"
        case .usageLimit: "usage limit reached"
        case .rateLimited: "rate limited"
        case .startTimedOut: "did not start in time"
        case .daemonUnreachable, .checkTimedOut, .checkFailed: "not checked"
        }
    }

    /// The prompt for `failure`.
    /// - Parameters:
    ///   - failure: What the check found.
    ///   - system: This Mac ("macOS 27.0 (arm64)").
    ///   - timeZone: The zone the check's time is written in.
    public static func prompt(for failure: HomeChiefSetupFailure, system: String, timeZone: TimeZone = .current) -> String {
        guard let harness = failure.harness else { return checkPrompt(failure, system: system, timeZone: timeZone) }
        var tool = tool(harness)
        if let program = failure.program, !program.isEmpty { tool.program = program }
        if let login = failure.login, !login.isEmpty { tool.login = login }
        if let update = failure.update, !update.isEmpty { tool.update = update }
        let program = tool.program
        var lines = ["Make \(tool.name) work with cmux Chief on this Mac.", ""]
        lines.append("cmux (a Mac app that runs coding agents) checked \(tool.name) at startup and found a problem. Fix it, then verify.")
        lines += ["", "What cmux found:"]
        lines.append("- Problem: \(problem(failure.kind, tool))")
        lines.append("- Program: `\(program)`" + (failure.version.map { ", version \($0)" } ?? ", version unknown")
            + (failure.latest.map { " (newest known: \($0))" } ?? ""))
        lines.append("- Path: \(failure.path ?? "not found on the PATH cmux searches")")
        if let detail = failure.detail, !detail.isEmpty { lines.append("- cmux's check said: \(quoted(detail))") }
        lines.append("- System: \(system)")
        if let checkedAt = failure.checkedAt { lines.append("- Checked: \(HomeChiefSetupFailure.time(checkedAt, timeZone: timeZone))") }
        for other in failure.others { lines.append("- Also on this Mac: \(other)") }

        lines += ["", "Check, in this order, and stop at the first step that fails:"]
        var steps = ["`command -v \(program)`; expect one absolute path. No output means `\(program)` is not on the PATH."]
        steps.append("`\(program) --version`; expect a version number within a few seconds, exit code 0.")
        var fix: [String]
        var success = "`\(program) --version` prints a version and \(tool.name) answers a request."
        switch failure.kind {
        case .notFound:
            fix = ["Install it: \(code(tool.install)).",
                   "If it is installed in a folder that is not on the PATH of a GUI app (for example a version manager's shim folder), add that folder to the PATH in `~/.zprofile`, or link the program into `/usr/local/bin` or `~/.local/bin`."]
        case .signedOut, .expired:
            steps.append("Find out whether a sign-in exists and is still valid (the program's own status output; do not open or print credential files).")
            fix = ["Sign in: run `\(tool.login)`. This opens a browser, so ask me to finish the sign-in there, then go on."]
            success = "\(tool.name) is signed in and answers a request."
        case .providerUnreachable:
            steps.append("`env | grep -i -E '^(https?|all|no)_proxy='`; list the proxy settings (print the variable names and hosts only, never a password in a proxy URL).")
            steps.append("`scutil --proxies`; see whether macOS sets a proxy or a PAC file.")
            steps.append("`curl -sS -o /dev/null -w '%{http_code}\\n' --max-time 10 https://www.apple.com`; expect `200`. Anything else means this Mac has no working route to the internet.")
            fix = ["If the Mac is offline, say so and stop: I must fix the network.",
                   "If a proxy or a TLS-inspecting firewall is in the way, tell me which setting blocks \(tool.name), and what to set (`HTTPS_PROXY`, `NO_PROXY`, or the proxy's certificate in `NODE_EXTRA_CA_CERTS`) so that it reaches its provider. Do not turn off certificate checks."]
            success = "\(tool.name) reaches its provider and answers a request."
        case .versionCheckFailed:
            steps.append("`file \"$(command -v \(program))\"` and `ls -l \"$(command -v \(program))\"`; see whether it is a broken link, a script whose interpreter is missing (for example `node` not on the PATH), or a binary for another CPU.")
            fix = ["Repair what the check shows: reinstall with \(code(tool.install)), or put the missing interpreter on the PATH."]
        case .tooOld:
            fix = ["Update it: run `\(tool.update)`.",
                   "If two copies are installed, make the newest one the first `\(program)` on the PATH (`which -a \(program)` lists them)."]
            success = "`\(program) --version` prints a version cmux accepts (see the check's own words above)."
        case .modelsUnavailable:
            steps.append("Start \(tool.name) once by hand and see whether it lists or runs a model; read the error it prints.")
            fix = ["Fix what that error names: a sign-in that lacks a plan or a model, an organization policy, or a broken configuration file of \(tool.name)."]
            success = "\(tool.name) lists at least one model."
        case .usageLimit:
            steps.append("Find out which account or plan \(tool.name) uses now and when its limit resets (the program's own status or usage output).")
            fix = ["Tell me the reset time and my options: wait, switch \(tool.name) to another signed-in account or plan with `\(tool.login)`, or use another agent in cmux meanwhile. Do not create accounts or buy anything."]
            success = "\(tool.name) answers a request without a usage-limit error."
        case .rateLimited:
            fix = ["A rate limit clears by itself. Wait one minute and run the verify step. If it still fails, find what else on this Mac sends requests with the same account (other terminals, scripts, CI) and tell me."]
            success = "\(tool.name) answers a request without a rate-limit error."
        case .startTimedOut:
            steps.append("`time \(program) --version`; see how long a start takes.")
            steps.append("Look for what makes the start slow or makes it wait for input: a first-run prompt, an update in progress, a login prompt, a slow shell profile, a slow or blocked network.")
            fix = ["Remove the cause, so that \(tool.name) starts without a prompt in a few seconds."]
            success = "\(tool.name) starts and answers within a few seconds, with no prompt."
        case .daemonUnreachable, .checkTimedOut, .checkFailed:
            fix = []
        }
        for (index, step) in steps.enumerated() { lines.append("\(index + 1). \(step)") }
        lines += ["", "Fix:"] + fix.map { "- \($0)" }
        lines += ["", "Rules: change only what this needs. Do not print, paste or log any token, API key, password or the content of a credential file. Do not turn off security checks. Ask me before anything that needs my browser, my password or a payment."]
        lines += ["", "Success looks like: \(success)", "", "Verify:"]
        lines.append("- Run `\(program) --version`; expect a version number and exit code 0.")
        if let smoke = tool.smoke {
            lines.append("- Run `\(smoke.command)`; expect `\(smoke.expect)`.")
        }
        lines.append("- Then tell me to click Retry on the card in cmux's Chief chat; expect the card to go away and Chief to name the model it runs on.")
        return lines.joined(separator: "\n")
    }

    /// The prompt when the check itself could not run: cmux's own background service is the thing to look at.
    static func checkPrompt(_ failure: HomeChiefSetupFailure, system: String, timeZone: TimeZone) -> String {
        var lines = ["Make cmux Chief's startup check work on this Mac.", ""]
        lines.append("cmux (a Mac app that runs coding agents) asks its own background service which coding agents are installed and signed in. That call failed, so Chief cannot tell what it can run on.")
        lines += ["", "What cmux found:"]
        lines.append("- Problem: \(problem(failure.kind, nil))")
        if let detail = failure.detail, !detail.isEmpty { lines.append("- The call's error: \(quoted(detail))") }
        lines.append("- System: \(system)")
        if let checkedAt = failure.checkedAt { lines.append("- Checked: \(HomeChiefSetupFailure.time(checkedAt, timeZone: timeZone))") }
        lines += ["", "Check, in this order:"]
        lines.append("1. `cmux --json identify`; expect a JSON object that names a session. An error here means the `cmux` command cannot reach the app's background service either.")
        lines.append("2. `pgrep -lf cmux`; expect the cmux app and its helper processes. Tell me if the helper is missing or if there are processes of two different cmux versions.")
        lines.append("3. `df -h ~`; expect free space on the disk. A full disk stops the service.")
        lines += ["", "Fix:"]
        lines.append("- Do not kill or restart any cmux process yourself: I have work open in it. Tell me what you found and what I should do (for example: quit and reopen cmux, free disk space, or update cmux).")
        lines += ["", "Rules: read only. Do not print any token, API key or credential."]
        lines += ["", "Success looks like: `cmux --json identify` answers at once.", "", "Verify:"]
        lines.append("- Run `cmux --json identify`; expect a JSON object with a session id.")
        lines.append("- Then tell me to click Retry on the card in cmux's Chief chat; expect the card to go away and Chief to name the model it runs on.")
        return lines.joined(separator: "\n")
    }

    static func problem(_ kind: HomeChiefSetupFailure.Kind, _ tool: Tool?) -> String {
        let name = tool?.name ?? "The agent"
        return switch kind {
        case .notFound: "\(name) is not installed, or `\(tool?.program ?? "its program")` is not on the PATH that cmux searches."
        case .signedOut: "\(name) is installed but not signed in."
        case .expired: "\(name)'s sign-in expired."
        case .providerUnreachable: "\(name) could not reach its provider: this Mac is offline, or a proxy or firewall blocks the connection."
        case .versionCheckFailed: "`\(tool?.program ?? "the program") --version` failed, printed no version, or did not finish."
        case .tooOld: "\(name) is too old for cmux."
        case .modelsUnavailable: "\(name) started but returned no models."
        case .usageLimit: "\(name)'s account reached its usage limit."
        case .rateLimited: "\(name)'s provider is rate limiting it."
        case .startTimedOut: "\(name) did not start a session within the time cmux waits."
        case .daemonUnreachable: "cmux's background service did not answer (its socket refused the connection or is gone)."
        case .checkTimedOut: "cmux's background service took longer than the check waits."
        case .checkFailed: "cmux's background service answered the check with an error."
        }
    }

    /// The daemon's words on one line, cut to a readable length, in quotes.
    static func quoted(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return "\"" + (line.count > 600 ? String(line.prefix(600)) + "…" : line) + "\""
    }

    /// A shell command in backticks; a sentence (an install that is no one command) as it is.
    static func code(_ text: String) -> String { text.contains("`") || text.contains(", ") ? text : "`\(text)`" }
}
