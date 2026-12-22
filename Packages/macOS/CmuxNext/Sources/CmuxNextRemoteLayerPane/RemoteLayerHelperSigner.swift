public import CmuxNextControl
public import Darwin
import Foundation
import Security

/// Who signed a helper's code, read from its code signature: what the list of helpers the person added keys on
/// (PROTOCOL.md, "Which helpers cmux shows"). cmux reads it from the file before it starts a helper, and again from
/// the running process (a started helper's pid, an attached helper's socket), so code swapped between the two is
/// caught.
public nonisolated struct RemoteLayerHelperSigner: Sendable, Equatable, Codable {
    /// The signing identifier: an app's bundle id, or the name the linker gave a bare executable.
    public var identifier: String
    /// The developer team, only when an Apple-issued certificate carries it (Developer ID, App Store, Apple
    /// Development). Nil for code signed ad hoc: built on this Mac, by no registered developer.
    public var teamID: String?
    /// The code directory hash, in hex: this one build (of a universal file, the architecture macOS reads first).
    public var cdhash: String
    /// Every build the code holds: a universal file's, one per architecture (the kernel picks the one that runs); a
    /// thin file's or a running process's, ``cdhash`` alone.
    public var cdhashes: [String]
    /// The code on disk: the app bundle or the executable.
    public var path: String
    /// The developer's name on the team's certificate ("Jane Doe"); nil without a team.
    public var developer: String?

    public init(identifier: String, teamID: String?, cdhash: String, path: String, developer: String? = nil, cdhashes: [String]? = nil) {
        self.identifier = identifier
        self.teamID = teamID
        self.cdhash = cdhash
        self.cdhashes = cdhashes ?? [cdhash]
        self.path = path
        self.developer = developer
    }

    /// Built on this Mac (signed ad hoc): each build is code of its own, so the person's yes holds for one build.
    public var builtHere: Bool { teamID == nil }
}

/// Why cmux does not show a helper's code.
public nonisolated enum RemoteLayerSignatureProblem: Error, Equatable, Sendable, CustomStringConvertible {
    /// No code signature. `codesign --sign - PATH` signs it on this Mac.
    case unsigned(String)
    /// The signature does not match the code (it changed after it was signed), or cannot be read.
    case invalid(String)
    /// A script: its process is the interpreter, whose signature says nothing of the script.
    case script(String)
    /// The process is gone.
    case gone

    public var description: String {
        switch self {
        case .unsigned(let path): "\(path) is not signed (codesign --sign - signs it on this Mac)"
        case .invalid(let path): "the signature of \(path) does not match its code"
        case .script(let path): "\(path) is a script; a helper must be an app or an executable"
        case .gone: "the helper's process is gone"
        }
    }
}

/// Code read for its signer, with the one check cmux trusts: whether it satisfies a code requirement. For a running
/// process the check is the kernel's view of the code that runs, not the file it came from.
nonisolated struct RemoteLayerCode {
    var signer: RemoteLayerHelperSigner
    /// It runs with the hardened runtime, so dyld ignores `DYLD_INSERT_LIBRARIES`: a running process by the kernel's
    /// status word for it, a file by its signature's flags (true when neither could be read).
    var hardenedRuntime: Bool
    /// Only code its signer vouches for runs in it: macOS checks each library as it loads (library validation, with the
    /// hardened runtime: one signed by the same team, or Apple's; for code signed on this Mac, Apple's alone), and no
    /// debugger may attach to it. The check of a running process covers its executable alone; this is what makes
    /// that the whole of what runs. A file by what its signature asks for; a running process by that and the kernel's
    /// status word for it, both (false when either could not be read). A helper without it is asked about each time it
    /// starts (``RemoteLayerHelperLauncher/Failure/notSealed(_:)``).
    var sealed: Bool
    /// What the code asks to use of cmux itself: `CMUXHelperAccess` (`see` or `control`) in the Info.plist its
    /// signature covers (an app's, or the one embedded in a bare executable); nil when it asks for nothing. The
    /// card shows it, and the person's Add grants it.
    var statedAccess: ControlHelperAccess?
    /// The signed helper opts into a process that stays alive without a pane.
    var background = false
    var invalidAccessDeclaration = false
    private let check: (SecRequirement) -> Bool
    private let checkFiles: () -> Bool

    /// `CS_RUNTIME` in the kernel's status word for a process (XNU's `cs_blobs.h`), and `kSecCodeSignatureRuntime` in a
    /// signature's flags: the same bit.
    static let runtimeFlag: UInt32 = 0x0001_0000
    /// `CS_REQUIRE_LV` (the signature asks for library validation) and `CS_FORCED_LV` (the hardened runtime imposes it)
    /// in a process's status word: either, and the kernel checks every library the process maps.
    static let libraryValidationFlags: UInt32 = 0x0000_2000 | 0x0000_0010
    /// `CS_GET_TASK_ALLOW` (a debugger may attach) and `CS_DEBUGGED` (one has, and the process may run unsigned code).
    static let debuggableFlags: UInt32 = 0x0000_0004 | 0x1000_0000

    /// Whether a process's status word `flags` keeps it to code its signer vouches for (``sealed``). Not alone: a
    /// process may set `CS_REQUIRE_LV` on itself (`csops`'s `CS_OPS_SET_STATUS`) after it has loaded other code, so a
    /// running process is sealed only when its signature asks for it too (``seals(signatureFlags:entitlements:platform:)``).
    static func seals(status flags: UInt32) -> Bool {
        flags & runtimeFlag != 0 && flags & libraryValidationFlags != 0 && flags & debuggableFlags == 0
    }

    /// Whether code is Apple's own platform code: a platform identifier in its signature, and Apple's anchor
    /// (`anchoredByApple`, checked only then). The identifier alone is a byte any signature can carry.
    static func isPlatform(identifier: Int?, anchoredByApple: () -> Bool) -> Bool {
        (identifier ?? 0) != 0 && anchoredByApple()
    }

    /// Whether a file's signature asks for what ``seals(status:)`` reads from its process: the hardened runtime
    /// (library validation, which it brings), without the entitlements that turn library validation off or let a
    /// debugger attach. Apple's own platform code (`platform`) the kernel runs that way whatever its flags say.
    static func seals(signatureFlags flags: UInt32, entitlements: [String: Any], platform: Bool = false) -> Bool {
        if platform { return true }
        let off = ["com.apple.security.cs.disable-library-validation", "com.apple.security.get-task-allow"]
        return flags & runtimeFlag != 0 && !off.contains { entitlements[$0] as? Bool == true }
    }

    /// Whether the code satisfies `requirement` (code requirement language); false for one that does not parse.
    func satisfies(_ requirement: String) -> Bool {
        RemoteLayerCode.requirement(requirement).map(check) ?? false
    }

    /// Whether its files on disk are all as its signature seals them, strictly: an app's resources and the code nested
    /// in it (its frameworks, its helpers) as well as its executable, which must still be the build read. The check of
    /// a running process covers its executable alone: a copy of an app with a framework swapped for other code runs
    /// with the app's signature, and where library validation is off (cmux's own Release and Nightly builds turn it
    /// off), that code runs in it (PROTOCOL.md, "Which helpers cmux shows"). Hashes every file: off the main thread.
    func filesAreIntact() -> Bool {
        checkFiles()
    }

    /// The code at `path`, an executable or an app bundle, checked against its signature.
    static func file(_ path: String) -> Result<RemoteLayerCode, RemoteLayerSignatureProblem> {
        if isScript(path) { return .failure(.script(path)) }
        let url = URL(fileURLWithPath: path)
        var made: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &made) == errSecSuccess, let code = made else {
            return .failure(.invalid(path))
        }
        // concurrency-allow: hashes the file; only the launcher's and `check(path:)`'s @concurrent paths call this.
        let status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
        if status == errSecCSUnsigned { return .failure(.unsigned(path)) }
        guard status == errSecSuccess else { return .failure(.invalid(path)) }
        // concurrency-allow: the same @concurrent callers; the file's hashes were read just above.
        let result = read(code, path: path, onDisk: code) { SecStaticCodeCheckValidity(code, [], $0) == errSecSuccess }
        guard case .success(var file) = result, file.signer.builtHere else { return result }
        // A universal file holds a build per architecture, and the kernel picks the one that runs, not always the one
        // read above: the person's yes covers each of the file's builds.
        guard let builds = builds(of: url, identifier: file.signer.identifier) else { return .failure(.invalid(path)) }
        if !builds.isEmpty { file.signer.cdhashes = builds }
        return .success(file)
    }

    /// Running process `pid`: a helper cmux started, whose pid is not handed out again before cmux reaps it.
    static func process(_ pid: pid_t) -> Result<RemoteLayerCode, RemoteLayerSignatureProblem> {
        guest([kSecGuestAttributePid as String: NSNumber(value: pid)])
    }

    /// The process an audit token names: the one listening on an attached helper's socket.
    static func process(auditToken: audit_token_t) -> Result<RemoteLayerCode, RemoteLayerSignatureProblem> {
        var token = auditToken
        return guest([kSecGuestAttributeAudit as String: Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)])
    }

    private static func guest(_ attributes: [String: Any]) -> Result<RemoteLayerCode, RemoteLayerSignatureProblem> {
        var made: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &made) == errSecSuccess, let guest = made else {
            return .failure(.gone)
        }
        var onDisk: SecStaticCode?
        var url: CFURL?
        if SecCodeCopyStaticCode(guest, [], &onDisk) == errSecSuccess, let onDisk { SecCodeCopyPath(onDisk, [], &url) }
        let path = (url as URL?)?.path ?? ""
        let status = SecCodeCheckValidity(guest, [], nil)
        if status == errSecCSUnsigned { return .failure(.unsigned(path)) }
        guard status == errSecSuccess else { return .failure(.invalid(path)) }
        // A SecCode is a SecStaticCode to the signing information call, which then reads the running code's (and with
        // the dynamic flag, the kernel's status word for it).
        return read(unsafeBitCast(guest, to: SecStaticCode.self), path: path, onDisk: onDisk, running: true) {
            SecCodeCheckValidity(guest, [], $0) == errSecSuccess
        }
    }

    /// The signer `code` claims, each part confirmed by `check`: the identifier, and the team only when an
    /// Apple-issued leaf certificate carries it. `onDisk`: its files, for ``filesAreIntact()``. `running`: `code` is a
    /// process.
    private static func read(_ code: SecStaticCode, path: String, onDisk: SecStaticCode?, running: Bool = false,
                             check: @escaping (SecRequirement) -> Bool) -> Result<RemoteLayerCode, RemoteLayerSignatureProblem> {
        var info: CFDictionary?
        // A process's signature's entitlements too: whether it is sealed reads them (``sealed``).
        let wanted = kSecCSSigningInformation | kSecCSRequirementInformation | (running ? kSecCSDynamicInformation : 0)
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: wanted), &info) == errSecSuccess,
              let fields = info as NSDictionary?,
              let identifier = fields.object(forKey: kSecCodeInfoIdentifier) as? String, isPlain(identifier),
              let cdhash = hex(fields.object(forKey: kSecCodeInfoUnique) as? Data) else {
            return .failure(.invalid(path))
        }
        let build = "identifier \"\(identifier)\" and cdhash H\"\(cdhash)\""
        guard requirement(build).map(check) == true else { return .failure(.invalid(path)) }
        var team: String?
        if let claimed = fields.object(forKey: kSecCodeInfoTeamIdentifier) as? String, isTeam(claimed),
           requirement("anchor apple generic and certificate leaf[subject.OU] = \"\(claimed)\"").map(check) == true {
            team = claimed
        }
        let signer = RemoteLayerHelperSigner(identifier: identifier, teamID: team, cdhash: cdhash, path: path,
                                             developer: team == nil ? nil : developerName(fields))
        // A process's: the kernel's status word for it. A file's: its signature's flags. None read: as hardened, so
        // own code's files are checked, and not sealed, so an added helper is asked about.
        let status = (fields.object(forKey: kSecCodeInfoStatus) as? NSNumber)?.uint32Value
        let signatureFlags = (fields.object(forKey: kSecCodeInfoFlags) as? NSNumber)?.uint32Value
        let flags = running ? status : signatureFlags
        let entitlements = fields.object(forKey: kSecCodeInfoEntitlementsDict) as? [String: Any] ?? [:]
        let platform = isPlatform(identifier: (fields.object(forKey: kSecCodeInfoPlatformIdentifier) as? NSNumber)?.intValue) {
            requirement("anchor apple").map(check) == true
        }
        // What the signature asks for (its flags and entitlements, bound to the build confirmed below), and for a
        // process what the kernel holds it to as well: a status word a process tightened itself does not seal it.
        let asked = signatureFlags.map { seals(signatureFlags: $0, entitlements: entitlements, platform: platform) } ?? false
        let sealed = asked && (!running || status.map(seals(status:)) == true)
        let checkFiles = {
            guard let onDisk, let sameBuild = requirement(build) else { return false }
            let strict = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
            // concurrency-allow: hashes the code's files; only cmux's own code's checks call it, on the launcher's and
            // the checks' @concurrent paths and an embedded cmux's check of who connects, off the main thread.
            return SecStaticCodeCheckValidity(onDisk, strict, sameBuild) == errSecSuccess
        }
        let plist = fields.object(forKey: kSecCodeInfoPList) as? [String: Any] ?? [:]
        let declaration = plist[accessKey]
        let stated = (declaration as? String).flatMap(ControlHelperAccess.init(rawValue:))
        let background = (plist[backgroundKey] as? Bool) ?? false
        return .success(RemoteLayerCode(signer: signer, hardenedRuntime: flags.map { $0 & runtimeFlag != 0 } ?? true, sealed: sealed,
                                        statedAccess: stated, background: background,
                                        invalidAccessDeclaration: declaration != nil && stated == nil,
                                        check: check, checkFiles: checkFiles))
    }

    /// The name on the leaf certificate: "Developer ID Application: Jane Doe (TEAM)" reads "Jane Doe".
    private static func developerName(_ fields: NSDictionary) -> String? {
        guard let certificates = fields.object(forKey: kSecCodeInfoCertificates) as? [SecCertificate], let leaf = certificates.first,
              let summary = SecCertificateCopySubjectSummary(leaf) as String? else { return nil }
        var name = summary.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? summary
        if name.hasSuffix(")"), let open = name.lastIndex(of: "(") { name = name[..<open].trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? nil : name
    }

    /// The Info.plist key a helper states its access with.
    static let accessKey = "CMUXHelperAccess"
    static let backgroundKey = "CMUXHelperBackground"

    static func requirement(_ text: String) -> SecRequirement? {
        var made: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &made) == errSecSuccess ? made : nil
    }

    /// Letters, digits, `.`, `-` and `_`: nothing that could end a quoted string in a requirement.
    static func isPlain(_ identifier: String) -> Bool {
        !identifier.isEmpty && identifier.count <= 255
            && identifier.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    static func isTeam(_ team: String) -> Bool {
        (1...20).contains(team.count) && team.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.uppercaseLetters.contains($0) || CharacterSet.decimalDigits.contains($0)) }
    }

    /// A file that starts with `#!`.
    private static func isScript(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 2)) == Data("#!".utf8)
    }
}
