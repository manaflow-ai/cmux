public import CmuxNextDaemon
import CmuxNextWindowRules
import Foundation

/// Pure closed-history list & id helpers shared by History, Search Tabs, and `DaemonClosedHistory`.
public struct ClosedHistoryRules {
    public init() {}
    /// The id a history list gives a daemon-recorded item (`HistoryService`).
    public nonisolated static func historyID(_ id: String) -> String { "daemon:" + id }

    /// The daemon item id of a history list id, nil for the app's trackers.
    public nonisolated static func daemonID(fromHistoryID id: String) -> String? {
        id.hasPrefix("daemon:") ? String(id.dropFirst("daemon:".count)) : nil
    }

    /// `closed` (newest first, each as its item and machine) with a page closed again once, at its
    /// newest close: Recently Closed and Search Tabs list a page once (`closed::newest_once`).
    public nonisolated static func newestOnce<T>(_ closed: [T], _ item: (T) -> (item: ClosedItem, machine: String)) -> [T] {
        WindowRules().newestOnce(closed.map { facts(item($0)) }).filter(closed.indices.contains).map { closed[$0] }
    }

    /// Every close the row of `target` stands for, among `closed`: for a page every close of it, so
    /// removing the row leaves none to take its place; else `target` alone (`closed::closes`).
    public nonisolated static func closes<T>(of target: T, among closed: [T], _ item: (T) -> (item: ClosedItem, machine: String)) -> [T] {
        let all = [facts(item(target))] + closed.map { facts(item($0)) }
        let others = WindowRules().closes(of: 0, among: all).filter { $0 > 0 && $0 <= closed.count }.map { closed[$0 - 1] }
        return others.isEmpty ? [target] : others
    }

    private nonisolated static func facts(_ pair: (item: ClosedItem, machine: String)) -> WindowRules.ClosedFacts {
        WindowRules.ClosedFacts(pair.item, machine: pair.machine)
    }
}
