import CmuxSettings
import CmuxSurfaceCatalogModel
import CryptoKit
import Darwin
import Foundation

/// Cloud file transfer. Push streams through OpenSSH/SFTP over the app's
/// userspace WireGuard tunnel. Pull retains the existing exec transport.
extension CMUXCLI {
    /// Raw bytes per exec round trip. Base64 expands this ~4/3, staying well
    /// under control-plane request/response body limits.
    static let vmTransferChunkBytes = 512 * 1024
    /// Bound local staging and transfer time for one operation.
    static let vmTransferMaxBytes = 256 * 1024 * 1024
    /// Bound on the uncompressed tar stream of one directory pull. The
    /// transfer cap above bounds only the gzip bytes, and gzip reaches ~1000:1,
    /// so a machine could otherwise expand 256 MiB into hundreds of GiB here.
    static let vmPullMaxExpandedBytes: Int64 = 8 * 1024 * 1024 * 1024
    static let vmTransferExecTimeoutMs = 100_000
    static let vmTransferExecResponseTimeout: TimeInterval = 120
    static let vmPushWatchSettleTimeoutSeconds: TimeInterval = 10
    /// What `vm push` sends without `--allow-large` (the files under the path, after excludes).
    static let vmPushLargeInputBytes = 500 * 1000 * 1000
    /// Directory entries skipped by default on `vm push` of a directory. Every
    /// entry here is cheap to recreate on the machine (installs, build output)
    /// or meaningless there (VCS internals, OS litter); `--no-default-excludes`
    /// sends everything.
    static let vmPushDefaultExcludes = [
        ".git",
        "node_modules",
        ".venv",
        "__pycache__",
        ".DS_Store",
    ]

    static var vmPushUsage: String {
        """
        Usage: cmux vm push <id> <local-path> [remote-path] [--exclude <pattern>]... [--no-default-excludes] [--allow-large]
               cmux vm push <id> <local-path> [remote-path] --watch [--interval <seconds>] [--exclude <pattern>]... [--no-default-excludes] [--allow-large]
               cmux vm push --secret <id> <local-file> [remote-path] [--mode <octal>]

        Copy a local file or directory onto a cloud machine over its private
        WireGuard connection with SSH/SCP. Directories travel as tarballs; by default \(vmPushDefaultExcludes.joined(separator: ", "))
        are skipped. The remote path defaults to the local basename in the exec
        working directory (the machine user's home).

        Before packing, the push adds up what it would send (after excludes) and
        refuses more than \(formatByteCount(vmPushLargeInputBytes)) unless --allow-large. For a repo with a pushed
        branch, cloning on the machine copies nothing from this Mac:
        `cmux vm exec <id> -- git clone --depth 1 --branch <branch> <url> work/<name>`.
        Ctrl-C or a stop removes the local archive.

        --watch keeps syncing: after the first push it pushes again whenever a file
        under <local-path> changes (polled every --interval seconds, default 1;
        the same excludes apply), printing one line per sync, until Ctrl-C.

        --secret is for a file that must never transit the control plane (a token
        file, a deploy key, an .npmrc). It travels over the machine's cmux-tui link
        into the in-VM `cmux file receive`, which turns terminal echo off before it
        reads, writes the file with --mode (default 600), and moves it into place
        atomically — the same path `cmux vm env set` uses. One file up to 256 KiB;
        not combinable with --watch or --exclude.

        Examples:
          cmux vm push brave-otter ./script.sh
          cmux vm push brave-otter ./myrepo work/myrepo
          cmux vm push brave-otter ./site --exclude dist
          cmux vm push brave-otter . work/app --watch
          cmux vm push --secret brave-otter ~/.npmrc .npmrc
          cmux vm push --secret brave-otter ./deploy_key .ssh/deploy_key --mode 600
        """
    }

    static var vmPullUsage: String {
        """
        Usage: cmux vm pull <id> <remote-path> [local-path]

        Copy a file or directory from a cloud machine to the local disk over the
        exec channel. The local path defaults to the remote basename in the
        current directory.

        Examples:
          cmux vm pull brave-otter work/report.pdf
          cmux vm pull brave-otter /var/log/app ./app-logs
        """
    }

    static var vmWaitUsage: String {
        """
        Usage: cmux vm wait <id> [--timeout <seconds>] [--wake]

        Block until the machine reports a ready status (running, ready, standby,
        or paused). --wake additionally runs a trivial exec so a sleeping machine
        is awake when the command returns. Exits non-zero on timeout or when the
        machine reaches a failed state. Default timeout: 180 seconds.
        """
    }

    // MARK: - push

    /// `DisableFileTransfer` (MDM). The CLI performs the transfer itself, so
    /// it resolves the forced preference directly rather than trusting a flag
    /// from its own process. Same resolver, same release-domain fallback the
    /// app uses.
    static func throwIfFileTransferIsManagedOff() throws {
        guard ManagedDevicePolicy().isEnforced(.disableFileTransfer) else { return }
        throw CLIError(message: String(
            localized: "managedPolicy.fileTransfer.disabled",
            defaultValue: "File transfer is disabled by your organization."
        ))
    }

    /// `resolvesMachineReference` is set by the `cmux vm push` entry point, where the
    /// machine may be a label from `vm ls`; internal callers already hold an id.
    func runVMPushCommand(
        rest: [String],
        client: SocketClient,
        jsonOutput: Bool,
        quiet: Bool = false,
        resolvesMachineReference: Bool = false
    ) throws {
        if rest.contains("--help") || rest.contains("-h") {
            print(Self.vmPushUsage)
            return
        }
        // Help stays readable under the policy; only the transfer is refused.
        try Self.throwIfFileTransferIsManagedOff()
        var positional: [String] = []
        var extraExcludes: [String] = []
        var useDefaultExcludes = true
        var secret = false
        var modeOption: String?
        var watch = false
        var intervalOption: String?
        var allowLarge = false
        var index = 0
        while index < rest.count {
            let arg = rest[index]
            switch arg {
            case "--allow-large":
                allowLarge = true
                index += 1
            case "--exclude":
                guard index + 1 < rest.count else {
                    throw CLIError(message: "--exclude requires a pattern\n\n\(Self.vmPushUsage)")
                }
                extraExcludes.append(rest[index + 1])
                index += 2
            case "--no-default-excludes":
                useDefaultExcludes = false
                index += 1
            case "--secret":
                secret = true
                index += 1
            case "--mode":
                guard index + 1 < rest.count else {
                    throw CLIError(message: "--mode requires an octal file mode such as 600\n\n\(Self.vmPushUsage)")
                }
                modeOption = rest[index + 1]
                index += 2
            case "--watch":
                watch = true
                index += 1
            case "--interval":
                guard index + 1 < rest.count else {
                    throw CLIError(message: "--interval requires a number of seconds\n\n\(Self.vmPushUsage)")
                }
                intervalOption = rest[index + 1]
                index += 2
            default:
                guard !arg.hasPrefix("--") else {
                    throw CLIError(message: "Unknown option \(arg)\n\n\(Self.vmPushUsage)")
                }
                positional.append(arg)
                index += 1
            }
        }
        guard positional.count >= 2, positional.count <= 3 else {
            throw CLIError(message: Self.vmPushUsage)
        }
        let localPath = (positional[1] as NSString).expandingTildeInPath
        let localURL = URL(fileURLWithPath: localPath)

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDirectory) else {
            throw CLIError(message: "No such local path: \(localPath)")
        }
        let remotePath = positional.count == 3 ? positional[2] : localURL.lastPathComponent
        let vmReference = positional[0]

        if secret {
            guard !watch, extraExcludes.isEmpty, useDefaultExcludes else {
                throw CLIError(message: "vm push --secret delivers one file once; it does not combine with --watch, --exclude, or --no-default-excludes\n\n\(Self.vmPushUsage)")
            }
            try pushSecretFile(
                vmReference: vmReference,
                resolvesMachineReference: resolvesMachineReference,
                localURL: localURL,
                localPath: localPath,
                isDirectory: isDirectory.boolValue,
                remotePath: remotePath,
                mode: modeOption ?? Self.vmSecretPushDefaultMode,
                client: client,
                jsonOutput: jsonOutput
            )
            return
        }
        guard modeOption == nil else {
            throw CLIError(message: "--mode belongs to --secret (SCP pushes keep the source file modes)\n\n\(Self.vmPushUsage)")
        }
        var intervalSeconds = Self.vmPushWatchDefaultIntervalSeconds
        if let intervalOption {
            guard watch else {
                throw CLIError(message: "--interval belongs to --watch\n\n\(Self.vmPushUsage)")
            }
            guard let parsed = Double(intervalOption), parsed >= 0.2, parsed <= 60 else {
                throw CLIError(message: "--interval must be between 0.2 and 60 seconds (got '\(intervalOption)')\n\n\(Self.vmPushUsage)")
            }
            intervalSeconds = parsed
        }
        let excludes = isDirectory.boolValue ? (useDefaultExcludes ? Self.vmPushDefaultExcludes : []) + extraExcludes : []
        // Size first: a 17 GB checkout must not start a multi-GB archive in the temp folder.
        if !allowLarge {
            let measured = Self.vmPushInputBytes(root: localURL, isDirectory: isDirectory.boolValue, excludes: excludes,
                                                 stoppingAbove: Self.vmPushLargeInputBytes)
            try Self.vmPushCheckInputSize(measured, localPath: localPath, vmID: vmReference)
        }
        let initialWatchSignature = watch
            ? Self.vmPushTreeSignature(root: localURL, isDirectory: isDirectory.boolValue, excludes: excludes)
            : nil
        // Resolve after local validation so a refused push never reaches the socket.
        let vmID = try resolvesMachineReference ? resolveVMReference(vmReference, client: client) : vmReference

        let outcome = try performVMPush(
            vmID: vmID,
            localURL: localURL,
            localPath: localPath,
            isDirectory: isDirectory.boolValue,
            remotePath: remotePath,
            excludes: excludes,
            client: client
        )
        if jsonOutput && !watch {
            print(jsonString(outcome.jsonPayload))
            return
        }
        if jsonOutput {
            var payload = outcome.jsonPayload
            payload["event"] = "synced"
            payload["files"] = Self.vmPushTreeSignature(
                root: localURL,
                isDirectory: isDirectory.boolValue,
                excludes: excludes
            ).count
            payload["sync"] = 0
            print(jsonString(payload, prettyPrinted: false))
            fflush(stdout)
        }
        // `vm run` embeds pushes: stdout stays reserved for the command's own
        // output, so the transfer summary goes to stderr instead.
        for line in outcome.summaryLines() {
            if jsonOutput {
                continue
            } else if quiet {
                cliWriteStderr(line + "\n")
            } else {
                print(line)
            }
        }
        guard watch else { return }
        try watchAndPush(
            vmID: vmID,
            localURL: localURL,
            localPath: localPath,
            isDirectory: isDirectory.boolValue,
            remotePath: remotePath,
            excludes: excludes,
            intervalSeconds: intervalSeconds,
            client: client,
            jsonOutput: jsonOutput,
            initialSignature: initialWatchSignature
        )
    }

    /// What one push did, for the human summary or the JSON payload.
    struct VMPushOutcome {
        let vmID: String
        let localPath: String
        let remotePath: String
        let isDirectory: Bool
        let bytes: Int
        let sha256: String
        let seconds: Int
        let appliedExcludes: [String]

        var jsonPayload: [String: Any] {
            var payload: [String: Any] = [
                "ok": true,
                "direction": "push",
                "vm": vmID,
                "local": localPath,
                "remote": remotePath,
                "kind": isDirectory ? "directory" : "file",
                "bytes": bytes,
                "sha256": sha256,
                "seconds": seconds,
            ]
            if !appliedExcludes.isEmpty {
                payload["excluded"] = appliedExcludes
            }
            return payload
        }

        func summaryLines() -> [String] {
            let template = CMUXDiffViewerLocalization.string(
                "cli.vm.push.summary",
                defaultValue: "Pushed %1$@ to %2$@:%3$@ (%4$@)"
            )
            var lines = [String(format: template, localPath, vmID, remotePath, CMUXCLI.formatByteCount(bytes))]
            if !appliedExcludes.isEmpty {
                let excludedTemplate = CMUXDiffViewerLocalization.string(
                    "cli.vm.push.excludedNote",
                    defaultValue: "Skipped: %1$@ (pass --no-default-excludes to send everything)"
                )
                lines.append(String(format: excludedTemplate, appliedExcludes.joined(separator: ", ")))
            }
            return lines
        }
    }

    /// One push over the private WireGuard connection with SSH/SCP: pack (directories), upload raw bytes,
    /// verify the digest, extract. Shared by the one-shot command, `--watch`, and the
    /// `vm run` / `vm agent` `--sync` paths.
    func performVMPush(
        vmID: String,
        localURL: URL,
        localPath: String,
        isDirectory: Bool,
        remotePath: String,
        excludes: [String],
        client: SocketClient
    ) throws -> VMPushOutcome {
        var phase = "snapshot"
        do {
            return try performVMPushTransfer(vmID: vmID, localURL: localURL, localPath: localPath, isDirectory: isDirectory,
                                            remotePath: remotePath, excludes: excludes, client: client, phase: &phase)
        } catch {
            // Structured API errors are already recorded by the app. Transport
            // and local subprocess failures need their own authenticated report.
            if (error as? CLIError)?.isStructuredProtocolResponse != true {
                reportVMPushFailure(error, phase: phase, client: client)
            }
            throw error
        }
    }

    private func performVMPushTransfer(
        vmID: String, localURL: URL, localPath: String, isDirectory: Bool,
        remotePath: String, excludes: [String], client: SocketClient, phase: inout String
    ) throws -> VMPushOutcome {
        let destination = remotePath.hasPrefix("/") ? remotePath : "./" + remotePath
        guard !destination.utf8.contains(0), !destination.contains("\n"), !destination.contains("\r") else {
            throw CLIError(message: "Cloud file destination contains an unsupported control character.")
        }
        let started = Date()
        let transferDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-scp-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: transferDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: transferDirectory) }
        let localFile = transferDirectory.appendingPathComponent("payload")
        // Ctrl-C, a stop (SIGTERM) or a hang-up mid-transfer removes the archive and this folder too.
        let signalCleanup = VMPushSignalCleanup.install(directory: transferDirectory,
                                                        files: ["payload", "identity", "identity.pub", "known_hosts"])
        defer { signalCleanup.uninstall() }
        if isDirectory {
            try makeLocalTarball(of: localURL, excludes: excludes, into: localFile)
        } else {
            let source = localURL.resolvingSymlinksInPath()
            let sourceAttributes = try FileManager.default.attributesOfItem(atPath: source.path)
            guard (sourceAttributes[.size] as? NSNumber)?.intValue ?? 0 <= Self.vmTransferMaxBytes else {
                throw CLIError(message: "\(localPath) exceeds the vm push limit of \(Self.formatByteCount(Self.vmTransferMaxBytes)).")
            }
            try FileManager.default.copyItem(at: source, to: localFile)
            try FileManager.default.setAttributes(
                [.posixPermissions: (sourceAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644],
                ofItemAtPath: localFile.path
            )
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: localFile.path)
        let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard byteCount <= Self.vmTransferMaxBytes else {
            throw CLIError(message: "\(localPath) exceeds the vm push limit of \(Self.formatByteCount(Self.vmTransferMaxBytes)).")
        }
        let input = try FileHandle(forReadingFrom: localFile)
        defer { try? input.close() }
        var hasher = SHA256()
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty { hasher.update(data: chunk) }
        let localDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let identity = transferDirectory.appendingPathComponent("identity")
        let generated = CLIProcessRunner.runProcess(executablePath: "/usr/bin/ssh-keygen", arguments: ["-q", "-t", "ed25519", "-N", "", "-C", "cmux-scp", "-f", identity.path], stdinText: "", timeout: 15)
        guard generated.status == 0 else { throw CLIError(message: "Cloud file transfer could not create its SSH key.") }
        let publicKey = try String(contentsOf: identity.appendingPathExtension("pub"), encoding: .utf8)
        phase = "request"
        var endpoint = try vmSCPTransferEndpoint(vmID: vmID, publicKey: publicKey, client: client)
        func refreshGrantIfNeeded() throws {
            guard endpoint.expiresAtUnix - Date().timeIntervalSince1970 < 60 else { return }
            let renewed = try vmSCPTransferEndpoint(vmID: vmID, publicKey: publicKey, client: client)
            guard renewed.hostPublicKey == endpoint.hostPublicKey,
                  renewed.username == endpoint.username else {
                throw CLIError(message: "Cloud file transfer stopped because the SSH host identity changed.")
            }
            endpoint = renewed
        }
        try ("cmux-scp " + endpoint.hostPublicKey + "\n").write(to: transferDirectory.appendingPathComponent("known_hosts"), atomically: true, encoding: .utf8)
        let parent = (destination as NSString).deletingLastPathComponent
        let template = (parent.isEmpty ? "." : parent) + "/.cmux-push.XXXXXXXXXX"
        let prepare = "umask 077; mkdir -p -- \(shellQuote(parent.isEmpty ? "." : parent)) && mktemp -d -- \(shellQuote(template))"
        phase = "connect"
        let remoteDirectory = try runSCPProcess(
            "/usr/bin/ssh", arguments: ["-p", String(endpoint.port), "--", endpoint.destination, prepare],
            endpoint: endpoint, directory: transferDirectory
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard remoteDirectory.hasPrefix(String(template.dropLast(10))),
              remoteDirectory.count == template.count,
              remoteDirectory.suffix(10).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw CLIError(message: "Cloud file transfer could not create a staging directory.")
        }
        let cleanup = "rm -rf -- \(shellQuote(remoteDirectory))"
        defer {
            do {
                try refreshGrantIfNeeded()
                _ = try runSCPProcess("/usr/bin/ssh", arguments: ["-p", String(endpoint.port), "--", endpoint.destination, cleanup], endpoint: endpoint, directory: transferDirectory)
            } catch {
                cliWriteStderr("Cloud transfer staging cleanup failed.\n")
                reportVMPushFailure(error, phase: "cleanup", client: client)
            }
        }
        phase = "file"
        let remoteStaging = remoteDirectory + "/payload"
        _ = try runSCPProcess(
            "/usr/bin/scp", arguments: ["-q", "-P", String(endpoint.port), "--", localFile.path, endpoint.destination + ":" + remoteStaging],
            endpoint: endpoint, directory: transferDirectory
        )
        // An established SFTP session can outlive its grant. Refresh before
        // opening the next SSH connection, without replaying the uploaded data.
        phase = "request"
        try refreshGrantIfNeeded()
        phase = "process"
        let verify = "set -eu; actual=$(sha256sum < \(shellQuote(remoteStaging))); test \"${actual%% *}\" = \(shellQuote(localDigest)); "
        let finalize: String
        if isDirectory {
            // Directory push merges into an existing tree, as before. It does
            // not claim to atomically replace a directory being used by a shell.
            finalize = "mkdir -p -- \(shellQuote(destination)); tar --no-same-owner -xzf \(shellQuote(remoteStaging)) -C \(shellQuote(destination))"
        } else {
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            finalize = "chmod \(String(mode & 0o777, radix: 8)) \(shellQuote(remoteStaging)); mv -fT -- \(shellQuote(remoteStaging)) \(shellQuote(destination))"
        }
        _ = try runSCPProcess("/usr/bin/ssh", arguments: ["-p", String(endpoint.port), "--", endpoint.destination, verify + finalize], endpoint: endpoint, directory: transferDirectory)

        return VMPushOutcome(
            vmID: vmID,
            localPath: localPath,
            remotePath: remotePath,
            isDirectory: isDirectory,
            bytes: byteCount,
            sha256: localDigest,
            seconds: Int(Date().timeIntervalSince(started).rounded()),
            appliedExcludes: excludes
        )
    }

    // MARK: - push --secret (over the link, never the exec channel)

    /// Same ceiling as `cmux vm env set`: the receiver reads a PTY, a control channel.
    static let vmSecretPushMaxBytes = 256 * 1024
    static let vmSecretPushDefaultMode = "600"

    /// One file over the machine's link into `cmux file receive` (socket `vm.file_put`),
    /// so the bytes never appear in a command line, on the control plane, or on a
    /// terminal's screen. The app runs the receiver protocol (`CloudFileDelivery`);
    /// the CLI only reads the file and reports what landed.
    private func pushSecretFile(
        vmReference: String,
        resolvesMachineReference: Bool,
        localURL: URL,
        localPath: String,
        isDirectory: Bool,
        remotePath: String,
        mode: String,
        client: SocketClient,
        jsonOutput: Bool
    ) throws {
        guard !isDirectory else {
            throw CLIError(message: "vm push --secret delivers one file; \(localPath) is a directory. Pack it first (tar czf), or push it without --secret if it holds nothing secret.")
        }
        guard mode.range(of: "^[0-7]{3,4}\\z", options: .regularExpression) != nil else {
            throw CLIError(message: "--mode must be three or four octal digits such as 600 or 0644 (got '\(mode)')")
        }
        let data = try Data(contentsOf: localURL)
        guard !data.isEmpty else {
            throw CLIError(message: "\(localPath) is empty; nothing to deliver")
        }
        guard data.count <= Self.vmSecretPushMaxBytes else {
            throw CLIError(message: """
                \(localPath) is \(Self.formatByteCount(data.count)); --secret delivers up to \
                \(Self.formatByteCount(Self.vmSecretPushMaxBytes)) over the link. Larger files that hold \
                nothing secret go through `cmux vm push` without --secret.
                """)
        }
        let vmID = try resolvesMachineReference ? resolveVMReference(vmReference, client: client) : vmReference
        let started = Date()
        let response = try client.sendV2(
            method: "vm.file_put",
            params: [
                "id": vmID,
                "path": remotePath,
                "mode": mode,
                "data_base64": data.base64EncodedString(),
            ],
            responseTimeout: 260
        )
        let bytes = (response["bytes"] as? Int) ?? data.count
        let landedPath = (response["path"] as? String) ?? remotePath
        let landedMode = (response["mode"] as? String) ?? mode
        if jsonOutput {
            print(jsonString([
                "ok": true,
                "direction": "push",
                "vm": vmID,
                "local": localPath,
                "remote": landedPath,
                "kind": "file",
                "bytes": bytes,
                "mode": landedMode,
                "transport": "link",
                "seconds": Int(Date().timeIntervalSince(started).rounded()),
            ]))
            return
        }
        print(String(
            format: String(localized: "cli.vm.push.secretDelivered", defaultValue: "OK %1$@ (%2$ld bytes, mode %3$@) delivered over the link"),
            landedPath, bytes, landedMode
        ))
    }

    // MARK: - push --watch

    static let vmPushWatchDefaultIntervalSeconds = 1.0
    /// A tree in the middle of a save (an editor writing several files, a `git checkout`)
    /// must settle before it is packed, or the machine gets a half-written state.
    static let vmPushWatchSettleSeconds = 0.3

    /// What `--watch` compares between polls: every regular file under the root that the
    /// excludes let through, with the two cheap facts that change when a file does.
    struct VMPushTreeEntry: Equatable {
        let modified: TimeInterval
        let size: Int
        let permissions: Int
    }

    /// True when tar's `--exclude <pattern>` would skip a path with this component: the
    /// literal name or a shell glob (`*.log`) matched against each path component.
    static func vmPushIsExcluded(_ relativePath: String, excludes: [String]) -> Bool {
        guard !excludes.isEmpty else { return false }
        for component in relativePath.split(separator: "/") {
            let name = String(component)
            for pattern in excludes where name == pattern || fnmatch(pattern, name, 0) == 0 {
                return true
            }
        }
        return false
    }

    /// A single file's signature is itself; a directory's is every file beneath it.
    static func vmPushTreeSignature(root: URL, isDirectory: Bool, excludes: [String]) -> [String: VMPushTreeEntry] {
        func entry(_ url: URL) -> VMPushTreeEntry? {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return nil }
            return VMPushTreeEntry(
                modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0,
                size: values.fileSize ?? 0,
                permissions: ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? 0
            )
        }
        guard isDirectory else {
            return entry(root).map { [root.lastPathComponent: $0] } ?? [:]
        }
        var signature: [String: VMPushTreeEntry] = [:]
        let rootPath = root.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isDirectoryKey],
            options: []
        ) else { return signature }
        while let next = enumerator.nextObject() as? URL {
            let fullPath = next.standardizedFileURL.path
            var relative = fullPath.hasPrefix(rootPath) ? String(fullPath.dropFirst(rootPath.count)) : next.lastPathComponent
            if relative.hasPrefix("/") { relative.removeFirst() }
            if Self.vmPushIsExcluded(relative, excludes: excludes) {
                if (try? next.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            if let fileEntry = entry(next) {
                signature[relative] = fileEntry
            }
        }
        return signature
    }

    /// Polls the local tree and pushes again whenever it changes, until Ctrl-C (exit 0).
    /// `CMUX_VM_PUSH_WATCH_ROUNDS=<n>` (tests) ends the watch after n syncs.
    private func watchAndPush(
        vmID: String,
        localURL: URL,
        localPath: String,
        isDirectory: Bool,
        remotePath: String,
        excludes: [String],
        intervalSeconds: Double,
        client: SocketClient,
        jsonOutput: Bool,
        initialSignature: [String: VMPushTreeEntry]?
    ) throws {
        // Ctrl-C ends the watch, not the CLI's shell: exit 0 straight from the handler
        // (`_exit` is async-signal-safe; nothing here needs unwinding).
        signal(SIGINT) { _ in _exit(0) }
        let maxRounds = ProcessInfo.processInfo.environment["CMUX_VM_PUSH_WATCH_ROUNDS"].flatMap { Int($0) }
        var last = initialSignature ?? Self.vmPushTreeSignature(root: localURL, isDirectory: isDirectory, excludes: excludes)
        if !jsonOutput {
            cliWriteStderr("watching \(localPath) (\(last.count) files) — every change is pushed to \(vmID):\(remotePath); Ctrl-C stops\n")
        }
        var syncs = 0
        var retryDelaySeconds = 1.0
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        while true {
            Thread.sleep(forTimeInterval: intervalSeconds)
            var current = Self.vmPushTreeSignature(root: localURL, isDirectory: isDirectory, excludes: excludes)
            guard current != last else { continue }
            // Settle: keep re-reading until two consecutive reads agree.
            let settleDeadline = Date().addingTimeInterval(Self.vmPushWatchSettleTimeoutSeconds)
            while Date() < settleDeadline {
                Thread.sleep(forTimeInterval: Self.vmPushWatchSettleSeconds)
                let settled = Self.vmPushTreeSignature(root: localURL, isDirectory: isDirectory, excludes: excludes)
                if settled == current { break }
                current = settled
            }
            // A transient edit may disappear while settling.
            guard current != last else { continue }
            let outcome: VMPushOutcome
            do {
                outcome = try performVMPush(
                    vmID: vmID,
                    localURL: localURL,
                    localPath: localPath,
                    isDirectory: isDirectory,
                    remotePath: remotePath,
                    excludes: excludes,
                    client: client
                )
            } catch let error as VMSCPGrantTransportFailure {
                // A dropped grant request is recoverable while watching: keep
                // the settled local snapshot pending and retry without making
                // the user edit the file again. Other failures remain fatal so
                // host-key, policy, and malformed-response errors stay visible.
                let delay = retryDelaySeconds
                let errorDescription = String(describing: error)
                if jsonOutput {
                    print(jsonString([
                        "event": "retrying",
                        "error": errorDescription,
                        "files": current.count,
                        "delay_seconds": delay,
                    ], prettyPrinted: false))
                    fflush(stdout)
                } else {
                    cliWriteStderr("Cloud transfer failed (\(errorDescription)); retrying in \(String(format: "%.1f", delay))s.\n")
                }
                Thread.sleep(forTimeInterval: delay)
                retryDelaySeconds = min(delay * 2, 10.0)
                continue
            }
            last = current
            syncs += 1
            retryDelaySeconds = 1.0
            if jsonOutput {
                var payload = outcome.jsonPayload
                payload["event"] = "synced"
                payload["files"] = current.count
                payload["sync"] = syncs
                print(jsonString(payload, prettyPrinted: false))
            } else {
                print("synced \(current.count) files at \(clock.string(from: Date())) (\(Self.formatByteCount(outcome.bytes)))")
            }
            fflush(stdout)
            if let maxRounds, syncs >= maxRounds { return }
        }
    }

    // MARK: - pull

    /// `resolvesMachineReference`: see `runVMPushCommand`.
    func runVMPullCommand(
        rest: [String],
        client: SocketClient,
        jsonOutput: Bool,
        quiet: Bool = false,
        resolvesMachineReference: Bool = false
    ) throws {
        if rest.contains("--help") || rest.contains("-h") {
            print(Self.vmPullUsage)
            return
        }
        // Help stays readable under the policy; only the transfer is refused.
        try Self.throwIfFileTransferIsManagedOff()
        let positional = rest.filter { !$0.hasPrefix("--") }
        guard positional.count == rest.count else {
            let unknown = rest.first { $0.hasPrefix("--") } ?? ""
            throw CLIError(message: "Unknown option \(unknown)\n\n\(Self.vmPullUsage)")
        }
        guard positional.count >= 2, positional.count <= 3 else {
            throw CLIError(message: Self.vmPullUsage)
        }
        let vmID = try resolvesMachineReference ? resolveVMReference(positional[0], client: client) : positional[0]
        let remotePath = positional[1]
        let remoteBasename = (remotePath as NSString).lastPathComponent
        let localPath = (positional.count == 3 ? positional[2] : remoteBasename)
        let localURL = URL(fileURLWithPath: (localPath as NSString).expandingTildeInPath)

        let started = Date()
        let quotedRemote = shellQuote(remotePath)
        let statCommand = "p=\(quotedRemote); if [ -d \"$p\" ]; then echo CMUX_DIR; elif [ -f \"$p\" ]; then echo CMUX_FILE; else echo CMUX_MISSING; fi"
        let statResponse = try vmTransferExec(command: statCommand, vmID: vmID, client: client)
        try requireExecSuccess(statResponse, context: "inspecting \(remotePath)")
        let statOut = ((statResponse["stdout"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let sourcePath: String
        var remoteTarToCleanUp: String?
        let isDirectory: Bool
        switch statOut {
        case "CMUX_DIR":
            isDirectory = true
            let tarPath = "/tmp/cmux-pull-\(UUID().uuidString.prefix(8)).tgz"
            let packCommand = "tar -czf \(shellQuote(tarPath)) -C \(quotedRemote) ."
            let packResponse = try vmTransferExec(command: packCommand, vmID: vmID, client: client)
            try requireExecSuccess(packResponse, context: "packing \(remotePath)")
            sourcePath = tarPath
            remoteTarToCleanUp = tarPath
        case "CMUX_FILE":
            isDirectory = false
            sourcePath = remotePath
        case "CMUX_MISSING":
            throw CLIError(message: "No such path on \(vmID): \(remotePath)")
        default:
            throw CLIError(message: "Could not inspect \(remotePath) on \(vmID): \(statOut)")
        }
        defer {
            if let remoteTarToCleanUp {
                _ = try? vmTransferExec(command: "rm -f \(shellQuote(remoteTarToCleanUp))", vmID: vmID, client: client)
            }
        }

        let data = try downloadData(from: sourcePath, vmID: vmID, client: client)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        if isDirectory {
            let stagingTar = FileManager.default.temporaryDirectory
                .appendingPathComponent("cmux-pull-\(UUID().uuidString.prefix(8)).tgz")
            try data.write(to: stagingTar, options: [.atomic])
            defer { try? FileManager.default.removeItem(at: stagingTar) }
            // Size the expanded stream before tar writes anything: the machine
            // controls these bytes, so the compressed transfer cap alone does
            // not bound what lands on the local disk.
            let expandedBytes = try Self.vmPullExpandedArchiveBytes(
                stagingTar,
                limit: Self.vmPullExpandedByteLimit(),
                vmID: vmID,
                remotePath: remotePath
            )
            try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
            try Self.requireVMPullDiskSpace(expandedBytes, at: localURL)
            // /usr/bin/tar is bsdtar: without -P it strips leading "/", refuses
            // ".." members and refuses to extract through symlinks, which keeps
            // every member inside localURL. Never add -P here.
            let untar = Process()
            untar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            untar.arguments = ["-xzf", stagingTar.path, "-C", localURL.path]
            try cliRunProcess(untar)
            untar.waitUntilExit()
            guard untar.terminationStatus == 0 else {
                throw CLIError(message: "tar failed extracting into \(localURL.path) (exit \(untar.terminationStatus))")
            }
        } else {
            let parent = localURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try data.write(to: localURL, options: [.atomic])
        }

        let seconds = Int(Date().timeIntervalSince(started).rounded())
        if jsonOutput {
            let payload: [String: Any] = [
                "ok": true,
                "direction": "pull",
                "vm": vmID,
                "remote": remotePath,
                "local": localURL.path,
                "kind": isDirectory ? "directory" : "file",
                "bytes": data.count,
                "sha256": digest,
                "seconds": seconds,
            ]
            print(jsonString(payload))
            return
        }
        let template = CMUXDiffViewerLocalization.string(
            "cli.vm.pull.summary",
            defaultValue: "Pulled %1$@:%2$@ to %3$@ (%4$@)"
        )
        let summary = String(format: template, vmID, remotePath, localURL.path, Self.formatByteCount(data.count))
        if quiet {
            cliWriteStderr(summary + "\n")
        } else {
            print(summary)
        }
    }

    /// Test hook: `CMUX_VM_PULL_MAX_EXPANDED_BYTES=<n>` lowers the bound.
    static func vmPullExpandedByteLimit(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int64 {
        if let raw = environment["CMUX_VM_PULL_MAX_EXPANDED_BYTES"],
           let parsed = Int64(raw), parsed > 0 {
            return min(parsed, vmPullMaxExpandedBytes)
        }
        return vmPullMaxExpandedBytes
    }

    /// Decompresses `archive` without writing it anywhere and returns the
    /// uncompressed tar stream length, which bounds the bytes tar can write.
    /// Stops reading and throws as soon as the stream passes `limit`.
    static func vmPullExpandedArchiveBytes(
        _ archive: URL,
        limit: Int64,
        vmID: String,
        remotePath: String
    ) throws -> Int64 {
        let gunzip = Process()
        gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gunzip.arguments = ["-dc", archive.path]
        let output = Pipe()
        gunzip.standardOutput = output
        gunzip.standardError = FileHandle.nullDevice
        try cliRunProcess(gunzip)
        let reader = output.fileHandleForReading
        var total: Int64 = 0
        var exceeded = false
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            total += Int64(chunk.count)
            if total > limit {
                exceeded = true
                gunzip.terminate()
                break
            }
        }
        try? reader.close()
        gunzip.waitUntilExit()
        if exceeded {
            throw CLIError(message: """
                \(vmID):\(remotePath) expands past \(formatByteCount(Int(clamping: limit))); \
                vm pull refuses directories that large. Pull smaller subdirectories, \
                or archive the data on the machine and pull the archive file.
                """)
        }
        guard gunzip.terminationStatus == 0 else {
            throw CLIError(message: "Could not decompress the archive of \(vmID):\(remotePath) (gzip exit \(gunzip.terminationStatus))")
        }
        return total
    }

    /// Refuses an extraction that would not fit on the destination volume.
    static func requireVMPullDiskSpace(_ bytes: Int64, at directory: URL) throws {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage, available > 0 else {
            return
        }
        guard bytes <= available else {
            throw CLIError(message: """
                Extracting into \(directory.path) needs \(formatByteCount(Int(clamping: bytes))) \
                but only \(formatByteCount(Int(clamping: available))) is free.
                """)
        }
    }

    // MARK: - wait

    func runVMWaitCommand(rest: [String], client: SocketClient, jsonOutput: Bool) throws {
        if rest.contains("--help") || rest.contains("-h") {
            print(Self.vmWaitUsage)
            return
        }
        var vmReference: String?
        var timeoutSeconds = 180
        var wake = false
        var index = 0
        while index < rest.count {
            let arg = rest[index]
            switch arg {
            case "--timeout":
                guard index + 1 < rest.count, let parsed = Int(rest[index + 1]), parsed > 0 else {
                    throw CLIError(message: "--timeout requires a positive number of seconds\n\n\(Self.vmWaitUsage)")
                }
                timeoutSeconds = parsed
                index += 2
            case "--wake":
                wake = true
                index += 1
            default:
                guard !arg.hasPrefix("--") else {
                    throw CLIError(message: "Unknown option \(arg)\n\n\(Self.vmWaitUsage)")
                }
                guard vmReference == nil else {
                    throw CLIError(message: Self.vmWaitUsage)
                }
                vmReference = arg
                index += 1
            }
        }
        guard let vmReference else {
            throw CLIError(message: Self.vmWaitUsage)
        }
        let vmID = try resolveVMReference(vmReference, client: client)

        let readiness = try waitForVMReady(vmID: vmID, timeoutSeconds: timeoutSeconds, client: client)
        let lastStatus = readiness.status
        let statusPayload = readiness.payload
        let started = Date().addingTimeInterval(-TimeInterval(readiness.waitedSeconds))

        if wake {
            let response = try vmTransferExec(command: "true", vmID: vmID, client: client)
            try requireExecSuccess(response, context: "waking \(vmID)")
        }

        let seconds = Int(Date().timeIntervalSince(started).rounded())
        if jsonOutput {
            var payload = statusPayload
            payload["ok"] = true
            payload["waited_seconds"] = seconds
            payload["woke"] = wake
            print(jsonString(payload))
            return
        }
        let template = CMUXDiffViewerLocalization.string(
            "cli.vm.wait.ready",
            defaultValue: "%1$@ is ready (%2$@) after %3$ds"
        )
        print(String(format: template, vmID, lastStatus, seconds))
    }

    /// Polls `vm.status` until the machine reports a ready status. Ready/pending
    /// sets mirror MachineSnapshotBuilder.activity in the app, so the CLI and the
    /// Machines panel agree on what "ready" means.
    @discardableResult
    func waitForVMReady(
        vmID: String,
        timeoutSeconds: Int,
        client: SocketClient
    ) throws -> (status: String, payload: [String: Any], waitedSeconds: Int) {
        let readyStatuses: Set<String> = ["running", "ready", "standby", "paused"]
        let pendingStatuses: Set<String> = ["creating", "starting", "pending", "resuming", "unknown"]

        let started = Date()
        let deadline = started.addingTimeInterval(TimeInterval(timeoutSeconds))
        while true {
            let response = try client.sendV2(method: "vm.status", params: ["id": vmID], responseTimeout: 60)
            let status = ((response["status"] as? String) ?? "unknown").lowercased()
            if readyStatuses.contains(status) {
                return (status, response, Int(Date().timeIntervalSince(started).rounded()))
            }
            guard pendingStatuses.contains(status) else {
                throw CLIError(message: "\(vmID) reached status \"\(status)\" — it will not become ready. Try `cmux vm status \(vmID)`.")
            }
            guard Date() < deadline else {
                throw CLIError(message: "Timed out after \(timeoutSeconds)s waiting for \(vmID) (last status: \(status)). Re-run with --timeout <seconds> to wait longer.")
            }
            let remainingSeconds = deadline.timeIntervalSinceNow
            if remainingSeconds > 0 {
                Thread.sleep(forTimeInterval: min(Self.vmReadyPollInterval(), remainingSeconds))
            }
        }
    }

    /// Seconds between `vm.status` polls; see ``VMReadyPollInterval``.
    static func vmReadyPollInterval(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval {
        VMReadyPollInterval.resolve(environment: environment)
    }

    // MARK: - transfer plumbing

    /// Chunk progress: rewrites one line on a TTY, but emits whole lines when
    /// stderr is captured (agents, logs) so the counts do not run together.
    /// Returns whether the TTY line still needs a newline if the transfer fails.
    private func vmTransferProgress(_ line: String, final: Bool) -> Bool {
        if isatty(STDERR_FILENO) != 0 {
            cliWriteStderr("\r" + line + (final ? "\n" : ""))
            return !final
        } else {
            cliWriteStderr(line + "\n")
            return false
        }
    }

    private func vmTransferExec(
        command: String,
        vmID: String,
        client: SocketClient
    ) throws -> [String: Any] {
        try client.sendV2(
            method: "vm.exec",
            params: [
                "id": vmID,
                "command": command,
                "timeout_ms": Self.vmTransferExecTimeoutMs,
            ],
            responseTimeout: Self.vmTransferExecResponseTimeout
        )
    }

    private func requireExecSuccess(_ response: [String: Any], context: String) throws {
        let exitCode = (response["exit_code"] as? Int) ?? -1
        guard exitCode == 0 else {
            let stderr = ((response["stderr"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = stderr.isEmpty ? "" : ": \(stderr)"
            throw CLIError(message: "Command failed while \(context) (exit \(exitCode))\(detail)")
        }
    }

    /// Streams `data` to `stagingPath` on the machine in base64 chunks, then —
    /// when `finalDestination` is set — atomically moves it into place. Verifies
    /// SHA-256 (or size when the machine lacks `sha256sum`) either way.

    private func downloadData(from remotePath: String, vmID: String, client: SocketClient) throws -> Data {
        let quoted = shellQuote(remotePath)
        let precheck = "wc -c < \(quoted) && (command -v sha256sum >/dev/null 2>&1 && sha256sum \(quoted) || true)"
        let precheckResponse = try vmTransferExec(command: precheck, vmID: vmID, client: client)
        try requireExecSuccess(precheckResponse, context: "sizing \(remotePath)")
        let precheckLines = ((precheckResponse["stdout"] as? String) ?? "")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let sizeLine = precheckLines.first, let totalBytes = Int(sizeLine) else {
            throw CLIError(message: "Could not size \(remotePath) on \(vmID)")
        }
        guard totalBytes <= Self.vmTransferMaxBytes else {
            throw CLIError(message: """
                \(vmID):\(remotePath) is \(Self.formatByteCount(totalBytes)); \
                vm pull caps out at \(Self.formatByteCount(Self.vmTransferMaxBytes)). \
                Push the data somewhere directly from the machine instead, e.g.:
                  cmux vm exec \(vmID) -- gh release upload ... \(remotePath)
                """)
        }
        let remoteDigest = precheckLines.count > 1 ? precheckLines[1].split(separator: " ").first.map(String.init) : nil

        var data = Data()
        data.reserveCapacity(totalBytes)
        let totalChunks = max(1, (totalBytes + Self.vmTransferChunkBytes - 1) / Self.vmTransferChunkBytes)
        var progressLineOpen = false
        defer {
            if progressLineOpen { cliWriteStderr("\n") }
        }
        for chunkIndex in 0..<totalChunks {
            let read = "dd if=\(quoted) bs=\(Self.vmTransferChunkBytes) skip=\(chunkIndex) count=1 2>/dev/null | base64"
            let response = try vmTransferExec(command: read, vmID: vmID, client: client)
            try requireExecSuccess(response, context: "reading chunk \(chunkIndex + 1)/\(totalChunks) of \(remotePath)")
            let encoded = ((response["stdout"] as? String) ?? "")
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            guard let decoded = Data(base64Encoded: encoded) else {
                throw CLIError(message: "Corrupt chunk \(chunkIndex + 1)/\(totalChunks) while pulling \(remotePath) from \(vmID)")
            }
            data.append(decoded)
            if totalChunks > 1 {
                let template = CMUXDiffViewerLocalization.string(
                    "cli.vm.pull.progress",
                    defaultValue: "cmux vm pull: %1$d/%2$d chunks"
                )
                progressLineOpen = vmTransferProgress(String(format: template, chunkIndex + 1, totalChunks), final: chunkIndex + 1 == totalChunks)
            }
        }

        guard data.count == totalBytes else {
            throw CLIError(message: "Pulled \(data.count) bytes from \(vmID):\(remotePath) but expected \(totalBytes)")
        }
        if let remoteDigest {
            let localDigest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard localDigest == remoteDigest else {
                throw CLIError(message: "Digest mismatch pulling \(vmID):\(remotePath) — expected \(remoteDigest), got \(localDigest)")
            }
        }
        return data
    }

    // MARK: - vm run (the machine router)

    /// Display label the router puts on machines it provisions so the pool is
    /// recognizable in `vm ls` and the Machines panel. It is *not* the membership
    /// test — display names are user-editable, so a hand-made machine renamed
    /// "agent-pool" must never be drafted. Membership is the persisted id list in
    /// `~/.cmuxterm/vm-run-pool.json`, written only by `createPoolVM`.
    static let vmRunPoolLabel = "agent-pool"
    static let vmRunDefaultTimeoutSeconds = 600
    static let vmRunCreateWaitSeconds = 300
    /// An awake pool machine above this CPU load is treated as busy and only
    /// used when the pool cannot grow (plan limit).
    static let vmRunBusyCPUPercent = 60.0

    static var vmRunUsage: String {
        """
        Usage: cmux vm run [--sync] [--pull <remote-path>] [--machine <id>] [--new] [--size <4g|8g|16g|24g|32g|64g|MB>] [--timeout <seconds>] -- <command...>

        Run a command on a cloud machine without naming one: reuses an idle
        machine the router itself provisioned earlier (shown as "\(vmRunPoolLabel)"
        in `cmux vm ls`), wakes a sleeping one, or provisions a fresh machine
        when the pool is empty or busy — then executes the command and passes
        its exit code through. Machines you created by hand are never drafted;
        use --machine <id> to run on one deliberately.

        Options:
          --sync                Push the current directory to work/<basename> first
                                and run the command there.
          --pull <remote-path>  After the command, pull that path back into the
                                current directory.
          --machine <id>        Skip routing and use this machine.
          --new                 Force a fresh pool machine.
          --size <4g|8g|16g|24g|32g|64g|MB>
                                Memory preset for a machine this run creates
                                (4g to 16g on Pro; 24g, 32g, and 64g need cmux Max).
          --timeout <seconds>   Command timeout (default \(vmRunDefaultTimeoutSeconds)s, max 15 minutes).
          --wait, --output      Accepted for symmetry with `vm agent`; `vm run` always
                                blocks on the command and prints its output.

        Examples:
          cmux vm run -- uname -a
          cmux vm run --sync -- bun test
          cmux vm run --sync --pull work/app/dist -- sh -c 'cd work/app && bun run build'
        """
    }

    func runVMRunCommand(rest: [String], client: SocketClient, jsonOutput: Bool) throws {
        if rest.contains("--help") || rest.contains("-h") {
            print(Self.vmRunUsage)
            return
        }
        var flags: [String] = rest
        var commandArgv: [String] = []
        if let separator = rest.firstIndex(of: "--") {
            flags = Array(rest[..<separator])
            commandArgv = Array(rest[(separator + 1)...])
        }
        var sync = false
        var forceNew = false
        var pullPath: String?
        var machineOverride: String?
        var sizeOption: String?
        var timeoutSeconds = Self.vmRunDefaultTimeoutSeconds
        var index = 0
        while index < flags.count {
            let arg = flags[index]
            func takeValue() throws -> String {
                guard index + 1 < flags.count else {
                    throw CLIError(message: "\(arg) requires a value\n\n\(Self.vmRunUsage)")
                }
                index += 1
                return flags[index]
            }
            switch arg {
            case "--sync":
                sync = true
            case "--wait", "--output":
                // Implied: `vm run` always blocks on the command and prints its output.
                // Accepted so a script can pass the flags it passes to `vm agent`.
                break
            case "--new":
                forceNew = true
            case "--pull":
                pullPath = try takeValue()
            case "--machine":
                machineOverride = try takeValue()
            case "--size":
                sizeOption = try takeValue()
            case "--timeout":
                let raw = try takeValue()
                guard let parsed = Int(raw), parsed > 0 else {
                    throw CLIError(message: "--timeout requires a positive number of seconds\n\n\(Self.vmRunUsage)")
                }
                timeoutSeconds = parsed
            default:
                throw CLIError(message: "Unknown option \(arg)\n\n\(Self.vmRunUsage)")
            }
            index += 1
        }
        guard !commandArgv.isEmpty else {
            throw CLIError(message: Self.vmRunUsage)
        }
        var memoryMb: Int?
        if let sizeOption {
            guard let parsed = Self.parseCloudVMSize(sizeOption) else {
                throw CLIError(message: "vm run: unknown size '\(sizeOption)'. Sizes: 4g, 8g, 16g on Pro (24g, 32g, and 64g need cmux Max), or memory in MB (at least 512).")
            }
            memoryMb = parsed
        }

        if sync || pullPath != nil {
            try Self.throwIfFileTransferIsManagedOff()
        }

        let started = Date()
        let selection = try selectVMForRun(
            machineOverride: machineOverride,
            forceNew: forceNew,
            memoryMb: memoryMb,
            client: client
        )
        cliWriteStderr("[cmux vm run] \(selection.id) (\(selection.reason))\n")
        Self.saveVMRunBinding(
            workKey: Self.vmRunWorkKey(forDirectory: FileManager.default.currentDirectoryPath),
            machine: selection.id
        )

        var syncedRemoteDir: String?
        var commandPrefix = ""
        if sync {
            let cwd = FileManager.default.currentDirectoryPath
            let basename = (cwd as NSString).lastPathComponent
            let remoteDir = "work/\(basename)"
            try runVMPushCommand(
                rest: [selection.id, cwd, remoteDir],
                client: client,
                jsonOutput: false,
                quiet: true
            )
            syncedRemoteDir = remoteDir
            commandPrefix = "cd \(shellQuote(remoteDir)) && "
        }

        let command = commandPrefix + commandArgv.map(shellQuote).joined(separator: " ")
        let clampedTimeoutMs = min(timeoutSeconds * 1000, 15 * 60 * 1000)
        let response = try client.sendV2(
            method: "vm.exec",
            params: [
                "id": selection.id,
                "command": command,
                "timeout_ms": clampedTimeoutMs,
            ],
            responseTimeout: TimeInterval(timeoutSeconds + 60)
        )
        let stdout = (response["stdout"] as? String) ?? ""
        let stderr = (response["stderr"] as? String) ?? ""
        let exitCode = (response["exit_code"] as? Int) ?? -1

        var pulledTo: String?
        if let pullPath, exitCode == 0 {
            let localName = (pullPath as NSString).lastPathComponent
            try runVMPullCommand(
                rest: [selection.id, pullPath, localName],
                client: client,
                jsonOutput: false,
                quiet: true
            )
            pulledTo = localName
        }

        let seconds = Int(Date().timeIntervalSince(started).rounded())
        if jsonOutput {
            var payload: [String: Any] = [
                "ok": exitCode == 0,
                "machine": selection.id,
                "created": selection.created,
                "exit_code": exitCode,
                "stdout": stdout,
                "stderr": stderr,
                "seconds": seconds,
            ]
            if let syncedRemoteDir { payload["synced_to"] = syncedRemoteDir }
            if let pulledTo { payload["pulled_to"] = pulledTo }
            print(jsonString(payload))
            if exitCode != 0 {
                throw CLIError(message: "exit \(exitCode)", exitCode: exitCode > 0 ? Int32(exitCode) : 1)
            }
            return
        }
        if !stdout.isEmpty { print(stdout, terminator: stdout.hasSuffix("\n") ? "" : "\n") }
        if !stderr.isEmpty {
            cliWriteStderr(stderr)
            if !stderr.hasSuffix("\n") { cliWriteStderr("\n") }
        }
        if exitCode != 0 {
            throw CLIError(message: "exit \(exitCode)", exitCode: exitCode > 0 ? Int32(exitCode) : 1)
        }
    }

    struct VMRunSelection {
        let id: String
        let created: Bool
        let reason: String
        /// `vm route` without `--provision`: the router stopped short of creating a machine.
        var wouldProvision: Bool = false
    }

    /// Sticky work→machine bindings, keyed by the caller's directory. Reusing
    /// the machine that last ran this directory's work keeps its warm state —
    /// the synced checkout, installed dependencies, build caches — which is what
    /// makes routing feel invisible. Mirrors the sticky-assignment pattern in
    /// the coderouter credential pool.
    struct VMRunBinding: Codable {
        let machine: String
        let updatedAtUnix: Int
    }

    static let vmRunBindingTTLSeconds = 14 * 24 * 3600

    /// The home the router keeps its state under. `$HOME` first: NSHomeDirectory()
    /// resolves through Core Foundation (CFFIXED_USER_HOME, then the passwd entry)
    /// and ignores a HOME override, so tests and other redirected runs would write
    /// the user's real `~/.cmuxterm` instead of their own.
    static func vmRunStateHomeDirectory() -> String {
        if let home = ProcessInfo.processInfo.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !home.isEmpty {
            return home
        }
        return NSHomeDirectory()
    }

    static func vmRunBindingsStoreURL() -> URL {
        URL(fileURLWithPath: vmRunStateHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".cmuxterm", isDirectory: true)
            .appendingPathComponent("vm-run-bindings.json", isDirectory: false)
    }

    static func vmRunWorkKey(forDirectory path: String) -> String {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func loadVMRunBindings(from url: URL? = nil) -> [String: VMRunBinding] {
        let storeURL = url ?? vmRunBindingsStoreURL()
        guard let data = try? Data(contentsOf: storeURL),
              let store = try? JSONDecoder().decode([String: VMRunBinding].self, from: data) else {
            return [:]
        }
        let cutoff = Int(Date().timeIntervalSince1970) - vmRunBindingTTLSeconds
        return store.filter { $0.value.updatedAtUnix >= cutoff }
    }

    static func saveVMRunBinding(workKey: String, machine: String, to url: URL? = nil) {
        let storeURL = url ?? vmRunBindingsStoreURL()
        var store = loadVMRunBindings(from: storeURL)
        store[workKey] = VMRunBinding(machine: machine, updatedAtUnix: Int(Date().timeIntervalSince1970))
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: storeURL, options: [.atomic])
    }

    /// Machines this router provisioned, persisted per Mac. This list — never the
    /// display label — is what makes a machine eligible for `vm run`.
    struct VMRunPoolStore: Codable {
        var machines: [String]
    }

    static func vmRunPoolStoreURL() -> URL {
        URL(fileURLWithPath: vmRunStateHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".cmuxterm", isDirectory: true)
            .appendingPathComponent("vm-run-pool.json", isDirectory: false)
    }

    static func loadVMRunPool(from url: URL? = nil) -> Set<String> {
        let storeURL = url ?? vmRunPoolStoreURL()
        guard let data = try? Data(contentsOf: storeURL),
              let store = try? JSONDecoder().decode(VMRunPoolStore.self, from: data) else {
            return []
        }
        return Set(store.machines)
    }

    static func saveVMRunPool(_ machines: Set<String>, to url: URL? = nil) throws {
        let storeURL = url ?? vmRunPoolStoreURL()
        let data = try JSONEncoder().encode(VMRunPoolStore(machines: machines.sorted()))
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: storeURL, options: [.atomic])
    }

    /// Read-modify-write on the pool store under an exclusive advisory lock, so
    /// two `vm run` processes provisioning at once cannot each write a set that
    /// only contains its own machine (atomic replacement alone loses the other
    /// id). The lock file sits beside the store; `flock` releases it on close
    /// even if the process dies mid-update.
    /// Fails loudly instead of degrading to an unlocked or unpersisted update: a
    /// machine the router provisioned but could not record would be orphaned from
    /// the pool, so the caller must know.
    static func updateVMRunPool(at url: URL? = nil, _ mutate: (inout Set<String>) -> Void) throws {
        let storeURL = url ?? vmRunPoolStoreURL()
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let lockPath = storeURL.path + ".lock"
        let lockFD = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw CLIError(message: "vm run: could not open the pool lock at \(lockPath): \(String(cString: strerror(errno)))")
        }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else {
            throw CLIError(message: "vm run: could not lock the pool store at \(lockPath): \(String(cString: strerror(errno)))")
        }
        defer { _ = flock(lockFD, LOCK_UN) }
        var machines = loadVMRunPool(from: storeURL)
        mutate(&machines)
        try saveVMRunPool(machines, to: storeURL)
    }

    /// Routing policy, in order:
    /// 1. `--machine` bypasses routing entirely.
    /// 2. Awake pool machines under the busy threshold, least-loaded first.
    /// 3. Sleeping pool machines (exec wakes them).
    /// 4. Provision a fresh pool machine (unless the plan is at its cap).
    /// 5. At the plan cap: the least-loaded busy pool machine.
    /// Pool membership is the persisted id list from `createPoolVM`; the router
    /// never touches machines the user created themselves, whatever their label.
    /// Internal (not private) so `vm route` can print the decision and `vm agent` can reuse
    /// it; there is exactly one routing policy. `allowProvision: false` stops before creating a
    /// machine and reports `wouldProvision` instead.
    func selectVMForRun(
        machineOverride: String?,
        forceNew: Bool,
        memoryMb: Int?,
        workDirectory: String = FileManager.default.currentDirectoryPath,
        allowProvision: Bool = true,
        client: SocketClient
    ) throws -> VMRunSelection {
        if let machineOverride {
            return VMRunSelection(id: machineOverride, created: false, reason: "pinned with --machine")
        }

        let readyStatuses: Set<String> = ["running", "ready", "standby", "paused"]
        var idleAwake: [(id: String, cpu: Double)] = []
        var asleep: [String] = []
        var busy: [(id: String, cpu: Double)] = []

        if !forceNew {
            // Read the pool before listing: every id in this snapshot was recorded
            // before `vm.list` answered, so one that the list does not carry is
            // genuinely gone. An id another `vm run` records after this point is
            // never in `poolIDs`, so the prune below cannot touch it.
            let poolIDs = Self.loadVMRunPool()
            let listResponse = try client.sendV2(method: "vm.list", responseTimeout: 60)
            let vms = (listResponse["vms"] as? [[String: Any]]) ?? []
            // Forget pool ids whose machines are gone (deleted by the user), so the
            // store cannot grow stale or accidentally match a recycled id later.
            let liveIDs = Set(vms.compactMap { $0["id"] as? String })
            let staleIDs = poolIDs.subtracting(liveIDs)
            if !staleIDs.isEmpty {
                // Subtract only the ids this snapshot saw as gone. Intersecting the
                // locked set with `liveIDs` would also drop a machine another `vm run`
                // recorded after the list was taken but before this lock was held.
                try Self.updateVMRunPool { machines in machines.subtract(staleIDs) }
            }
            // Re-read after the prune so a machine another `vm run` recorded between
            // the first load and `vm.list` (and that the list carries) is eligible now
            // instead of pushing this run toward a needless provision.
            let prunedPoolIDs = Self.loadVMRunPool().intersection(liveIDs)
            let pool = vms.filter { vm in
                guard let id = vm["id"] as? String else { return false }
                let status = ((vm["status"] as? String) ?? "").lowercased()
                return prunedPoolIDs.contains(id) && readyStatuses.contains(status)
            }
            // Sticky binding beats load: the machine that last ran this
            // directory's work holds its synced checkout and installed deps.
            let workKey = Self.vmRunWorkKey(forDirectory: workDirectory)
            if let binding = Self.loadVMRunBindings()[workKey],
               pool.contains(where: { ($0["id"] as? String) == binding.machine }) {
                return VMRunSelection(id: binding.machine, created: false, reason: "reused, warm machine for this directory")
            }
            for vm in pool {
                guard let id = vm["id"] as? String else { continue }
                guard let stats = try? client.sendV2(method: "vm.stats", params: ["id": id], responseTimeout: 60) else {
                    // A machine that cannot report stats is still usable — treat
                    // it like a sleeper rather than dropping it from the pool.
                    asleep.append(id)
                    continue
                }
                let state = ((stats["state"] as? String) ?? "").lowercased()
                if state == "asleep" {
                    asleep.append(id)
                    continue
                }
                let cpu = (stats["cpu_percent"] as? Double) ?? Double(stats["cpu_percent"] as? Int ?? 0)
                if cpu < Self.vmRunBusyCPUPercent {
                    idleAwake.append((id, cpu))
                } else {
                    busy.append((id, cpu))
                }
            }
            if let best = idleAwake.min(by: { $0.cpu < $1.cpu }) {
                return VMRunSelection(id: best.id, created: false, reason: "reused, awake and idle")
            }
            if let sleeper = asleep.first {
                return VMRunSelection(id: sleeper, created: false, reason: "reused, waking from sleep")
            }
        }

        guard allowProvision else {
            return VMRunSelection(id: "", created: false, reason: "would provision a fresh pool machine", wouldProvision: true)
        }
        do {
            let id = try createPoolVM(memoryMb: memoryMb, client: client)
            return VMRunSelection(id: id, created: true, reason: "provisioned a fresh pool machine")
        } catch let error as CLIError {
            if error.vmBackendCode == "vm_active_limit_exceeded", let leastBusy = busy.min(by: { $0.cpu < $1.cpu }) {
                return VMRunSelection(id: leastBusy.id, created: false, reason: "plan at machine cap; sharing the least-loaded pool machine")
            }
            throw error
        }
    }

    private struct ActiveVMRunCreateIdempotency {
        let signature: String
        let key: String
    }

    private struct VMRunCreateIdempotencyRecord: Codable {
        let key: String
        var createdAt: TimeInterval
        var ownerPID: Int32
        var uncertain: Bool
    }

    private struct VMRunCreateIdempotencyStore: Codable {
        var records: [String: [VMRunCreateIdempotencyRecord]] = [:]
    }

    private static let vmRunCreateIdempotencyTTLSeconds: TimeInterval = 30 * 60

    /// Provisions a pool VM and retains its idempotency key across ambiguous replies.
    private func createPoolVM(memoryMb: Int?, client: SocketClient) throws -> String {
        let idempotency = try activeVMRunCreateIdempotency(memoryMb: memoryMb)
        var params: [String: Any] = [
            // Pool machines are shell boxes; the backend maps the kind to its image.
            "kind": VMMachineKind.base.rawValue,
            // Freestyle has no persistent-volume capability; keep pool creation usable.
            // The key survives an unknown response so a retry joins the same backend
            // create instead of charging for a second pool machine.
            "idempotency_key": idempotency.key,
        ]
        if let memoryMb { params["memory_mb"] = memoryMb }
        let response: [String: Any]
        do {
            response = try client.sendV2(
                method: "vm.create",
                params: params,
                responseTimeout: Self.vmCreateResponseTimeoutSeconds
            )
        } catch {
            // A structured response is definitive: the backend rejected this key,
            // so retaining it would replay a permanent failure. A transport or
            // malformed-response error is ambiguous because the create may have
            // reached the backend; retain the key for the next invocation.
            if let cliError = error as? CLIError,
               cliError.vmBackendCode == "vm_create_in_progress" {
                markVMRunCreateIdempotencyUncertain(idempotency)
            } else if let cliError = error as? CLIError, cliError.isStructuredProtocolResponse {
                clearVMRunCreateIdempotency(idempotency)
            } else {
                markVMRunCreateIdempotencyUncertain(idempotency)
            }
            throw error
        }
        guard let id = response["id"] as? String, !id.isEmpty else {
            // The provider may have created the machine despite the missing id.
            // Keep the key reusable even while this process is still alive.
            markVMRunCreateIdempotencyUncertain(idempotency)
            let message = CMUXDiffViewerLocalization.string(
                "cli.vm.run.createMissingMachineID",
                defaultValue: "vm run: create returned no machine id"
            )
            throw CLIError(message: message)
        }
        // Membership is recorded before anything else can fail: this is what
        // makes the machine eligible for reuse by later runs.
        // A create that cannot be recorded is surfaced, not hidden: the machine exists
        // on the provider, so the error names it for `--machine` / `vm rm`.
        do {
            try Self.updateVMRunPool { machines in machines.insert(id) }
        } catch {
            // Product-level copy only: the underlying failure names a local lock path
            // and raw OS text, which do not belong in user-facing output.
            let template = CMUXDiffViewerLocalization.string(
                "cli.vm.run.poolRecordFailed",
                defaultValue: "vm run: provisioned %1$@ but could not record it in the pool store, so later runs will not reuse it. Use `cmux vm run --machine %1$@` to keep using it or `cmux vm rm %1$@` to remove it."
            )
            throw CLIError(message: String(format: template, id))
        }
        // The machine is now recoverable through the pool store. Clear the create
        // key before cosmetic labeling/readiness work so a later invocation cannot
        // replay a machine that is already recorded and reusable.
        clearVMRunCreateIdempotency(idempotency)
        // The label is cosmetic (membership is already recorded), but without it
        // the machine is not recognizable as pool in `vm ls`, so say so.
        do {
            _ = try client.sendV2(
                method: "vm.rename",
                params: ["id": id, "display_name": Self.vmRunPoolLabel],
                responseTimeout: 60
            )
        } catch {
            cliWriteStderr("[cmux vm run] warning: could not label \(id) as \(Self.vmRunPoolLabel); it stays in the pool but will not show that label in `cmux vm ls`\n")
        }
        try waitForVMReady(vmID: id, timeoutSeconds: Self.vmRunCreateWaitSeconds, client: client)
        return id
    }

    private func activeVMRunCreateIdempotency(memoryMb: Int?) throws -> ActiveVMRunCreateIdempotency {
        let url = Self.vmRunCreateIdempotencyStoreURL()
        let lockURL = url.appendingPathExtension("lock")
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockFD = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw CLIError(message: "vm run: could not open the create idempotency lock")
        }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else {
            throw CLIError(message: "vm run: could not lock the create idempotency store")
        }
        defer { _ = flock(lockFD, LOCK_UN) }

        let signature = "kind=\(VMMachineKind.base.rawValue)\u{1f}memory=\(memoryMb.map(String.init) ?? "default")"
        let now = Date().timeIntervalSince1970
        var store = try Self.loadVMRunCreateIdempotencyStore(from: url)
        store.records = store.records.mapValues { records in
            records.filter { !$0.key.isEmpty && now - $0.createdAt < Self.vmRunCreateIdempotencyTTLSeconds }
        }.filter { !$0.value.isEmpty }

        if var reusable = store.records[signature]?.first(where: { $0.uncertain || !Self.processExists($0.ownerPID) }) {
            reusable.createdAt = now
            reusable.ownerPID = getpid()
            reusable.uncertain = false
            store.records[signature] = (store.records[signature] ?? []).map { record in
                record.key == reusable.key ? reusable : record
            }
            try Self.saveVMRunCreateIdempotencyStore(store, to: url)
            return ActiveVMRunCreateIdempotency(signature: signature, key: reusable.key)
        }

        let record = VMRunCreateIdempotencyRecord(
            key: UUID().uuidString.lowercased(),
            createdAt: now,
            ownerPID: getpid(),
            uncertain: false
        )
        store.records[signature, default: []].append(record)
        try Self.saveVMRunCreateIdempotencyStore(store, to: url)
        return ActiveVMRunCreateIdempotency(signature: signature, key: record.key)
    }

    private func markVMRunCreateIdempotencyUncertain(_ active: ActiveVMRunCreateIdempotency) {
        Self.updateVMRunCreateIdempotency(active) { record in
            record.uncertain = true
            return true
        }
    }

    private func clearVMRunCreateIdempotency(_ active: ActiveVMRunCreateIdempotency) {
        Self.updateVMRunCreateIdempotency(active) { _ in false }
    }

    private static func updateVMRunCreateIdempotency(
        _ active: ActiveVMRunCreateIdempotency,
        _ mutate: (inout VMRunCreateIdempotencyRecord) -> Bool
    ) {
        let url = vmRunCreateIdempotencyStoreURL()
        let lockURL = url.appendingPathExtension("lock")
        let directory = url.deletingLastPathComponent()
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return }
        let lockFD = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { return }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else { return }
        defer { _ = flock(lockFD, LOCK_UN) }
        guard var store = try? loadVMRunCreateIdempotencyStore(from: url) else { return }
        guard var records = store.records[active.signature],
              let index = records.firstIndex(where: { $0.key == active.key }) else { return }
        if !mutate(&records[index]) {
            records.remove(at: index)
        }
        if records.isEmpty {
            store.records.removeValue(forKey: active.signature)
        } else {
            store.records[active.signature] = records
        }
        try? saveVMRunCreateIdempotencyStore(store, to: url)
    }

    private static func processExists(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return Darwin.kill(pid, 0) == 0 || errno == EPERM
    }

    private static func vmRunCreateIdempotencyStoreURL() -> URL {
        URL(fileURLWithPath: vmRunStateHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".cmuxterm", isDirectory: true)
            .appendingPathComponent("vm-run-create-idempotency.json", isDirectory: false)
    }

    private static func loadVMRunCreateIdempotencyStore(from url: URL) throws -> VMRunCreateIdempotencyStore {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return VMRunCreateIdempotencyStore()
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(VMRunCreateIdempotencyStore.self, from: data)
        } catch {
            throw CLIError(message: "vm run: could not read the create idempotency store")
        }
    }

    private static func saveVMRunCreateIdempotencyStore(_ store: VMRunCreateIdempotencyStore, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// `report` is either `"<sha256hex>  <path>"` (sha256sum) or a bare byte
    /// count (wc -c fallback).
    static func verifyTransferIntegrity(
        report: String,
        expectedDigest: String,
        expectedBytes: Int,
        subject: String
    ) throws {
        let firstToken = report.split(separator: " ").first.map(String.init) ?? ""
        if firstToken.count == 64, firstToken.range(of: "^[0-9a-f]{64}\\z", options: .regularExpression) != nil {
            guard firstToken == expectedDigest else {
                throw CLIError(message: "Digest mismatch on \(subject) — expected \(expectedDigest), machine reports \(firstToken)")
            }
            return
        }
        if let reportedBytes = Int(firstToken) {
            guard reportedBytes == expectedBytes else {
                throw CLIError(message: "Size mismatch on \(subject) — expected \(expectedBytes) bytes, machine reports \(reportedBytes)")
            }
            return
        }
        throw CLIError(message: "Could not verify \(subject): unexpected report \"\(report)\"")
    }

    /// Packs `directory` into `output` (in the push's private folder): tar streams to this
    /// process, which writes the archive and stops tar as soon as it passes the transfer limit,
    /// so an oversized tree never fills the disk. When this process dies, tar's pipe closes and
    /// it ends too.
    private func makeLocalTarball(of directory: URL, excludes: [String], into output: URL) throws {
        var arguments = ["-czf", "-", "-C", directory.path]
        for pattern in excludes {
            arguments.append("--exclude")
            arguments.append(pattern)
        }
        arguments.append(".")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = arguments
        // macOS tar otherwise emits AppleDouble `._*` sidecars for extended
        // attributes, which land as junk files on the Linux machine.
        tar.environment = ProcessInfo.processInfo.environment.merging(["COPYFILE_DISABLE": "1"]) { _, new in new }
        let pipe = Pipe()
        tar.standardOutput = pipe
        guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CLIError(message: "Could not create the vm push archive in \(output.deletingLastPathComponent().path).")
        }
        let sink = try FileHandle(forWritingTo: output)
        defer { try? sink.close() }
        try cliRunProcess(tar)
        let source = pipe.fileHandleForReading
        var written = 0
        var oversized = false
        while let chunk = try source.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            written += chunk.count
            guard written <= Self.vmTransferMaxBytes else {
                oversized = true
                tar.terminate()
                break
            }
            try sink.write(contentsOf: chunk)
        }
        try? source.close()
        tar.waitUntilExit()
        if oversized {
            throw CLIError(message: "\(directory.path) packs to more than the vm push limit of \(Self.formatByteCount(Self.vmTransferMaxBytes)). \(Self.vmPushCloneHint)")
        }
        guard tar.terminationStatus == 0 else {
            throw CLIError(message: "tar failed packing \(directory.path) (exit \(tar.terminationStatus))")
        }
    }

    // MARK: - push size preflight

    /// The bytes `vm push` would read: the regular files under `root` that the excludes keep
    /// (`vmPushIsExcluded`, the tar rule), or the file itself. Stops counting once past
    /// `limit` (nil: counts everything), so a huge tree is refused after a short walk.
    static func vmPushInputBytes(root: URL, isDirectory: Bool, excludes: [String], stoppingAbove limit: Int? = nil) -> Int {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard isDirectory else {
            return (try? root.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys)))?.fileSize ?? 0
        }
        let rootPath = root.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: []) else { return 0 }
        var total = 0
        while let next = enumerator.nextObject() as? URL {
            let fullPath = next.standardizedFileURL.path
            var relative = fullPath.hasPrefix(rootPath) ? String(fullPath.dropFirst(rootPath.count)) : next.lastPathComponent
            if relative.hasPrefix("/") { relative.removeFirst() }
            let values = try? next.resourceValues(forKeys: Set(keys))
            if vmPushIsExcluded(relative, excludes: excludes) {
                if values?.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            total += values?.fileSize ?? 0
            if let limit, total > limit { return total }
        }
        return total
    }

    /// Refuses a push whose input passes `vmPushLargeInputBytes` (without `--allow-large`).
    static func vmPushCheckInputSize(_ bytes: Int, localPath: String, vmID: String) throws {
        guard bytes > vmPushLargeInputBytes else { return }
        let template = CMUXDiffViewerLocalization.string(
            "cli.vm.push.tooLarge",
            defaultValue: "%1$@ holds more than %2$@ to send (%3$@ counted after excludes). Nothing was sent to %4$@."
        )
        let head = String(format: template, localPath, formatByteCount(vmPushLargeInputBytes), formatByteCount(bytes), vmID)
        throw CLIError(message: head + " " + vmPushCloneHint)
    }

    /// What to do instead of a large push.
    static var vmPushCloneHint: String {
        CMUXDiffViewerLocalization.string(
            "cli.vm.push.cloneHint",
            defaultValue: "Clone the repo on the machine instead (cmux vm exec <id> -- git clone --depth 1 --branch <branch> <url> work/<name>), push a smaller folder or add --exclude, or pass --allow-large to send it anyway."
        )
    }

    static func formatByteCount(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}


// MARK: - vm route / vm agent (route work, not just commands)

extension CMUXCLI {
    static var vmRouteUsage: String {
        """
        Usage: cmux vm route [--cwd <dir>] [--new] [--provision] [--size <4g|8g|16g|24g|32g|64g|MB>] [--json]

        Print the machine `cmux vm run` / `cmux vm agent` would use for work in a
        directory, and why — without running anything. The policy is the router's
        own: the machine already bound to the directory (warm checkout, installed
        deps), else an awake idle pool machine, else a sleeping one. When the pool
        is empty or busy the router would provision a fresh machine; `vm route`
        says so and stops unless --provision is passed.

        Options:
          --cwd <dir>    Route for this directory (default: the current one).
          --new          Ignore the pool and report a fresh machine.
          --provision    Actually create the machine when routing would.
          --size <4g|8g|16g|24g|32g|64g|MB>
                         Memory preset for a machine --provision creates
                         (4g to 16g on Pro; 24g, 32g, and 64g need cmux Max).
          --json         {machine, created, reason, would_provision, directory}
        """
    }

    static let vmAgentNames = ["claude", "codex", "opencode", "pi"]

    static var vmAgentUsage: String {
        """
        Usage: cmux vm agent --agent <claude|codex|opencode|pi> [--machine <id>] [--sync] [--cwd <dir>] [--name <name>] [--no-open] [--focus|--no-focus] [--remote-workspace <ws>] [--wait] [--output] [--timeout <seconds>] [--new] [--size <4g|8g|16g|24g|32g|64g|MB>] [--json] -- <prompt or args...>

        Short forms:
          cmux agent <claude|codex|opencode|pi> [vm-agent-options] -- <prompt or args...>
          cmux coderouter agent <claude|codex|opencode|pi> [vm-agent-options] -- <prompt or args...>

        Run a coding agent on a cloud machine. The machine is chosen like `vm run`
        (sticky per directory, then idle pool machine, then a fresh one) unless
        --machine pins one. The agent starts as a detached terminal in the
        machine's cmux-tui session, so it keeps running when you close the pane
        and can be reattached from any device with `cmux vm open <machine>/<ws>/<term>`.

        A bare prompt runs the agent's one-shot form (claude -p, codex exec,
        opencode run, pi -p). Arguments that start with a flag or a subcommand
        pass through verbatim.

        Options:
          --agent <name>   claude | codex | opencode | pi (preinstalled on every machine).
          --machine <id>   Skip routing and use this machine.
          --sync           Push --cwd (default: the current directory) to work/<basename>
                           first and start the agent there.
          --cwd <dir>      Local directory to route for (and sync with --sync).
          --name <name>    Terminal name in the tree (default: "<agent>: <prompt…>").
          --no-open        Do not open a pane in this app; just start it.
          --focus, --no-focus
                           Focus the opened pane, or open it in the background.
                           \(openFocusDefaultHelp)
          --remote-workspace <ws>
                           Land the agent's terminal in this machine workspace
                           (a `ws_…` id from `vm tree`, e.g. one staged with
                           `vm workspace new --no-open`) instead of the detached pool.
          --wait           Block until the agent's process exits and pass its exit
                           code through (`exited code=<n>`; 1 for a signal). Ctrl-C
                           stops waiting only — the agent keeps running detached.
          --output         Wait for the agent to exit and print its whole terminal
                           output on stdout (the launch lines move to stderr).
          --timeout <s>    Requires --wait or --output. Give up waiting after this
                           many seconds (exit 1; the agent is not stopped).
                           Default: no limit.
          --new            Force a fresh pool machine.
          --size <4g|8g|16g|24g|32g|64g|MB>
                           Memory preset for a machine this call creates
                           (4g to 16g on Pro; 24g, 32g, and 64g need cmux Max).

        Examples:
          cmux vm agent --agent claude --sync -- "run the test suite and fix failures"
          cmux vm agent --agent codex --machine vivid-newt -- exec "summarize work/app"
          cmux vm agent --agent opencode --no-open --json -- "add a README"
          cmux vm agent --agent claude --machine vivid-newt --no-open --wait --output -- "fix the failing test"
        """
    }

    /// Non-interactive argv for an agent given the words after `--`. A bare prompt gets the
    /// agent's one-shot form; anything that starts with a flag or a known subcommand passes
    /// through verbatim so `-- exec …` / `-- --resume …` keep meaning what they say.
    static func vmAgentArgv(agent: String, args: [String]) -> [String]? {
        guard vmAgentNames.contains(agent), let first = args.first else { return nil }
        let passthroughSubcommands: [String: Set<String>] = [
            "claude": ["mcp", "config", "doctor", "update", "install", "auth", "setup-token", "plugin", "agents"],
            "codex": ["exec", "e", "login", "logout", "mcp", "apply", "resume", "completion", "debug", "sandbox", "cloud", "app-server", "features"],
            "opencode": ["run", "auth", "serve", "web", "models", "upgrade", "agent", "session", "export", "import", "github", "mcp", "acp"],
            "pi": ["config", "install", "uninstall", "update", "list", "login", "logout", "mcp"],
        ]
        if first.hasPrefix("-") || (passthroughSubcommands[agent] ?? []).contains(first) {
            return [agent] + args
        }
        let prompt = args.joined(separator: " ")
        switch agent {
        case "claude": return ["claude", "-p", prompt]
        case "codex": return ["codex", "exec", prompt]
        case "opencode": return ["opencode", "run", prompt]
        case "pi": return ["pi", "-p", prompt]
        default: return nil
        }
    }

    /// Normalizes the ergonomic provider-first aliases into the canonical
    /// `vm agent --agent <name> ...` argument shape. VM options are recognized
    /// until the first unrecognized token; the remainder is kept behind `--`
    /// so provider flags and subcommands cannot be mistaken for cmux options.
    static func vmAgentAliasArgs(_ rest: [String]) -> [String] {
        CmuxTuiRemoteRouting.vmAgentAliasArgs(rest)
    }

    /// The default terminal name for an agent run: the agent plus the start of its prompt.
    static func vmAgentTerminalName(agent: String, args: [String]) -> String {
        let prompt = args.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return agent }
        let clipped = prompt.count > 40 ? String(prompt.prefix(40)).trimmingCharacters(in: .whitespaces) + "…" : prompt
        return "\(agent): \(clipped)"
    }

    /// What the machine's cmux-tui session runs: a login shell so the persistent-home tool
    /// paths ($HOME/.npm-global, bun, uv) resolve even before .bashrc is sourced, then exec.
    ///
    /// Every path is relative to the session's own $HOME, never a literal /root: a cmux Cloud
    /// machine runs its sessions as the non-root work user, and older machines run them as
    /// root, so the home is whatever the daemon's user has. `workDirectory` is likewise the
    /// pushed directory relative to that home; if it is gone, the agent starts in the home
    /// rather than failing to launch.
    func vmAgentShellCommand(argv: [String], workDirectory: String? = nil) -> [String] {
        let joined = argv.map(shellQuote).joined(separator: " ")
        // Not `|| true`: a push reported this directory as the agent's cwd, so
        // starting in $HOME instead would run the agent against the wrong tree
        // while the JSON still claims it synced.
        let enter = workDirectory.map { "cd \(shellQuote($0)) || exit 1; " } ?? ""
        return [
            "bash", "-lc",
            "cd \"$HOME\"; \(enter)export PATH=\"$HOME/.npm-global/bin:$HOME/.bun/bin:$HOME/.local/bin:$PATH\"; exec \(joined)",
        ]
    }

    func runVMRouteCommand(rest: [String], client: SocketClient, jsonOutput: Bool) throws {
        if rest.contains("--help") || rest.contains("-h") {
            print(Self.vmRouteUsage)
            return
        }
        var cwdOption: String?
        var forceNew = false
        var provision = false
        var sizeOption: String?
        var index = 0
        while index < rest.count {
            let arg = rest[index]
            func takeValue() throws -> String {
                guard index + 1 < rest.count else {
                    throw CLIError(message: "\(arg) requires a value\n\n\(Self.vmRouteUsage)")
                }
                index += 1
                return rest[index]
            }
            switch arg {
            case "--cwd": cwdOption = try takeValue()
            case "--new": forceNew = true
            case "--provision": provision = true
            case "--size": sizeOption = try takeValue()
            case "--json": break
            default:
                throw CLIError(message: "Unknown option \(arg)\n\n\(Self.vmRouteUsage)")
            }
            index += 1
        }
        var memoryMb: Int?
        if let sizeOption {
            guard let parsed = Self.parseCloudVMSize(sizeOption) else {
                throw CLIError(message: "vm route: unknown size '\(sizeOption)'. Sizes: 4g, 8g, 16g on Pro (24g, 32g, and 64g need cmux Max), or memory in MB (at least 512).")
            }
            memoryMb = parsed
        }
        let workDirectory = cwdOption.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            ?? FileManager.default.currentDirectoryPath
        let selection = try selectVMForRun(
            machineOverride: nil,
            forceNew: forceNew,
            memoryMb: memoryMb,
            workDirectory: workDirectory,
            allowProvision: provision,
            client: client
        )
        if jsonOutput {
            var payload: [String: Any] = [
                "created": selection.created,
                "reason": selection.reason,
                "would_provision": selection.wouldProvision,
                "directory": workDirectory,
            ]
            payload["machine"] = selection.wouldProvision ? NSNull() : selection.id
            print(jsonString(payload))
            return
        }
        if selection.wouldProvision {
            print(String(
                format: String(localized: "cli.vm.route.wouldProvision", defaultValue: "No pool machine is free for %@ \u{2014} `cmux vm run` would provision a fresh one (add --provision to create it now)."),
                workDirectory
            ))
            return
        }
        print("machine=\(selection.id) created=\(selection.created)")
        print("reason: \(selection.reason)")
    }

    func runVMAgentCommand(rest: [String], client: SocketClient, jsonOutput: Bool) throws {
        if CmuxTuiRemoteRouting.vmAgentRequestsHelp(rest) {
            print(Self.vmAgentUsage)
            return
        }
        var flags: [String] = rest
        var agentArgs: [String] = []
        if let separator = rest.firstIndex(of: "--") {
            flags = Array(rest[..<separator])
            agentArgs = Array(rest[(separator + 1)...])
        }
        var agent: String?
        var machineOverride: String?
        var sync = false
        var cwdOption: String?
        var nameOption: String?
        var noOpen = false
        var focus: Bool?
        var remoteWorkspaceOption: String?
        var forceNew = false
        var sizeOption: String?
        var wait = false
        var wantOutput = false
        var waitTimeoutOption: String?
        var index = 0
        while index < flags.count {
            let arg = flags[index]
            func takeValue() throws -> String {
                guard index + 1 < flags.count else {
                    throw CLIError(message: "\(arg) requires a value\n\n\(Self.vmAgentUsage)")
                }
                index += 1
                return flags[index]
            }
            if let flag = try Self.openFocusFlag(in: flags, at: index, command: "vm agent") {
                focus = flag.focus
                index += flag.consumed
                continue
            }
            switch arg {
            case "--agent": agent = try takeValue().lowercased()
            case "--machine": machineOverride = try takeValue()
            case "--sync": sync = true
            case "--cwd": cwdOption = try takeValue()
            case "--name": nameOption = try takeValue()
            case "--no-open": noOpen = true
            case "--remote-workspace": remoteWorkspaceOption = try takeValue()
            case "--new": forceNew = true
            case "--size": sizeOption = try takeValue()
            case "--wait": wait = true
            case "--output":
                wait = true
                wantOutput = true
            case "--timeout": waitTimeoutOption = try takeValue()
            case "--json": break
            default:
                throw CLIError(message: "Unknown option \(arg)\n\n\(Self.vmAgentUsage)")
            }
            index += 1
        }
        guard let agent, Self.vmAgentNames.contains(agent) else {
            throw CLIError(message: "vm agent: --agent must be one of \(Self.vmAgentNames.joined(separator: ", "))\n\n\(Self.vmAgentUsage)")
        }
        guard let argv = Self.vmAgentArgv(agent: agent, args: agentArgs) else {
            throw CLIError(message: Self.vmAgentUsage)
        }
        var memoryMb: Int?
        if let sizeOption {
            guard let parsed = Self.parseCloudVMSize(sizeOption) else {
                throw CLIError(message: "vm agent: unknown size '\(sizeOption)'. Sizes: 4g, 8g, 16g on Pro (24g, 32g, and 64g need cmux Max), or memory in MB (at least 512).")
            }
            memoryMb = parsed
        }
        var waitTimeoutSeconds = 0
        if let waitTimeoutOption {
            guard wait else {
                throw CLIError(message: "vm agent: --timeout belongs to --wait\n\n\(Self.vmAgentUsage)")
            }
            guard let parsed = Int(waitTimeoutOption), parsed >= 0 else {
                throw CLIError(message: "vm agent: --timeout must be a whole number of seconds (0 = no limit; got '\(waitTimeoutOption)')\n\n\(Self.vmAgentUsage)")
            }
            waitTimeoutSeconds = parsed
        }
        let workDirectory = cwdOption.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            ?? FileManager.default.currentDirectoryPath

        if sync {
            // Help stays readable; refuse the transfer before VM selection.
            try Self.throwIfFileTransferIsManagedOff()
        }

        let selection = try selectVMForRun(
            machineOverride: machineOverride,
            forceNew: forceNew,
            memoryMb: memoryMb,
            workDirectory: workDirectory,
            client: client
        )
        cliWriteStderr("[cmux vm agent] \(selection.id) (\(selection.reason))\n")
        Self.saveVMRunBinding(workKey: Self.vmRunWorkKey(forDirectory: workDirectory), machine: selection.id)

        var syncedRemoteDir: String?
        if sync {
            let basename = (workDirectory as NSString).lastPathComponent
            let remoteDir = "work/\(basename)"
            try runVMPushCommand(
                rest: [selection.id, workDirectory, remoteDir],
                client: client,
                jsonOutput: false,
                quiet: true
            )
            syncedRemoteDir = remoteDir
        }
        // Reported, not requested: the daemon starts the terminal in its own home and the
        // command cd's from there, so the CLI never has to know which user owns the machine.
        let remoteCwd = syncedRemoteDir.map { "~/\($0)" } ?? "~"

        let name = nameOption ?? Self.vmAgentTerminalName(agent: agent, args: agentArgs)
        // The agent is a terminal resource on the machine (`surface.new_terminal`): it lives
        // in the machine's cmux-tui session, shows up in `cmux vm tree`, and opens locally as a
        // pane unless --no-open.
        var params: [String: Any] = [
            "machine": selection.id,
            "command": vmAgentShellCommand(argv: argv, workDirectory: syncedRemoteDir),
            "name": name,
            "open": !noOpen,
            "focus": focus ?? Self.defaultFocusForUserOpen(),
        ]
        // --remote-workspace: land the agent's terminal in a staged machine
        // workspace (from `vm workspace new --no-open` or `vm tree`), so it joins
        // that group instead of the detached pool.
        if let remoteWorkspaceOption, !remoteWorkspaceOption.isEmpty {
            params["remote_workspace_id"] = remoteWorkspaceOption
        }
        // The pane opens in the caller's own workspace when run inside cmux, not in
        // whichever workspace happens to be selected. The server rejects an unknown
        // workspace before it creates anything, so a stale CMUX_WORKSPACE_ID (the tab
        // moved or its workspace closed) retries once in the selected workspace.
        var callerParams = params
        if !noOpen,
           let callerWorkspace = try? normalizeWorkspaceHandle(ProcessInfo.processInfo.environment["CMUX_WORKSPACE_ID"], client: client) {
            callerParams["workspace_id"] = callerWorkspace
        }
        let response: [String: Any]
        do {
            response = try client.sendV2(method: "surface.new_terminal", params: callerParams, responseTimeout: 240)
        } catch let error as CLIError where error.v2Code == "invalid_params" && callerParams["workspace_id"] != nil {
            response = try client.sendV2(method: "surface.new_terminal", params: params, responseTimeout: 240)
        }
        let terminalId = (response["terminal_id"] as? String) ?? "?"
        let workspaceId = (response["remote_workspace_id"] as? String) ?? "?"
        let surfaceId = (response["surface_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let reattach = "cmux vm open \(selection.id)/\(workspaceId)/\(terminalId)"
        var payload: [String: Any] = [
            "machine": selection.id,
            "created": selection.created,
            "reason": selection.reason,
            "agent": agent,
            "command": argv,
            "name": name,
            "terminal_id": terminalId,
            "workspace_id": workspaceId,
            "cwd": remoteCwd,
            "reattach": reattach,
        ]
        if let surfaceId { payload["surface_id"] = surfaceId }
        if let syncedRemoteDir { payload["synced_to"] = syncedRemoteDir }
        let startedLine = String(
            format: String(localized: "cli.vm.agent.started", defaultValue: "Started %1$@ on %2$@ \u{2014} terminal %3$@ in workspace %4$@ (detached: it keeps running if the pane closes)."),
            agent, selection.id, terminalId, workspaceId
        )
        let reattachLine = String(
            format: String(localized: "cli.vm.agent.reattach", defaultValue: "Reattach: cmux vm open %1$@/%2$@/%3$@"),
            selection.id, workspaceId, terminalId
        )

        guard wait else {
            if jsonOutput {
                print(jsonString(payload))
                return
            }
            print(startedLine)
            print(reattachLine)
            if let surfaceId {
                print("OK surface=\(surfaceId) terminal=\(terminalId) workspace=\(workspaceId)")
            }
            return
        }

        // --wait: the launch report moves to stderr so stdout carries only the agent's
        // output (--output) or the exit line; the JSON form is one object at the end.
        guard terminalId != "?" else {
            throw CLIError(message: "vm agent: the app did not return a terminal id for the agent, so there is nothing to wait on. It may still be running; check `cmux vm tree \(selection.id)`.")
        }
        if !jsonOutput {
            cliWriteStderr(startedLine + "\n")
        }
        cliWriteStderr(String(
            format: String(localized: "cli.vm.agent.waiting", defaultValue: "Waiting for %1$@ to finish (Ctrl-C stops waiting; the agent keeps running — %2$@).\n"),
            terminalId, reattach
        ))
        let waitStarted = Date()
        let exit = try waitForVMTerminalExit(
            machine: selection.id,
            terminalID: terminalId,
            timeoutSeconds: waitTimeoutSeconds,
            client: client
        )
        let waited = Int(Date().timeIntervalSince(waitStarted).rounded())
        var outputText: String?
        if wantOutput {
            outputText = try readVMTerminalOutput(machine: selection.id, terminalID: terminalId, client: client)
        }
        if jsonOutput {
            payload["exited"] = exit != nil
            payload["exit"] = exit?["outcome"] ?? NSNull()
            payload["waited_seconds"] = waited
            if let outputText { payload["output"] = outputText }
            print(jsonString(payload))
        } else {
            if let outputText, !outputText.isEmpty {
                print(outputText, terminator: outputText.hasSuffix("\n") ? "" : "\n")
            }
            if let exit {
                let summary = Self.vmTerminalExitSummary(exit)
                if wantOutput {
                    cliWriteStderr(summary + "\n")
                } else {
                    print(summary)
                }
            }
        }
        guard let exit else {
            throw CLIError(message: "\(agent) on \(selection.id) is still running after \(waited)s (not stopped). Reattach: \(reattach) — or keep waiting: cmux vm terminal wait-exit \(selection.id) \(terminalId) --timeout 3600", exitCode: 1)
        }
        let code = Self.vmTerminalExitCode(exit)
        if code != 0 {
            throw CLIError(message: "exit \(code)", exitCode: code)
        }
    }

    // MARK: - until-done helpers (shared by `vm agent --wait` and `vm dev`)

    /// One `vm.terminal_wait_exit` round trip never exceeds this, so a long agent run is
    /// many short waits and no single socket call can time out on it.
    static let vmAgentWaitSliceMs = 30_000

    /// Blocks until the terminal's process exits and returns the `vm.terminal_wait_exit`
    /// result, or nil when `timeoutSeconds` (> 0) elapsed first. Errors from the socket
    /// (machine asleep, terminal gone) propagate.
    func waitForVMTerminalExit(machine: String, terminalID: String, timeoutSeconds: Int, client: SocketClient) throws -> [String: Any]? {
        let deadline = timeoutSeconds > 0 ? Date().addingTimeInterval(TimeInterval(timeoutSeconds)) : nil
        while true {
            var sliceMs = Self.vmAgentWaitSliceMs
            if let deadline {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return nil }
                sliceMs = min(sliceMs, max(1_000, Int(remaining * 1000)))
            }
            let response = try client.sendV2(
                method: "vm.terminal_wait_exit",
                params: ["id": machine, "terminal_id": terminalID, "timeout_ms": sliceMs],
                responseTimeout: TimeInterval(sliceMs / 1000 + 20)
            )
            if (response["state"] as? String) == "exited" {
                return response
            }
        }
    }

    /// The terminal's whole retained output: `vm.terminal_output` paged by `next_offset`
    /// until the daemon reports `complete`.
    func readVMTerminalOutput(machine: String, terminalID: String, client: SocketClient, after initialOffset: Int = 0, maxBytes: Int? = nil) throws -> String {
        var text = ""
        var after = initialOffset
        var pages = 0
        while true {
            var params: [String: Any] = ["id": machine, "terminal_id": terminalID, "after": after]
            if let maxBytes { params["max_bytes"] = maxBytes }
            let response = try client.sendV2(
                method: "vm.terminal_output",
                params: params,
                responseTimeout: 120
            )
            text += (response["text"] as? String) ?? ""
            let next = (response["next_offset"] as? Int) ?? (response["next_offset"] as? String).flatMap(Int.init)
            guard let complete = response["complete"] as? Bool else {
                throw CLIError(message: String(localized: "cli.vm.output.invalidPage", defaultValue: "The machine returned an invalid output page. Reconnect and retry."))
            }
            pages += 1
            if complete { return text }
            guard let next, next > after, pages < 4096 else {
                throw CLIError(message: String(localized: "cli.vm.output.incomplete", defaultValue: "The machine's output could not be read completely. Reconnect and retry."))
            }
            after = next
        }
    }

    /// The exit status to pass through for a `vm.terminal_wait_exit` result: the process's
    /// own code for a normal exit (clamped to 1…255 when out of range), 1 for a signal or
    /// an unknown outcome.
    static func vmTerminalExitCode(_ response: [String: Any]) -> Int32 {
        let outcome = (response["outcome"] as? [String: Any]) ?? [:]
        guard (outcome["kind"] as? String) == "exit" else { return 1 }
        let code = (outcome["code"] as? Int) ?? 1
        if code == 0 { return 0 }
        return Int32((1...255).contains(code) ? code : 1)
    }
}


/// Removes a push's local temp files when a signal ends the CLI mid-transfer (Ctrl-C, a
/// stop's SIGTERM, a hang-up), where `defer` never runs. The paths are C strings allocated
/// before the handlers go in, so the handler only calls `unlink`, `rmdir`, `signal`, `raise`
/// and the handler it replaced (all async-signal-safe): a handler that was there before
/// (`vm push --watch` ends with `_exit(0)` on Ctrl-C) still runs after the cleanup, else the
/// signal's default action ends the process with its usual status. An ignored signal stays
/// ignored. `uninstall()` restores the previous handlers and frees the paths. One push runs
/// at a time per process.
struct VMPushSignalCleanup {
    typealias Handler = @convention(c) (Int32) -> Void

    static let signals: [Int32] = [SIGINT, SIGTERM, SIGHUP]
    nonisolated(unsafe) static var paths: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    nonisolated(unsafe) static var fileCount: Int = 0
    nonisolated(unsafe) static var directory: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) static var chainedINT: Handler?
    nonisolated(unsafe) static var chainedTERM: Handler?
    nonisolated(unsafe) static var chainedHUP: Handler?

    private var previous: [Int32: sigaction] = [:]

    /// The handler a previous `sigaction` held, nil for SIG_DFL (0) and SIG_IGN (1).
    private static func installedHandler(_ action: sigaction) -> Handler? {
        guard let handler = action.__sigaction_u.__sa_handler, unsafeBitCast(handler, to: Int.self) > 1 else { return nil }
        return handler
    }

    private static func isIgnored(_ action: sigaction) -> Bool {
        guard let handler = action.__sigaction_u.__sa_handler else { return false }
        return unsafeBitCast(handler, to: Int.self) == 1
    }

    static func install(directory: URL, files: [String]) -> VMPushSignalCleanup {
        let list = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: max(1, files.count))
        for (index, name) in files.enumerated() { list[index] = strdup(directory.appendingPathComponent(name).path) }
        paths = list
        fileCount = files.count
        Self.directory = strdup(directory.path)
        var cleanup = VMPushSignalCleanup()
        for sig in signals {
            var old = sigaction()
            guard sigaction(sig, nil, &old) == 0, !isIgnored(old) else { continue }
            switch sig {
            case SIGINT: chainedINT = installedHandler(old)
            case SIGTERM: chainedTERM = installedHandler(old)
            default: chainedHUP = installedHandler(old)
            }
            var action = sigaction()
            action.__sigaction_u.__sa_handler = { sig in
                if let list = VMPushSignalCleanup.paths {
                    for index in 0..<VMPushSignalCleanup.fileCount { if let path = list[index] { unlink(path) } }
                }
                if let dir = VMPushSignalCleanup.directory { rmdir(dir) }
                let chained: Handler?
                switch sig {
                case SIGINT: chained = VMPushSignalCleanup.chainedINT
                case SIGTERM: chained = VMPushSignalCleanup.chainedTERM
                default: chained = VMPushSignalCleanup.chainedHUP
                }
                if let chained {
                    chained(sig)
                    return
                }
                signal(sig, SIG_DFL)
                raise(sig)
            }
            sigemptyset(&action.sa_mask)
            action.sa_flags = 0
            if sigaction(sig, &action, nil) == 0 { cleanup.previous[sig] = old }
        }
        return cleanup
    }

    func uninstall() {
        for (sig, old) in previous {
            var restored = old
            sigaction(sig, &restored, nil)
        }
        let list = Self.paths, count = Self.fileCount, dir = Self.directory
        Self.paths = nil
        Self.fileCount = 0
        Self.directory = nil
        Self.chainedINT = nil
        Self.chainedTERM = nil
        Self.chainedHUP = nil
        if let list {
            for index in 0..<count { free(list[index]) }
            list.deallocate()
        }
        free(dir)
    }
}
