import Foundation
#if canImport(os)
import os
#endif

/// Each Mac's Agent Chats list as it was last read, so the list opened again shows its rows at
/// once (with a refresh under way) instead of a spinner on every open (the user, 2026-11-09:
/// "never show an empty UI for data that exists but is still loading"). A few Macs, the pages
/// loaded so far with the cursor after them; sign-out forgets it (``removeAll()``).
///
/// Across a relaunch too (Aziz, 2026-12-11: "disk copy across relaunches"): with a `directory`,
/// the signed-in account's lists are kept in one file there (`<account>.json`, each Mac's newest
/// ``diskRows`` chats) and read when the account opens (``open(account:)``). Rows read from disk
/// say so (``isFromDisk(_:)``) until the Mac's first page of this run replaces them: a chat
/// deleted while the app was closed is then gone. A page's cursor is never kept (it is one
/// connection's), another account reads none of it, and sign-out deletes the folder.
@MainActor
public final class AgentChatsMemory {
    public static let shared = AgentChatsMemory(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("agent-chats-lists", isDirectory: true))

    /// Chats of a Mac kept on disk: two screens' worth and the rows a search of recent work finds.
    public static let diskRows = 200
    static let formatVersion = 1

    /// Macs remembered: the ones listed most recently stay.
    public let macLimit: Int
    private var pages: [String: AgentChatPage] = [:]
    /// Mac ids, least recently kept first.
    private var order: [String] = []
    /// Macs whose page is a copy read from disk in this run, not yet read from the Mac.
    private var fromDisk: Set<String> = []
    private let directory: URL?
    /// The account whose lists are kept (nil: signed out, or no account said yet).
    private var account: String?
    private let queue = DispatchQueue(label: "dev.cmux.mobile.agent-chats-memory", qos: .utility)
    /// Sign-outs and account changes so far: a read or a write begun before one never lands after it.
    private let generation = OSAllocatedUnfairLock(initialState: 0)

    private struct File: Codable, Sendable {
        var version: Int
        var account: String
        var macs: [Mac]

        struct Mac: Codable, Sendable {
            var mac: String
            var chats: [AgentChatListing]
        }
    }

    /// `directory` nil keeps the lists in memory only (tests, previews).
    public init(macLimit: Int = 8, directory: URL? = nil) {
        self.macLimit = macLimit
        self.directory = directory
    }

    /// The account whose lists are kept from now on. Another account's rows held go at once; this
    /// account's copy on disk is read off the main thread, and each Mac it names that this run has
    /// not listed yet starts from it. The task ends when the copy is in (tests wait on it).
    @discardableResult
    public func open(account: String) -> Task<Void, Never> {
        guard !account.isEmpty, account != self.account else { return Task {} }
        if self.account != nil {
            pages = [:]
            order = []
            fromDisk = []
        }
        self.account = account
        let opened = generation.withLock { state -> Int in
            state += 1
            return state
        }
        guard let url = file(account) else { return Task {} }
        let reads = queue
        return Task { [weak self] in
            let kept: File? = await withCheckedContinuation { done in
                reads.async {
                    let read = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(File.self, from: $0) }
                    done.resume(returning: read)
                }
            }
            guard let self, let kept, kept.version == Self.formatVersion, kept.account == account,
                  self.account == account, self.generation.withLock({ $0 }) == opened else { return }
            // The file's order is this list's: least recently kept first, under what this run listed.
            var older: [String] = []
            for mac in kept.macs.suffix(self.macLimit) where self.pages[mac.mac] == nil && !mac.chats.isEmpty {
                self.pages[mac.mac] = AgentChatPage(chats: mac.chats, nextCursor: nil)
                older.append(mac.mac)
                self.fromDisk.insert(mac.mac)
            }
            self.order.insert(contentsOf: older, at: 0)
            while self.order.count > self.macLimit {
                let gone = self.order.removeFirst()
                self.pages[gone] = nil
                self.fromDisk.remove(gone)
            }
        }
    }

    /// The chats last listed for `macID`, and the cursor after them.
    public func page(for macID: String) -> AgentChatPage? { pages[macID] }

    /// The chats held for `macID` are a copy from disk that the Mac has not answered over in this run.
    public func isFromDisk(_ macID: String) -> Bool { fromDisk.contains(macID) }

    /// Keeps `page` (the chats listed so far and the cursor after them) for `macID`: read from the
    /// Mac, so no longer a copy from disk.
    public func keep(_ page: AgentChatPage, for macID: String) {
        pages[macID] = page
        fromDisk.remove(macID)
        order.removeAll { $0 == macID }
        order.append(macID)
        while order.count > macLimit {
            let gone = order.removeFirst()
            pages[gone] = nil
            fromDisk.remove(gone)
        }
        write()
    }

    /// Sign-out: no chat of the account stays, in memory or on disk.
    public func removeAll() {
        pages = [:]
        order = []
        fromDisk = []
        account = nil
        generation.withLock { $0 += 1 }
        guard let directory else { return }
        // After any write under way, so it cannot put the file back.
        queue.sync { try? FileManager.default.removeItem(at: directory) }
    }

    /// Returns once every write asked for so far is on disk (tests).
    public func flush() async {
        let writes = queue
        await withCheckedContinuation { done in writes.async { done.resume() } }
    }

    private func file(_ account: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = String(account.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return directory?.appendingPathComponent(safe + ".json")
    }

    /// Writes the account's lists read from the Mac in this run, off the main thread. A Mac whose
    /// rows are still the copy from disk is written back as it was read.
    private func write() {
        guard let account, let url = file(account) else { return }
        let kept = File(version: Self.formatVersion, account: account, macs: order.compactMap { mac in
            pages[mac].map { File.Mac(mac: mac, chats: Array($0.chats.prefix(Self.diskRows))) }
        })
        let asked = generation.withLock { $0 }
        let current = generation
        queue.async {
            guard current.withLock({ $0 }) == asked, let data = try? JSONEncoder().encode(kept) else { return }
            #if canImport(Darwin)
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            #else
            let options: Data.WritingOptions = [.atomic]
            #endif
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: options)
        }
    }
}
