import Foundation

/// A Screen Sharing card: the machine's name, whether it answers, and Open, which starts macOS Screen
/// Sharing to it with the person's own saved connection.
public struct ChatCardScreen: Sendable, Hashable {
    /// The machine's name as the person knows it (`cmux-lawrence-2`): an SSH host alias, a tailnet name or a
    /// Bonjour name. Letters, digits, `.`, `_` and `-`.
    public var machine: String
    /// Where Screen Sharing connects (`cmuxs-macbook-pro-2`, `100.94.9.119`), when the name is not itself the
    /// address; no scheme, user or port.
    public var address: String?
    /// One short line under the name ("Icon Composer is open").
    public var note: String?

    /// A card for `machine`.
    public init(machine: String, address: String? = nil, note: String? = nil) {
        self.machine = machine
        self.address = address
        self.note = note
    }

    /// The host Screen Sharing opens: the address, else the machine's name.
    public var host: String { address ?? machine }

    /// The `vnc://` link that opens Screen Sharing to ``host``.
    public var url: URL? { URL(string: "vnc://" + host) }

    /// Screen Sharing's link line, with the note after a middle dot.
    public var markdown: String {
        "Screen Sharing: [\(machine)](vnc://\(host))" + (note.map { " · " + $0 } ?? "")
    }

    static func read(_ fields: ChatCardFields) -> Result<ChatCardScreen, ChatCardRefusal> {
        do throws(ChatCardRefusal) {
            let machine = try fields.required("machine", max: 63)
            guard ChatCardFields.plain(machine, extra: "._-") else { return .failure(.field("machine")) }
            let address = try fields.line("address", max: 253)
            if let address, !ChatCardFields.plain(address, extra: ".-:") { return .failure(.field("address")) }
            return .success(ChatCardScreen(machine: machine, address: address, note: try fields.line("note", max: 140)))
        } catch {
            return .failure(error)
        }
    }
}
