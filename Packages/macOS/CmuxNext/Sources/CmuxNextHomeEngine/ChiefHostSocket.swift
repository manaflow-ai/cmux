import Darwin
import Foundation

/// Where a Chief host socket, or a link to the app's sockets under a Chief home (``ChiefAppLinks``), is reached: the
/// one rule for the host (optchat-host `short_socket.rs`) and every client (cmux-tui
/// `cmux_unix_socket::chief_host_socket`, cmux-home-rules `chief_home::acpmux::socket_link`, this app). A socket name that fits 103 bytes is used as it
/// is. A longer one (a long Chief home: a capture lease home, a long user name or bundle id) is bound by the host at
/// `/tmp/optchat-<uid>/<fnv1a64 of the name's UTF-8 bytes, 16 lower-case hex>.sock`, so a client connects there.
///
/// Pass the name exactly as the host was given its home (`--mux-home`, ``ChiefHome/muxHome``), not a canonical path:
/// the alias is a pure function of those bytes and the uid. A client checks what it reaches (``isOwnSocket(_:)``): the
/// alias is in `/tmp`, where another user could put a socket at the name if a cleaner removed the host's folder.
nonisolated enum ChiefHostSocket {
    /// The longest socket path every platform binds, without the trailing NUL (macOS's 104-byte `sun_path` less
    /// its NUL).
    static let maxPathBytes = 103

    /// The name of the brain host's tools socket under `muxHome`: what `CMUX_TUI_CHIEF_TOOLS_SOCKET` carries (the
    /// daemon finds the home from it and applies ``path(_:)`` itself when it connects).
    static func toolsSocketName(muxHome: URL) -> String {
        muxHome.appendingPathComponent("optchat/tools.sock").path
    }

    /// Whether `path` is a Unix socket (not a symlink) that belongs to this user: checked before a client connects.
    static func isOwnSocket(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == getuid()
    }

    /// Makes the alias folder of `path` ready before a link or socket goes there (optchat-host
    /// `short_socket::prepare`): true at once for a path that is not an alias; else `/tmp/optchat-<uid>` exists as a
    /// folder (not a symlink) of this user with mode 0700. False when another user could reach it: nothing is put there.
    static func prepareAliasDirectory(for path: String, uid: uid_t = getuid()) -> Bool {
        let folder = "/tmp/optchat-\(uid)"
        guard (path as NSString).deletingLastPathComponent == folder else { return true }
        if mkdir(folder, 0o700) != 0, errno != EEXIST { return false }
        var info = stat()
        guard lstat(folder, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == uid && info.st_mode & 0o077 == 0
    }

    /// Where the socket named `name` is reached: `name` when it fits, else the host's alias.
    static func path(_ name: String, uid: uid_t = getuid()) -> String {
        let bytes = Array(name.utf8)
        guard bytes.count > maxPathBytes else { return name }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return "/tmp/optchat-\(uid)/\(String(repeating: "0", count: 16 - hex.count))\(hex).sock"
    }
}
