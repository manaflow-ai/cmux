import CmuxNextCompat
import Foundation
import os

/// What ``CloudCarrierServe`` talks to: one machine's `carrier supervise` state machine. Either a whole
/// per-machine `cmux carrier supervise --machine … --socket …` child (``ChildProcess``), or one link of the
/// app's shared `cmux carrier supervise --shared` (``CloudCarrierSharedSupervisor/Link``).
package protocol CarrierSupervisorChannel: AnyObject, Sendable {
    /// Writes one JSON line to the machine's state machine; false when it is gone or did not take it.
    @discardableResult func writeInput(line: String, patience: Duration) -> Bool
    /// The machine's end of stdin: its state machine stops its serve and exits.
    func closeInput()
    /// The state machine's JSON lines.
    var stderrLines: AsyncStream<String> { get }
    /// The process's last stderr, for an exit's error.
    var stderrText: String { get }
    /// The state machine's exit status, once it exited.
    func waitForExit() async -> Int32
}

extension CarrierSupervisorChannel {
    @discardableResult func send(_ line: String) -> Bool { writeInput(line: line, patience: .milliseconds(500)) }
}

extension ChildProcess: CarrierSupervisorChannel {}

/// One `cmux carrier supervise --shared` for every Cloud machine's link (cmux#68465). A per-machine supervisor
/// for each listed machine grew the app's process count with the team's machine list (434 carrier processes
/// on one Mac, 2026-11-29); the shared one runs each machine's state machine (cmux-tui
/// `carrier/supervise_shared.rs`) as a task, so it is one process however many machines are listed, and a
/// `carrier serve` child runs only while a machine is connected. This class is only the edge: it tags each
/// link's line with its link, machine and socket, and routes the process's lines back by their link.
package final class CloudCarrierSharedSupervisor: Sendable {
    private struct State {
        var process: ChildProcess?
        var links: [UInt64: Link] = [:]
        var lastLink: UInt64 = 0
    }

    private let cli: URL
    private let arguments: [String]
    private let state = Mutex(State())
    private static let registry = Mutex<[String: CloudCarrierSharedSupervisor]>([:])

    package init(cli: URL, arguments: [String] = CloudCarrierDial.sharedSuperviseArguments) {
        (self.cli, self.arguments) = (cli, arguments)
    }

    /// The app's one shared supervisor for the bundled CLI `cli`.
    package static func shared(cli: URL) -> CloudCarrierSharedSupervisor {
        registry.withLock { all in
            if let supervisor = all[cli.path] { return supervisor }
            let supervisor = CloudCarrierSharedSupervisor(cli: cli)
            all[cli.path] = supervisor
            return supervisor
        }
    }

    /// A new link for `machine`'s serve on `socket`; the shared process starts when none runs. Throws when it
    /// cannot start.
    package func link(machine: String, socket: String) throws -> Link {
        try state.withLock { state in
            let process: ChildProcess
            if let running = state.process, running.isRunning {
                process = running
            } else {
                process = ChildProcess(executable: cli, arguments: arguments)
                try process.startHoldingInput()
                state.process = process
                route(process)
            }
            state.lastLink &+= 1
            let link = Link(id: state.lastLink, machine: machine, socket: socket, process: process)
            state.links[link.id] = link
            return link
        }
    }

    private func route(_ process: ChildProcess) {
        // task-owner: ends with the shared supervisor's stderr and its exit
        Task { [weak self, lines = process.stderrLines] in
            for await line in lines { self?.deliver(line) }
            let status = await process.waitForExit()
            self?.ended(process, status: status)
        }
    }

    /// One line to its link: `exited` ends that link with status 0.
    private func deliver(_ line: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return }
        guard let id = object["link"] as? UInt64 else {
            if let step = object["log"] as? String {
                CloudCarrierServe.log.notice("carrier supervise --shared: \(String(step.prefix(500)), privacy: .public)")
            }
            return
        }
        let exited = object["exited"] != nil
        let link = state.withLock { state in exited ? state.links.removeValue(forKey: id) : state.links[id] }
        guard let link else { return }
        if exited { link.finish(status: 0) } else { link.receive(line) }
    }

    /// The shared process exited: each of its links ends with its status.
    private func ended(_ process: ChildProcess, status: Int32) {
        let links = state.withLock { state -> [Link] in
            if state.process === process { state.process = nil }
            let mine = state.links.values.filter { $0.process === process }
            for link in mine { state.links[link.id] = nil }
            return mine
        }
        if status != 0 {
            CloudCarrierServe.log.error("carrier supervise --shared exited with status \(status) under \(links.count) links")
        }
        for link in links { link.finish(status: status == 0 ? 70 : status) }
    }

    /// One machine's link in the shared supervisor.
    package final class Link: CarrierSupervisorChannel {
        private struct State {
            var open = true
            var status: Int32?
            var waiters: [CheckedContinuation<Int32, Never>] = []
        }

        let id: UInt64
        let process: ChildProcess
        /// `{"link":N,"machine":"…","socket":"…",`: every line's head.
        private let head: String
        package let stderrLines: AsyncStream<String>
        private let continuation: AsyncStream<String>.Continuation
        private let state = Mutex(State())

        init(id: UInt64, machine: String, socket: String, process: ChildProcess) {
            (self.id, self.process) = (id, process)
            head = #"{"link":\#(id),"machine":\#(Self.quoted(machine)),"socket":\#(Self.quoted(socket)),"#
            (stderrLines, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(256))
        }

        private static func quoted(_ text: String) -> String {
            (try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        }

        /// `line` (one JSON object) with this link's head.
        func tagged(_ line: String) -> String? {
            guard line.first == "{" else { return nil }
            let rest = line.dropFirst().drop(while: \.isWhitespace)
            return rest.first == "}" ? String(head.dropLast()) + "}" : head + rest
        }

        @discardableResult
        package func writeInput(line: String, patience: Duration) -> Bool {
            guard state.withLock({ $0.open }), let tagged = tagged(line) else { return false }
            return process.writeInput(line: tagged, patience: patience)
        }

        package func closeInput() {
            let wasOpen = state.withLock { state in defer { state.open = false }; return state.open }
            if wasOpen { process.writeInput(line: head + #""end":true}"#) }
        }

        package var stderrText: String { process.stderrText }

        package func waitForExit() async -> Int32 {
            await withCheckedContinuation { waiter in
                let done = state.withLock { state -> Int32? in
                    if let status = state.status { return status }
                    state.waiters.append(waiter)
                    return nil
                }
                if let done { waiter.resume(returning: done) }
            }
        }

        func receive(_ line: String) { continuation.yield(line) }

        func finish(status: Int32) {
            let waiters = state.withLock { state -> [CheckedContinuation<Int32, Never>] in
                guard state.status == nil else { return [] }
                state.open = false
                state.status = status
                defer { state.waiters = [] }
                return state.waiters
            }
            continuation.finish()
            for waiter in waiters { waiter.resume(returning: status) }
        }
    }
}
