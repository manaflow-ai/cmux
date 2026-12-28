/// The kind of new device the "Set up a new device" way shows the line for.
public nonisolated enum AddDevicePlatform: String, CaseIterable, Equatable, Sendable {
    /// A Mac or a Linux computer (one shell line).
    case macOrLinux
    case windows
    /// An iPhone: no line; the phone signs in and asks to connect.
    case phone

    /// The line to run on the new computer: install cmux, then show its pairing code and words.
    /// Nil for a phone.
    public var setupLine: String? {
        switch self {
        case .macOrLinux:
            Self.pinnedInstall(then: "~/.cmux/bin/cmux server pair")
        case .windows:
            "irm https://cmux.com/tui/install-static.ps1 | iex; cmux server pair"
        case .phone:
            nil
        }
    }

    /// The sha256 of `web/public/tui/install-static.sh`, served unchanged forever at
    /// `https://cmux.com/tui/install-static/<sha256>.sh`. `cmux-tui/scripts/install-static-pin.py --write`
    /// sets it; its check (tests/test_tui_install_pin.py) fails when it differs from the script.
    public static let installStaticSHA256 = "6d5f725bf2d1f38df87996f4660bf7e4561aad2a21ad21e2752fa218e03a83a6"

    /// Installs cmux from the immutable script, run only after it matches ``installStaticSHA256``
    /// (cmuxterm-hq docs/design/linux-signed-packages.md, section 4): saved in a fresh `mktemp -d`
    /// directory (only this user can open it, so the checked file is the one run), checked with
    /// `sha256sum` or, where there is none, `shasum -a 256`; `-c -` because a Mac's own `sha256sum`
    /// does not read stdin without the `-`. `then` runs only when the install succeeded. Never `curl | sh` of a
    /// moving URL. A Mac asks for the current cmux app's build: the script's default there is the classic
    /// build of `main`, which has no `cmux server pair`. `--with-acpmux`: pairing joins the new computer to the
    /// team with acpmux, so without it the computer is approved and nothing can reach it.
    public static func pinnedInstall(then next: String) -> String {
        let url = "https://cmux.com/tui/install-static/\(installStaticSHA256).sh"
        return "(d=\"$(mktemp -d)\" && curl -fsSL \(url) -o \"$d/install.sh\""
            + " && echo \"\(installStaticSHA256)  $d/install.sh\" | $(command -v sha256sum || echo shasum -a 256) -c -"
            + " && sh \"$d/install.sh\" --with-acpmux $([ \"$(uname)\" = Darwin ] && echo --nightly); s=$?; rm -rf \"$d\"; exit \"$s\") && \(next)"
    }
}
