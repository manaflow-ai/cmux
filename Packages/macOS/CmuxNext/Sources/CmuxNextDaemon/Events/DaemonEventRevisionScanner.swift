import Foundation

/// Single-pass zero-DOM scanners for `entity.layout_revision` and `entity.screens[].layout_revision`
/// inside `screen-*` and `workspace-*` delta events, eliminating the second full `JSONDecoder` pass
/// previously run in `DaemonEvent.decodeScreenDelta` and `DaemonEvent.decodeWorkspaceDelta`.
nonisolated struct DaemonEventRevisionScanner {
    enum ScreenRevisionResult: Equatable {
        case override(UInt64?)
        case noOverride
        case fallback
    }

    enum WorkspaceRevisionsResult: Equatable {
        case revisions([UInt64?])
        case noOverride
        case fallback
    }

    init() {}

    static func screenLayoutRevision(in line: Data) -> ScreenRevisionResult {
        line.withUnsafeBytes { raw -> ScreenRevisionResult in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else {
                return .noOverride
            }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scanScreenRevision(&cursor)
        }
    }

    static func workspaceScreenLayoutRevisions(in line: Data) -> WorkspaceRevisionsResult {
        line.withUnsafeBytes { raw -> WorkspaceRevisionsResult in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= 2 else {
                return .noOverride
            }
            var cursor = DaemonJSONCursor(base: base, count: raw.count)
            return scanWorkspaceRevisions(&cursor)
        }
    }

    private static func scanScreenRevision(_ cursor: inout DaemonJSONCursor) -> ScreenRevisionResult {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return .noOverride }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            cursor.skipSpace()
            return cursor.isAtEnd ? .override(nil) : .noOverride
        }

        var sawEntity = false
        var entityOutcome: ScreenRevisionResult = .override(nil)

        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return .fallback }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .noOverride }
            cursor.index += 1
            cursor.skipSpace()

            if cursor.equals(key, "entity") {
                if sawEntity { return .fallback }
                sawEntity = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return .noOverride }
                    entityOutcome = .override(nil)
                } else if cursor.current == DaemonJSONCursor.openBrace {
                    entityOutcome = scanLayoutRevisionObject(&cursor, depth: 1)
                    if entityOutcome == .fallback { return .fallback }
                } else {
                    guard cursor.skipValue(depth: 1) else { return .fallback }
                    entityOutcome = .noOverride
                }
            } else {
                guard cursor.skipValue(depth: 1) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return .noOverride
        }

        cursor.skipSpace()
        return cursor.isAtEnd ? entityOutcome : .noOverride
    }

    private static func scanLayoutRevisionObject(_ cursor: inout DaemonJSONCursor, depth: Int) -> ScreenRevisionResult {
        guard depth <= DaemonJSONCursor.maxDepth, cursor.current == DaemonJSONCursor.openBrace else { return .fallback }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            return .override(nil)
        }

        var sawRevision = false
        var revision: UInt64?
        var invalidType = false

        while cursor.index < cursor.count {
            cursor.skipSpace()
            let keyStart = cursor.index
            let isLayoutRevision: Bool
            if let key = cursor.scanPlainASCIIString() {
                isLayoutRevision = cursor.equals(key, "layout_revision")
            } else {
                cursor.index = keyStart
                guard cursor.skipString() else { return .fallback }
                return .fallback
            }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .noOverride }
            cursor.index += 1
            cursor.skipSpace()

            if isLayoutRevision {
                if sawRevision { return .fallback }
                sawRevision = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return .noOverride }
                } else if cursor.current >= 0x30 && cursor.current <= 0x39 {
                    let saved = cursor.index
                    if let value = cursor.scanUInt64() {
                        revision = value
                    } else {
                        cursor.index = saved
                        guard cursor.skipNumber() else { return .noOverride }
                        invalidType = true
                    }
                } else {
                    guard cursor.skipValue(depth: depth + 1) else { return .fallback }
                    invalidType = true
                }
            } else {
                guard cursor.skipValue(depth: depth + 1) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace {
                cursor.index += 1
                return invalidType ? .noOverride : .override(revision)
            }
            return .noOverride
        }
        return .noOverride
    }

    private static func scanWorkspaceRevisions(_ cursor: inout DaemonJSONCursor) -> WorkspaceRevisionsResult {
        cursor.skipSpace()
        guard cursor.current == DaemonJSONCursor.openBrace else { return .noOverride }
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            cursor.skipSpace()
            return .noOverride
        }

        var sawEntity = false
        var entityResult: WorkspaceRevisionsResult = .noOverride

        while cursor.index < cursor.count {
            cursor.skipSpace()
            guard let key = cursor.scanPlainASCIIString() else { return .fallback }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .noOverride }
            cursor.index += 1
            cursor.skipSpace()

            if cursor.equals(key, "entity") {
                if sawEntity { return .fallback }
                sawEntity = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return .noOverride }
                    entityResult = .noOverride
                } else if cursor.current == DaemonJSONCursor.openBrace {
                    entityResult = scanWorkspaceEntity(&cursor)
                    if entityResult == .fallback { return .fallback }
                } else {
                    guard cursor.skipValue(depth: 1) else { return .fallback }
                    entityResult = .noOverride
                }
            } else {
                guard cursor.skipValue(depth: 1) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; break }
            return .noOverride
        }

        cursor.skipSpace()
        return cursor.isAtEnd ? entityResult : .noOverride
    }

    private static func scanWorkspaceEntity(_ cursor: inout DaemonJSONCursor) -> WorkspaceRevisionsResult {
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBrace {
            cursor.index += 1
            return .noOverride
        }

        var sawScreens = false
        var screensResult: WorkspaceRevisionsResult = .noOverride

        while cursor.index < cursor.count {
            cursor.skipSpace()
            let keyStart = cursor.index
            let isScreens: Bool
            if let key = cursor.scanPlainASCIIString() {
                isScreens = cursor.equals(key, "screens")
            } else {
                cursor.index = keyStart
                guard cursor.skipString() else { return .fallback }
                return .fallback
            }
            cursor.skipSpace()
            guard cursor.current == DaemonJSONCursor.colon else { return .noOverride }
            cursor.index += 1
            cursor.skipSpace()

            if isScreens {
                if sawScreens { return .fallback }
                sawScreens = true
                if cursor.current == UInt8(ascii: "n") {
                    guard cursor.consumeNull() else { return .noOverride }
                    screensResult = .noOverride
                } else if cursor.current == DaemonJSONCursor.openBracket {
                    screensResult = scanScreensArray(&cursor)
                    if screensResult == .fallback { return .fallback }
                } else {
                    guard cursor.skipValue(depth: 2) else { return .fallback }
                    screensResult = .noOverride
                }
            } else {
                guard cursor.skipValue(depth: 2) else { return .fallback }
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBrace { cursor.index += 1; return screensResult }
            return .noOverride
        }
        return .noOverride
    }

    private static func scanScreensArray(_ cursor: inout DaemonJSONCursor) -> WorkspaceRevisionsResult {
        cursor.index += 1
        cursor.skipSpace()
        if cursor.current == DaemonJSONCursor.closeBracket {
            cursor.index += 1
            return .revisions([])
        }

        var revisions: [UInt64?] = []
        var valid = true

        while cursor.index < cursor.count {
            cursor.skipSpace()
            if cursor.current == DaemonJSONCursor.openBrace {
                switch scanLayoutRevisionObject(&cursor, depth: 3) {
                case .override(let rev):
                    if valid { revisions.append(rev) }
                case .noOverride:
                    valid = false
                case .fallback:
                    return .fallback
                }
            } else {
                guard cursor.skipValue(depth: 3) else { return .fallback }
                valid = false
            }

            cursor.skipSpace()
            let sep = cursor.current
            if sep == DaemonJSONCursor.comma { cursor.index += 1; continue }
            if sep == DaemonJSONCursor.closeBracket {
                cursor.index += 1
                return valid ? .revisions(revisions) : .noOverride
            }
            return .noOverride
        }
        return .noOverride
    }
}
